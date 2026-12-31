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
        /// Nothing left to send now. What waits for the device stays queued without delaying events.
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
    /// Asks the core to enqueue a fresh registration (dead secret, or a device-auth
    /// request that arrived before any registration).
    var onNeedsRegistration: (() -> Void)?
    /// The server confirmed the new anonymous ID.
    var onRebound: (() -> Void)?
    /// A registration was confirmed; true when it brought a new secret.
    var onRegistered: ((Bool) -> Void)?
    /// A registration made the inbox available: `isReady` was false before it.
    var onReady: (() -> Void)?
    var onRegistrationRefused: (() -> Void)?
    /// An event with the current identity was accepted.
    var onIdentityAccepted: (() -> Void)?
    /// The device came back under another installation ID.
    var onNewInstallation: (() -> Void)?

    // In memory: a new start of the app may ask once.
    private var refusedRegistration: (fingerprint: String?, untilMs: Int64)?
    private var deviceRequestsWaitUntilMs: Int64 = 0
    /// Refused with and without its push token: only the first is tried again for this anonymous ID.
    private var refusedAnonymousId: String?
    var isRegistrationRefused: Bool { refusedRegistration != nil }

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
            refusedRegistration = nil
            refusedAnonymousId = nil
            deviceRequestsWaitUntilMs = 0
        }
        // Requests skipped this drain (device-auth with no secret yet, or a dead
        // secret). They stay queued and are NOT retried within this drain — but the
        // pass continues past them, so the registration that fixes them (enqueued
        // behind them) still goes out. Ordering yields to liveness here, exactly as
        // in the Android SDK.
        var skipped = Set<String>()
        // The server does not take the registration for now. Events go on; whatever else is queued
        // behind it waits with it.
        var registrationWaits = false

        for _ in 0..<Self.maxPasses {
            let pending = queue.snapshot()
            let now = clock()
            // A registration with a new anonymous ID is wanted however late.
            let rebindPending = store.current.rebindPending
            let isExpired = { (request: QueuedRequest) in
                !(request.kind == .register && rebindPending)
                    && DrainPolicy.isExpired(request, nowMs: now)
            }
            let expired = pending.filter(isExpired)
            if !expired.isEmpty {
                log.w("dropping \(expired.count) queued request(s) older than 7 days, unsent")
                queue.remove(ids: Set(expired.map(\.id)))
            }
            let live = pending.filter { !isExpired($0) && !skipped.contains($0.id) }
            if live.isEmpty { return .drained }

            var index = 0
            while index < live.count {
                let group = nextGroup(live, from: index)
                index += group.count
                if group[0].kind == .register, waits(group[0]) {
                    registrationWaits = !isReady
                    skipped.insert(group[0].id)
                    continue
                }
                if registrationWaits, !goesWithoutRegistration(group[0].kind) {
                    skipped.formUnion(group.map(\.id))
                    continue
                }
                switch send(group: group, context: context) {
                case .sent:
                    continue
                case .sentRegistration:
                    // A fresh secret exists; whatever was waiting on it can retry
                    // in the next pass. That starts now, as the queue may have changed.
                    skipped.removeAll()
                    index = live.count
                case .skip:
                    let state = store.current
                    if group[0].kind == .inAppEvent, state.isBetweenPeople {
                        // The last person's: sent later, they would count for the next one.
                        queue.remove(ids: Set(group.map(\.id)))
                    } else {
                        skipped.formUnion(group.map(\.id))
                    }
                case .refused:
                    registrationWaits = true
                    skipped.formUnion(group.map(\.id))
                case .stop(let retryAfterMs):
                    return .retryLater(retryAfterMs: retryAfterMs)
                }
            }
        }
        return .drained
    }

    private func goesWithoutRegistration(_ kind: QueuedKind) -> Bool {
        kind == .event || store.current.repairing && kind != .register && kind != .unsubscribe
    }

    // MARK: Identity

    private func carriesIdentity(_ event: [String: Any]) -> Bool {
        let state = store.current
        return state.hasIdentity
            && event["anonymous_id"] as? String == state.anonymousId
            && event["external_id"] as? String == state.externalId.map { String($0.prefix(Wire.maxExternalId)) }
            && event["email"] as? String == state.email
            && event["phone_number"] as? String == state.phoneNumber
    }

    /// Whether an event that was not tried yet will carry it.
    var isIdentityQueued: Bool {
        let events = queue.snapshot().filter { $0.kind == .event }
        let tried = events.firstIndex { $0.id == store.current.eventBatchEnd } ?? -1
        return events.dropFirst(tried + 1).contains {
            let body = try? JSONSerialization.jsonObject(with: Data($0.body.utf8)) as? [String: Any]
            return body.map(carriesIdentity) ?? false
        }
    }

    // MARK: Recovery

    /// Registered as the current person, with a secret the server has not refused.
    var isReady: Bool { store.current.isRegisteredAsCurrentPerson && !needsNewSecret }

    private var needsNewSecret: Bool { store.current.secretRefused || secrets.read() == nil }

    private var renewedRecently: Bool {
        (0..<Self.recoveryIntervalMs).contains(clock() - store.current.renewedAtMs)
    }

    /// Asks for a registration when the secret is gone or refused, at most once an hour.
    func recover() {
        guard needsNewSecret, !renewedRecently,
              !queue.snapshot().contains(where: { $0.kind == .register }) else { return }
        onNeedsRegistration?()
    }

    func deviceAnswered(_ response: TransportResponse) {
        if response.result == .success {
            if store.current.secretRefused { store.mutate { $0.secretRefused = false } }
        } else if isUnknownDevice(response) {
            deviceRefused()
        }
    }

    func deviceRefused() {
        if !store.current.secretRefused {
            log.w("device refused — registering again")
            store.mutate { $0.secretRefused = true }
        }
        recover()
    }

    private func usableSecret() -> String? {
        store.current.secretRefused || clock() < deviceRequestsWaitUntilMs ? nil : secrets.read()
    }

    private func waits(_ registration: QueuedRequest) -> Bool {
        guard let refused = refusedRegistration else { return false }
        return refused.fingerprint == registration.commitFingerprint && clock() < refused.untilMs
    }

    private func holdBack(_ registration: QueuedRequest) {
        let isRecovery = needsNewSecret && store.current.isKnownToServer && !store.current.rebindPending
        let waitMs = isRecovery
            ? Self.recoveryIntervalMs : RetryPolicy.maxBackoffMs
        refusedRegistration = (registration.commitFingerprint, clock() + waitMs)
    }

    /// The registration went through and brought no secret. The same one under a new installation ID
    /// brings one. Sent after `registration`, never instead of it.
    /// `withToken`: the same registration as it was before it lost its push token.
    private func renewInstallation(url: URL, registration: [String: Any], withToken: [String: Any]) {
        guard !renewedRecently else { return }
        store.mutate { $0.renewedAtMs = clock() }
        guard secrets.canStore() else {
            log.e("the device secret cannot be stored — check keychainAccessGroup and its entitlement")
            return
        }
        let id = UUID().uuidString.lowercased()
        guard let body = try? JSONSerialization.data(
            withJSONObject: registration.merging(["installationId": id]) { $1 }) else { return }
        let hasToken = registration["deviceToken"] != nil
        let toRepeat = withToken["deviceToken"] == nil ? nil : (try? JSONSerialization.data(withJSONObject: withToken))
            .map { String(decoding: $0, as: UTF8.self) }
        if hasToken { store.mutate { $0.unconfirmedRenewal = toRepeat } }
        let response = transport.post(url: url, body: body, headers: [:], authenticated: false)
        if hasToken, response.result != .retryable || response.code == 404 {
            store.mutate { $0.unconfirmedRenewal = nil }
        }
        guard response.result == .success, let secret = Self.deviceSecret(in: response.body) else { return }
        secrets.write(secret)
        store.mutate {
            $0.installationId = id
            $0.secretRefused = false
            // One that is left from before comes first.
            if !hasToken { $0.unconfirmedRenewal = $0.unconfirmedRenewal ?? toRepeat }
        }
        onNewInstallation?()
        log.w("device secret was lost — registered as a new installation")
    }

    private static let recoveryIntervalMs: Int64 = 60 * 60 * 1000

    /// Consecutive events batch together (one `{events: [...]}` request), and so do
    /// consecutive engagements. Runs never cross a request of another kind — batching
    /// across one would reorder the queue. An event batch that was tried before ends where it did.
    private func nextGroup(_ live: [QueuedRequest], from index: Int) -> [QueuedRequest] {
        let head = live[index]
        guard head.kind == .event || head.kind == .engagement || head.kind == .inAppEvent else {
            return [head]
        }
        let cap = head.kind == .event ? Wire.eventBatchMax : Wire.engagementBatchMax
        var group = [head]
        var next = index + 1
        while next < live.count, live[next].kind == head.kind, group.count < cap {
            if head.kind == .event, group[group.count - 1].id == store.current.eventBatchEnd { break }
            group.append(live[next])
            next += 1
        }
        return group
    }

    private enum SendResult {
        case sent
        /// A registration was confirmed — the device now holds a fresh secret.
        case sentRegistration
        /// Left in the queue; the pass continues past it.
        case skip
        /// A registration the server will not take for now. Left in the queue.
        case refused
        /// Retryable failure — the whole drain stops so nothing overtakes it.
        case stop(retryAfterMs: Int64?)
    }

    private func send(group: [QueuedRequest], context: Context) -> SendResult {
        let kind = group[0].kind
        // Read at send time: it may have changed since the request was queued.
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
            // On disk before it is sent: the app may end before the answer.
            let end = group[group.count - 1].id
            if store.current.eventBatchEnd != end { store.mutate { $0.eventBatchEnd = end } }
        case .engagement:
            path = Wire.engagementsPath(clientKey: context.clientKey)
            payload = PushBodies.engagements(installationId: installationId, events: items)
            guard let secret = usableSecret() else {
                // Nothing to authenticate with yet; only a registration mints one.
                // Keep it queued, make sure a registration is on its way, and let
                // the pass continue so that registration can actually be sent.
                recover()
                return .skip
            }
            headers[Wire.deviceAuthHeader] = secret
            authenticated = true
        case .inAppEvent:
            path = Wire.inAppEventsPath(clientKey: context.clientKey)
            payload = ["installationId": installationId, "events": items]
            guard let secret = usableSecret() else {
                recover()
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
            guard let secret = usableSecret() else {
                recover()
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

        var refusal: TransportResponse?
        if kind == .register, payload["deviceToken"] != nil,
           let toRepeat = store.current.unconfirmedRenewal.flatMap({ Self.object(Data($0.utf8)) }),
           let body = try? JSONSerialization.data(
               withJSONObject: toRepeat.merging(["installationId": installationId]) { $1 }) {
            // For somebody else: from here until this one is confirmed, it is as after a change of person.
            let isForAnother = !store.current.rebindPending
                && toRepeat["anonymousId"] as? String != payload["anonymousId"] as? String
            if isForAnother { store.mutate { $0.rebindPending = true } }
            let first = transport.post(url: url, body: body, headers: [:], authenticated: false)
            if isForAnother, first.result == .permanent || first.code == 404 {
                store.mutate { $0.rebindPending = false }
            }
            // Counts as the answer to this one, which waits for it. One rejected for good must not block it.
            if first.result != .success && first.result != .permanent { refusal = first }
        }
        let response = refusal
            ?? transport.post(url: url, body: body, headers: headers, authenticated: authenticated)
        recordOutcome(path: path, response: response)

        switch response.result {
        case .success:
            if kind == .register {
                refusedRegistration = nil
                return confirmRegistration(group[0], url: url, sent: payload, withToken: payload, body: response.body)
            }
            queue.remove(ids: Set(group.map(\.id)))
            if kind == .event, items.contains(where: carriesIdentity) { onIdentityAccepted?() }
            return .sent
        case .permanent:
            if kind == .event { reportPermanentDrop(items, code: response.code) }
            if kind == .register {
                holdBack(group[0])
                // Stays, so that what is behind it goes on waiting.
                if store.current.rebindPending {
                    onRegistrationRefused?()
                    return .refused
                }
            }
            queue.remove(ids: Set(group.map(\.id)))
            return .sent
        case .reauth:
            if isUnknownDevice(response) {
                deviceRefused()
            } else {
                deviceRequestsWaitUntilMs = clock() + RetryPolicy.maxBackoffMs
            }
            return .skip
        case .retryable:
            if kind == .register, response.code == 404 {
                holdBack(group[0])
                if !isReady, payload["deviceToken"] != nil, payload["anonymousId"] as? String != refusedAnonymousId {
                    // Push can be off for the organization, and the inbox needs none.
                    return registerWithoutToken(url: url, registration: payload)
                }
                onRegistrationRefused?()
                return isReady ? .skip : .refused
            }
            return .stop(retryAfterMs: response.retryAfterMs)
        }
    }

    /// The registration with the token stays in the queue and is held back.
    private func registerWithoutToken(url: URL, registration: [String: Any]) -> SendResult {
        let payload = PushBodies.withoutPush(registration)
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return .refused }
        let response = transport.post(url: url, body: body, headers: [:], authenticated: false)
        recordOutcome(path: url.path, response: response)
        if response.result == .success {
            // None is done: the one with the token is still wanted.
            return confirmRegistration(nil, url: url, sent: payload, withToken: registration, body: response.body)
        }
        if response.result == .retryable, response.code != 404 {
            // Tried again as soon as any other request.
            refusedRegistration = nil
            return .stop(retryAfterMs: response.retryAfterMs)
        }
        refusedAnonymousId = payload["anonymousId"] as? String
        onRegistrationRefused?()
        return .refused
    }

    /// `done`: the queued request this answers.
    private func confirmRegistration(
        _ done: QueuedRequest?, url: URL, sent: [String: Any], withToken: [String: Any], body: Data?
    ) -> SendResult {
        let wasReady = isReady
        if sent["deviceToken"] != nil { store.mutate { $0.unconfirmedRenewal = nil } }
        let renewedFrom = store.current.installationId
        applyConfirmedRegistration(done?.commitFingerprint, sent: sent, responseBody: body)
        // Not before that is saved: sent twice, it changes nothing.
        if let done { queue.remove(ids: [done.id]) }
        if needsNewSecret { renewInstallation(url: url, registration: sent, withToken: withToken) }
        onRegistered?(Self.deviceSecret(in: body) != nil || store.current.installationId != renewedFrom)
        if !wasReady, isReady { onReady?() }
        return needsNewSecret ? .sent : .sentRegistration
    }

    /// The deferred half of registration bookkeeping, applied only on a confirmed
    /// 2xx. The `deviceSecret` in the body is returned exactly once — losing it
    /// strands this device without a way to authenticate anything ever again.
    private func applyConfirmedRegistration(
        _ fingerprint: String?, sent: [String: Any], responseBody: Data?
    ) {
        let secret = Self.deviceSecret(in: responseBody)
        if let secret { secrets.write(secret) }
        let before = store.current
        let rebound = before.rebindPending && sent["anonymousId"] as? String == before.anonymousId
        store.mutate {
            if let fingerprint { $0.lastRegisteredFingerprint = fingerprint }
            $0.registeredOnce = true
            $0.registeredAnonymousId = sent["anonymousId"] as? String
            if $0.hasIdentity {
                // Wanted after every registration.
                $0.identifyPending = true
                $0.inAppRefetchAtMs = -1
            }
            if secret != nil {
                $0.secretRefused = false
                // A second secret counts as a recovery.
                if before.isKnownToServer { $0.renewedAtMs = clock() }
            }
            if rebound {
                $0.rebindPending = false
                $0.repairing = false
            }
        }
        if rebound { onRebound?() }
    }

    private static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func deviceSecret(in body: Data?) -> String? {
        guard let body,
              let parsed = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let secret = parsed["deviceSecret"] as? String, !secret.isEmpty else { return nil }
        return secret
    }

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
