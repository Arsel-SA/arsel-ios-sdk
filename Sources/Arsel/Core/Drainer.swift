import Foundation

/// Drains the durable queue, oldest first.
///
/// The rules, shared with the Android and web SDKs:
/// - stop at the first retryable failure — a later request overtaking an earlier
///   one would reorder a user's history;
/// - permanent failures (4xx) are dropped, not retried, or they wedge everything
///   behind them;
/// - re-read after a full pass, so anything enqueued mid-drain goes out now rather
///   than waiting for the next unrelated trigger.
final class Drainer {
    struct Context {
        let clientKey: String
        let baseUrl: URL
        let installationId: String
    }

    enum Outcome {
        /// Nothing left to send now. What waits for the device stays queued: asking again is not a retry
        /// of the queue, so it never delays an event and never wakes the app.
        case drained
        /// Stopped on a retryable failure; `retryAfterMs` when the server said how long.
        case retryLater(retryAfterMs: Int64?)
    }

    private let queue: RequestQueue
    private let store: StateStore
    private let secrets: SecretStore
    private let transport: Transport
    private let log: ArselLog
    private let clock: () -> Int64

    // The device's own wait, apart from the one the whole queue shares. The server can refuse a
    // registration for as long as the organization has push switched off, and events must not feel it.
    // In memory: a new start of the app may ask once.
    private var refusals = 0
    private var deviceNotBeforeMs: Int64 = 0
    private var refusedIds = Set<String>()
    /// The server took no registration at all, with or without a push token, so the second kind is not
    /// tried again for this person.
    private var refusedAnonymousId: String?
    private var deviceWaits: Bool { clock() < deviceNotBeforeMs }

    /// Asks the core to enqueue a fresh registration (dead secret, or a device-auth
    /// request that arrived before any registration).
    var onNeedsRegistration: (() -> Void)?
    /// The server has moved this device off the person who logged out.
    var onRebound: (() -> Void)?
    /// The inbox can be asked for: the server has this device as the current person, and it holds a
    /// secret. Not called for a registration that changed neither.
    var onReady: (() -> Void)?
    /// The device came back under another installation ID.
    var onNewInstallation: (() -> Void)?

    init(
        queue: RequestQueue,
        store: StateStore,
        secrets: SecretStore,
        transport: Transport,
        log: ArselLog,
        clock: @escaping () -> Int64 = nowMillis
    ) {
        self.queue = queue
        self.store = store
        self.secrets = secrets
        self.transport = transport
        self.log = log
        self.clock = clock
    }

    /// Must run on the core's serial queue — it is the only writer of queue and state.
    /// `force`: the host asked for it, so nothing waits.
    func drain(context: Context, force: Bool = false) -> Outcome {
        if force {
            deviceNotBeforeMs = 0
            refusedAnonymousId = nil
        }
        // Requests skipped this drain (device-auth with no secret yet, or a dead
        // secret). They stay queued and are NOT retried within this drain — but the
        // pass continues past them, so the registration that fixes them (enqueued
        // behind them) still goes out. Ordering yields to liveness here, exactly as
        // in the Android SDK.
        var skipped = Set<String>()
        // The server refused a registration, now or in a drain before this one, and still has this device
        // as somebody else or not at all. Events name their person themselves and an opt-out has a rule
        // of its own, so both go on. The rest waits, or it would count for whoever the server still has
        // this device as.
        var registrationRefused = false

        for _ in 0..<Self.maxPasses {
            let pending = queue.snapshot()
            let now = clock()
            let expired = pending.filter { DrainPolicy.isExpired($0, nowMs: now) }
            if !expired.isEmpty {
                log.w("dropping \(expired.count) queued request(s) older than 7 days, unsent")
                queue.remove(ids: Set(expired.map(\.id)))
            }
            let live = pending.filter {
                !DrainPolicy.isExpired($0, nowMs: now) && !skipped.contains($0.id)
            }
            if live.isEmpty { return .drained }

            var index = 0
            while index < live.count {
                let group = nextGroup(live, from: index)
                index += group.count
                if deviceWaits, refusedIds.contains(group[0].id) || isRepeatedRepair(group[0]) {
                    if group[0].kind == .register, !isReady { registrationRefused = true }
                    skipped.formUnion(group.map(\.id))
                    continue
                }
                if isAheadOfItsPerson(group[0]) {
                    skipped.insert(group[0].id)
                    continue
                }
                if group[0].kind == .unsubscribe {
                    let late = lateOptOuts()
                    queue.remove(ids: late)
                    if late.contains(group[0].id) { continue }
                }
                if registrationRefused, group[0].kind != .event, group[0].kind != .unsubscribe {
                    skipped.formUnion(group.map(\.id))
                    continue
                }
                switch send(group: group, context: context) {
                case .sent:
                    continue
                case .sentRegistration:
                    // A fresh secret exists; whatever was waiting on it can retry
                    // in the next pass.
                    skipped.removeAll()
                case .sentWithoutToken:
                    skipped = Set(group.map(\.id))
                case .skip:
                    skipped.formUnion(group.map(\.id))
                case .refused:
                    registrationRefused = true
                    skipped.formUnion(group.map(\.id))
                case .stop(let retryAfterMs):
                    return .retryLater(retryAfterMs: retryAfterMs)
                }
            }
        }
        return .drained
    }

    /// An opt-out made after a logout the server has not confirmed: sent now, it would unsubscribe the
    /// person who left. One made before the logout is theirs, and goes.
    private func isAheadOfItsPerson(_ request: QueuedRequest) -> Bool {
        let state = store.current
        return request.kind == .unsubscribe && state.rebindPending
            && request.person != nil && request.person == state.anonymousId
    }

    /// The device moved on before the last person's opt-out could go, and this person has one too: sent
    /// now, both would count for this one.
    private func lateOptOuts() -> Set<String> {
        let state = store.current
        let optOuts = queue.snapshot().filter { $0.kind == .unsubscribe }
        guard !state.rebindPending, optOuts.contains(where: { $0.person == state.anonymousId }) else { return [] }
        return Set(optOuts.filter { $0.person != state.anonymousId }.map(\.id))
    }

    /// The server refused the secrets of the last registrations too, so another one can wait. A logout
    /// cannot: it still has to move the device.
    private func isRepeatedRepair(_ request: QueuedRequest) -> Bool {
        let state = store.current
        return request.kind == .register && state.secretRefused && refusals > 1 && !state.rebindPending
    }

    /// The server has this device as the current person, and it can prove who it is.
    private var isReady: Bool { store.current.isRegisteredAsCurrentPerson && !needsNewSecret }

    /// The inbox, which has no request in this queue, was told that the server does not know this device.
    func deviceNotFound() { registerAgain(refused: []) }

    /// A request that is refused for now keeps its pace, whatever else gets through meanwhile.
    func deviceAccepted() {
        if !queue.snapshot().contains(where: { refusedIds.contains($0.id) }) { refusals = 0 }
    }

    private func registerAgain(refused ids: [String]) {
        let first = refusals == 0
        deviceRefused(ids)
        // The secret stays until another one is in hand: the server never repeats it.
        log.w("device refused — registering again")
        store.mutate {
            $0.registeredOnce = $0.isKnownToServer
            $0.secretRefused = true
            $0.lastRegisteredFingerprint = nil
        }
        // At once the first time. A server that refuses every secret it gives is asked at the
        // pace of the device's own wait.
        if first { onNeedsRegistration?() }
    }

    /// The server refused something about this device. Only what it refused waits: a newer request has
    /// not been tried yet.
    private func deviceRefused(_ ids: [String]) {
        refusals += 1
        refusedIds.formUnion(ids)
        deviceNotBeforeMs = clock() + RetryPolicy.backoffMs(attempt: refusals, retryAfterMs: nil)
    }

    /// Something waits for a secret, and only a registration brings one. Not asked for while one is
    /// queued or the last one brought nothing, or every drain would cause the next.
    private func requestRegistration() {
        guard !deviceWaits, !queue.snapshot().contains(where: { $0.kind == .register }) else { return }
        onNeedsRegistration?()
    }

    /// Nil when there is none, or when the server refused it. An opt-out the server has not answered
    /// yet is still tried with a refused one.
    private func usableSecret(for request: QueuedRequest) -> String? {
        let untriedOptOut = request.kind == .unsubscribe && !refusedIds.contains(request.id)
        return store.current.secretRefused && !untriedOptOut ? nil : secrets.read()
    }

    /// Consecutive events batch together (one `{events: [...]}` request), and so do
    /// consecutive engagements. Runs never cross a request of another kind — batching
    /// across one would reorder the queue.
    private func nextGroup(_ live: [QueuedRequest], from index: Int) -> [QueuedRequest] {
        let head = live[index]
        guard head.kind == .event || head.kind == .engagement || head.kind == .inAppEvent else {
            return [head]
        }
        let cap = head.kind == .event ? Wire.eventBatchMax : Wire.engagementBatchMax
        var group = [head]
        var next = index + 1
        while next < live.count, live[next].kind == head.kind, group.count < cap {
            group.append(live[next])
            next += 1
        }
        return group
    }

    private enum SendResult {
        case sent
        /// A registration was confirmed — the device now holds a fresh secret.
        case sentRegistration
        /// The server does not take the push token for now, and has registered the device without it. The
        /// registration that carries the token stays in the queue.
        case sentWithoutToken
        /// Left in the queue; the pass continues past it.
        case skip
        /// A registration the server will not take for now. Left in the queue.
        case refused
        /// Retryable failure — the whole drain stops so nothing overtakes it.
        case stop(retryAfterMs: Int64?)
    }

    private func send(group: [QueuedRequest], context: Context) -> SendResult {
        let kind = group[0].kind
        // Read at send time: the device may have come back as a new installation since the request
        // was queued, or earlier in this drain.
        let installationId = store.current.installationId ?? context.installationId
        let items = group.compactMap { request -> [String: Any]? in
            guard let data = request.body.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return object
        }
        guard items.count == group.count else {
            log.e("unreadable queued request body — dropping \(group.count) request(s)")
            queue.remove(ids: Set(group.map(\.id)))
            return .sent
        }

        let payload: [String: Any]
        let path: String
        var headers: [String: String] = [:]
        var authenticated = false

        switch kind {
        case .event:
            path = Wire.eventsPath
            payload = items.count == 1 ? items[0] : ["events": items]
            headers[Wire.authorizationHeader] = Wire.bearerPrefix + context.clientKey
            // Deterministic per batch: an identical batch resent after a timeout
            // carries the same key and dedupes inside the backend's window.
            headers[Wire.idempotencyKeyHeader] = Self.batchKey(group)
        case .engagement:
            path = Wire.engagementsPath(clientKey: context.clientKey)
            payload = PushBodies.engagements(installationId: installationId, events: items)
            guard let secret = usableSecret(for: group[0]) else {
                // Nothing to authenticate with yet; only a registration mints one.
                // Keep it queued, make sure a registration is on its way, and let
                // the pass continue so that registration can actually be sent.
                requestRegistration()
                return .skip
            }
            headers[Wire.deviceAuthHeader] = secret
            authenticated = true
        case .inAppEvent:
            path = Wire.inAppEventsPath(clientKey: context.clientKey)
            payload = ["installationId": installationId, "events": items]
            guard let secret = usableSecret(for: group[0]) else {
                requestRegistration()
                return .skip
            }
            headers[Wire.deviceAuthHeader] = secret
            authenticated = true
        case .register:
            path = Wire.subscriptionsPath(clientKey: context.clientKey)
            payload = items[0].merging(["installationId": installationId]) { $1 }
            // Unauthenticated on purpose: this is the call that mints the secret.
        case .state, .unsubscribe:
            path = kind == .state
                ? Wire.statePath(clientKey: context.clientKey)
                : Wire.unsubscribePath(clientKey: context.clientKey)
            payload = items[0].merging(["installationId": installationId]) { $1 }
            guard let secret = usableSecret(for: group[0]) else {
                requestRegistration()
                return .skip
            }
            headers[Wire.deviceAuthHeader] = secret
            authenticated = true
        }

        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let url = URL(string: context.baseUrl.absoluteString + path) else {
            queue.remove(ids: Set(group.map(\.id)))
            return .sent
        }

        let response = transport.post(url: url, body: body, headers: headers, authenticated: authenticated)
        recordOutcome(path: path, response: response)

        switch response.result {
        case .success:
            queue.remove(ids: Set(group.map(\.id)))
            if kind == .register {
                confirmRegistration(
                    url: url, sent: payload, responseBody: response.body, fingerprint: group[0].commitFingerprint)
                if needsNewSecret {
                    // What waits for a secret would only ask for another registration.
                    deviceRefused([])
                    return .sent
                }
                deviceNotBeforeMs = 0
                refusedIds.removeAll()
                return .sentRegistration
            }
            if authenticated { deviceAccepted() }
            return .sent
        case .permanent:
            if kind == .event { reportPermanentDrop(items, code: response.code) }
            if kind == .register {
                if payload["deviceToken"] == nil, response.code == 400 {
                    // A server that does not take a device without a token yet. This one waits, and a
                    // registration with a token replaces it.
                    deviceRefused(group.map(\.id))
                    return .refused
                }
                deviceRefused([])
            }
            queue.remove(ids: Set(group.map(\.id)))
            return .sent
        case .reauth:
            if isUnknownDevice(response) {
                registerAgain(refused: group.map(\.id))
            } else {
                deviceRefused(group.map(\.id))
            }
            return .skip
        case .retryable:
            if kind == .register, response.code == 404 {
                deviceRefused(group.map(\.id))
                if !isReady, payload["deviceToken"] != nil,
                   payload["anonymousId"] as? String != refusedAnonymousId {
                    // Most likely the organization has push switched off, and the inbox needs none.
                    return registerWithoutToken(url: url, registration: payload)
                }
                return isReady ? .skip : .refused
            }
            return .stop(retryAfterMs: response.retryAfterMs)
        }
    }

    private func registerWithoutToken(url: URL, registration: [String: Any]) -> SendResult {
        let payload = PushBodies.withoutPush(registration)
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return .refused }
        let response = transport.post(url: url, body: body, headers: [:], authenticated: false)
        recordOutcome(path: url.path, response: response)
        guard response.result == .success else {
            if response.result == .retryable, response.code != 404 {
                return .stop(retryAfterMs: response.retryAfterMs)
            }
            refusedAnonymousId = payload["anonymousId"] as? String
            return .refused
        }
        // No fingerprint: this device is not registered with its token yet.
        confirmRegistration(url: url, sent: payload, responseBody: response.body, fingerprint: nil)
        return isReady ? .sentWithoutToken : .refused
    }

    private func confirmRegistration(
        url: URL, sent: [String: Any], responseBody: Data?, fingerprint: String?
    ) {
        let wasReady = isReady
        applyConfirmedRegistration(sent: sent, responseBody: responseBody, fingerprint: fingerprint)
        if needsNewSecret { renewInstallation(url: url, registration: sent) }
        if !wasReady, isReady { onReady?() }
    }

    /// The deferred half of registration bookkeeping, applied only on a confirmed
    /// 2xx. The `deviceSecret` in the body is returned exactly once — losing it
    /// strands this device without a way to authenticate anything ever again.
    private func applyConfirmedRegistration(
        sent: [String: Any], responseBody: Data?, fingerprint: String?
    ) {
        let secret = Self.deviceSecret(in: responseBody)
        if let secret { secrets.write(secret) }
        let before = store.current
        let rebound = before.rebindPending && sent["anonymousId"] as? String == before.anonymousId
        store.mutate {
            if let fingerprint { $0.lastRegisteredFingerprint = fingerprint }
            $0.registeredOnce = true
            $0.registeredAnonymousId = sent["anonymousId"] as? String
            if secret != nil { $0.secretRefused = false }
            if rebound { $0.rebindPending = false }
        }
        if rebound { onRebound?() }
    }

    private static func deviceSecret(in body: Data?) -> String? {
        guard let body,
              let parsed = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let secret = parsed["deviceSecret"] as? String, !secret.isEmpty else { return nil }
        return secret
    }

    private var needsNewSecret: Bool { store.current.secretRefused || secrets.read() == nil }

    /// The registration went through and brought no secret: the server knows this installation, and
    /// gives a secret only to one it does not. The same registration under a new ID gets one. The
    /// server moves the push token along and keeps an opt-out.
    ///
    /// Sent after `registration`, never instead of it: the server puts a new installation on the
    /// contact that already holds its push token, so without that step a device that logged out
    /// would return to the previous person.
    private func renewInstallation(url: URL, registration: [String: Any]) {
        guard !(0..<Self.renewIntervalMs).contains(clock() - store.current.renewedAtMs) else { return }
        guard secrets.canStore() else {
            // The new secret would be lost like this one, and every attempt would leave an installation.
            log.e("the device secret cannot be stored — check keychainAccessGroup and its entitlement")
            return
        }
        let id = UUID().uuidString.lowercased()
        guard let body = try? JSONSerialization.data(
            withJSONObject: registration.merging(["installationId": id]) { $1 }) else { return }
        let response = transport.post(url: url, body: body, headers: [:], authenticated: false)
        guard response.result == .success, let secret = Self.deviceSecret(in: response.body) else { return }
        secrets.write(secret)
        store.mutate {
            $0.installationId = id
            $0.renewedAtMs = clock()
            $0.secretRefused = false
        }
        onNewInstallation?()
        log.w("device secret was lost — registered as a new installation")
    }

    private static let renewIntervalMs: Int64 = 60 * 60 * 1000

    /// A permanent rejection is dropped, but a drop that takes identifiers with it
    /// must not be silent — one bad identifier would otherwise 400 every subsequent
    /// event with no visible cause.
    private func reportPermanentDrop(_ items: [[String: Any]], code: Int) {
        let carried = items.contains {
            $0["external_id"] != nil || $0["email"] != nil || $0["phone_number"] != nil
        }
        guard carried else { return }
        log.e("\(items.count) event(s) carrying identifiers were rejected permanently (HTTP \(code)) and dropped")
    }

    /// Diagnostics only — `diagnostics()` reads this, nothing branches on it.
    private func recordOutcome(path: String, response: TransportResponse) {
        store.mutate {
            $0.lastResponseCode = response.code
            $0.lastResponsePath = path
            $0.lastResponseAtMs = clock()
        }
    }

    static func batchKey(_ group: [QueuedRequest]) -> String {
        let first = group[0].id
        guard group.count > 1 else { return first }
        return "\(first):\(group[group.count - 1].id):\(group.count)"
    }

    /// Bound on re-read passes so two threads enqueueing in a tight loop cannot pin
    /// the drain forever. The next trigger picks up whatever is left.
    private static let maxPasses = 20
}
