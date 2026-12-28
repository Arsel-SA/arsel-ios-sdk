import Foundation

/// The saved list of cards, what the user did to them, and the calls that keep both in step with the server.
///
/// The list belongs to an anonymous ID, as it does on the server. `changeOwner` empties it on the caller's
/// thread, and every later write names its owner, so nothing of the last person can come back.
///
/// `run` blocks on the network and belongs to the core's serial queue, like registrations: a call can then
/// never meet a device that is being registered. Everything else is safe from any thread.
final class InboxEngine: @unchecked Sendable {
    enum ActionType: String { case viewed, read, clicked, deleted }

    /// What a call needs. Built for one attempt, never kept.
    struct Access {
        let baseUrl: String
        let clientKey: String
        let installationId: String
        let secret: String
        let anonymousId: String
        let externalId: String?
    }

    struct Request {
        let url: URL
        let headers: [String: String]
        let body: Data
    }

    /// Something the user did to a card. It stays after it was sent, until a list that was asked for later
    /// shows it: an older list would make a read card unread again.
    private struct Action: Codable {
        /// The server counts one ID once, however often it arrives.
        let id: String
        let cardId: String
        let type: String
        /// This phone's clock as it is. The server corrects it with `sentAt`.
        let atMs: Int64
        let buttonId: String?
        var isSent: Bool
    }

    /// `inbox.json`. A field added later must be optional, or an update loses the file.
    private struct Saved: Codable {
        var owner: String
        var version: String?
        /// The server's cards as they came, so a later version can read what this one ignores.
        var cards = "[]"
        var actions: [Action] = []
        var fetchedAtMs: Int64?
        var ttlMs: Int64 = 0
        /// Ask for the list however new the one here is.
        var isStale = true
        /// The server's clock minus this phone's, to hide expired cards at the right time.
        var clockSkewMs: Int64 = 0
        // The wait before the next call. It is about this phone, so it outlives a change of person.
        var waitFromMs: Int64 = 0
        var waitMs: Int64 = 0
        /// The wait is this SDK's own pace while nothing answers, not one a server's answer caused.
        var isUnanswered = false
        var failures = 0
        /// How many of the last answers in a row were a 429.
        var refusals = 0
        /// `refresh()` has used its one early try of this wait.
        var hasAskedEarly = false
    }

    private let fileURL: URL
    private let transport: Transport
    private let access: () -> Access?
    private let log: ArselLog
    private let clock: () -> Int64
    /// Runs something on the serial queue after so many milliseconds.
    private let wakeUp: (Int64, @escaping () -> Void) -> Void
    private let onMain: (@escaping () -> Void) -> Void
    /// The server does not know this device.
    var onDeviceNotFound: (() -> Void)?
    /// The server took this device's secret.
    var onDeviceAccepted: (() -> Void)?

    private let lock = NSRecursiveLock()
    private var saved: Saved
    private var cards: [ArselInboxCard]
    private var listeners: [ArselInboxListener] = []
    private var isSendPlanned = false
    private var plannedAtMs: Int64?
    /// The last person's unsent actions, for one try before the device moves on. Never on disk.
    private var leftBehind: (owner: String, actions: [Action])?

    init(
        directory: URL,
        owner: String,
        transport: Transport,
        access: @escaping () -> Access?,
        log: ArselLog,
        clock: @escaping () -> Int64,
        wakeUp: @escaping (Int64, @escaping () -> Void) -> Void,
        onMain: @escaping (@escaping () -> Void) -> Void
    ) {
        self.fileURL = directory.appendingPathComponent("inbox.json")
        self.transport = transport
        self.access = access
        self.log = log
        self.clock = clock
        self.wakeUp = wakeUp
        self.onMain = onMain
        let onDisk = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        // Another owner: the app was killed halfway through a change of person.
        self.saved = onDisk.flatMap { $0.owner == owner ? $0 : nil } ?? Saved(owner: owner)
        self.cards = InboxCards.parse(saved.cards)
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: The list on this phone

    var hasUnsent: Bool { locked { saved.actions.contains { !$0.isSent } } }

    func snapshot() -> ArselInboxSnapshot {
        locked {
            // The app has no use for "viewed", and a listener should not hear of it.
            let list = shownCards().map { card -> ArselInboxCard in
                var card = card
                card.isViewed = false
                return card
            }
            return ArselInboxSnapshot(
                cards: list,
                unreadCount: list.filter { !$0.isRead }.count,
                lastUpdatedAt: saved.fetchedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) })
        }
    }

    /// The server's cards with what the user did to them since.
    private func shownCards() -> [ArselInboxCard] {
        locked {
            let done = Dictionary(grouping: saved.actions, by: \.cardId).mapValues { Set($0.map(\.type)) }
            let now = serverTime
            return cards.compactMap { card -> ArselInboxCard? in
                let types = done[card.id] ?? []
                if types.contains(ActionType.deleted.rawValue) { return nil }
                if card.isExpired(at: now) { return nil }
                var card = card
                card.isClicked = card.isClicked || types.contains(ActionType.clicked.rawValue)
                card.isRead = card.isRead || card.isClicked || types.contains(ActionType.read.rawValue)
                card.isViewed = card.isViewed || card.isRead || types.contains(ActionType.viewed.rawValue)
                return card
            }
        }
    }

    /// The server's time, as far as its last full answer tells.
    private var serverTime: Date {
        Date(timeIntervalSince1970: Double(clock() + locked { saved.clockSkewMs }) / 1000)
    }

    func act(_ type: ActionType, on cardId: String, buttonId: String? = nil) {
        let isPlanned: Bool? = locked {
            guard let card = shownCards().first(where: { $0.id == cardId }) else { return nil }
            switch type {
            case .viewed where card.isViewed, .read where card.isRead, .clicked where card.isClicked: return nil
            default: break
            }
            change(saved.owner) {
                $0.actions.append(Action(
                    id: UUID().uuidString.lowercased(), cardId: cardId, type: type.rawValue, atMs: clock(),
                    buttonId: buttonId, isSent: false))
            }
            defer { isSendPlanned = true }
            return isSendPlanned
        }
        guard isPlanned == false else { return }
        // Together with what follows shortly, because the server counts requests. Already saved, so nothing is
        // lost when the app goes first.
        wakeUp(Self.sendDelayMs) { [weak self] in
            self?.locked { self?.isSendPlanned = false }
            self?.run()
        }
    }

    /// Somebody else uses the phone from now on. Follow with `leftBehindSender()` while the
    /// device is still registered for the last one.
    func changeOwner(to owner: String) {
        locked {
            let unsent = saved.actions.filter { !$0.isSent }
            // Of two changes in a row only the first is the person the server knows.
            if !unsent.isEmpty { leftBehind = (saved.owner, unsent) }
            var next = Saved(owner: owner)
            next.clockSkewMs = saved.clockSkewMs
            (next.waitFromMs, next.waitMs, next.isUnanswered) = (saved.waitFromMs, saved.waitMs, saved.isUnanswered)
            (next.failures, next.refusals, next.hasAskedEarly) = (saved.failures, saved.refusals, saved.hasAskedEarly)
            saved = next
            cards = []
            persist()
        }
        announce()
    }

    /// The next `run` asks for the list however new the one here is.
    func markStale() { locked { _ = change(saved.owner) { $0.isStale = true } } }

    /// False when `owner` has left: the answer is for nobody.
    @discardableResult
    private func change(_ owner: String, _ body: (inout Saved) -> Void) -> Bool {
        let isCurrent: Bool = locked {
            guard saved.owner == owner else { return false }
            let before = saved.cards
            body(&saved)
            if saved.cards != before { cards = InboxCards.parse(saved.cards) }
            persist()
            return true
        }
        if isCurrent { announce() }
        return isCurrent
    }

    private func persist() {
        do {
            try JSONEncoder().encode(saved).write(to: fileURL, options: .atomic)
        } catch {
            // Better no file than one that still has the last person's cards.
            try? FileManager.default.removeItem(at: fileURL)
            log.e("could not persist the inbox: \(error)")
        }
    }

    // MARK: Listeners

    func addListener(_ listener: ArselInboxListener) {
        locked { listeners.append(listener) }
        announce()
    }

    func removeListener(_ listener: ArselInboxListener) {
        locked { listeners.removeAll { $0 === listener } }
    }

    /// The list is read on the main thread when it is handed over, so it is never an earlier person's. Each
    /// listener hears only of changes. Also called when time alone may have changed the list.
    func announce() {
        guard locked({ !listeners.isEmpty }) else { return }
        onMain { [weak self] in
            guard let self else { return }
            for listener in self.locked({ self.listeners }) {
                // One may have removed another.
                guard self.locked({ self.listeners.contains { $0 === listener } }) else { continue }
                let now = self.snapshot()
                guard !now.looksLike(listener.last) else { continue }
                listener.last = now
                MainActor.assumeIsolated { listener.onInboxChanged(now) }
            }
        }
    }

    // MARK: The server. The core's serial queue only

    /// Sends what is unsent, then asks for the list if it is due.
    ///
    /// - Parameter isAsked: the app called `refresh()`. It asks for the list in any case, and may cut a wait
    ///   short: once when the server said how long to wait, always when it did not answer.
    /// - Returns: whether the list here is what the server has, as far as it is due.
    @discardableResult
    func run(isAsked: Bool = false) -> Bool {
        if isAsked { markStale() }
        guard mayAsk(isAsked: isAsked) else {
            planRun(in: locked { saved.waitFromMs + saved.waitMs - clock() })
            return false
        }
        guard let access = currentAccess(), sendUnsent(access) else { return false }
        let state = locked { saved }
        guard state.owner == access.anonymousId else { return false }
        if !state.isStale, let at = state.fetchedAtMs, (0..<state.ttlMs).contains(clock() - at) { return true }
        return fetch(access)
    }

    /// Sends what is unsent and leaves the list alone.
    func flush() {
        guard !isHeldByServer, let access = currentAccess() else { return }
        _ = sendUnsent(access)
    }

    /// The network may be back: no reason to sit out a wait that began because nothing answered. One that an
    /// answer caused stays.
    func networkReturned() {
        locked {
            if saved.isUnanswered, saved.waitMs > 0 { change(saved.owner) { $0.waitMs = 0 } }
        }
        run()
    }

    /// What sends the last person's unsent actions, as that person. Ask for it before the change of person
    /// is saved, and run it before the device is registered again: afterwards the server does not know these
    /// cards.
    func leftBehindSender() -> () -> Void {
        guard let left = locked({ () -> (owner: String, actions: [Action])? in
            defer { leftBehind = nil }
            return leftBehind
        }), locked({ saved.isUnanswered }) || isWaitOver(),
            let access = access(), access.anonymousId == left.owner else { return {} }
        return {
            for batch in Self.batches(left.actions) {
                guard self.send(batch, access).result == .success else { return }
            }
        }
    }

    /// For the system to send while the app is closed. What it sends goes out again at the next start, and
    /// the server counts it once.
    func unsentRequests() -> [Request] {
        guard !isHeldByServer, let access = currentAccess() else { return [] }
        return Self.batches(locked { saved.actions.filter { !$0.isSent } }).compactMap { request($0, access) }
    }

    /// Nil until the server has this device as the person the list here belongs to.
    private func currentAccess() -> Access? {
        access().flatMap { access in locked { saved.owner == access.anonymousId } ? access : nil }
    }

    private func isWaitOver() -> Bool {
        // A clock that was put back does not make the wait longer.
        locked { !(0..<saved.waitMs).contains(clock() - saved.waitFromMs) }
    }

    /// The server is refusing calls for now, and said for how long.
    private var isHeldByServer: Bool { locked { saved.refusals > 0 && !isWaitOver() } }

    /// One timer at a time, unless a new one is due earlier.
    private func planRun(in waitMs: Int64) {
        let now = clock(), at = now + waitMs
        let isNew: Bool = locked {
            if let plannedAtMs, plannedAtMs >= now, plannedAtMs <= at { return false }
            plannedAtMs = at
            return true
        }
        guard isNew else { return }
        wakeUp(waitMs) { [weak self] in
            self?.locked { if self?.plannedAtMs == at { self?.plannedAtMs = nil } }
            self?.run()
        }
    }

    private func mayAsk(isAsked: Bool) -> Bool {
        if isWaitOver() { return true }
        guard isAsked else { return false }
        return locked {
            if saved.refusals == 0 { return true }
            if saved.hasAskedEarly { return false }
            change(saved.owner) { $0.hasAskedEarly = true }
            return true
        }
    }

    private func sendUnsent(_ access: Access) -> Bool {
        for batch in Self.batches(locked { saved.actions.filter { !$0.isSent } }) {
            guard sendAndSettle(batch, access) else { return false }
        }
        return true
    }

    private func sendAndSettle(_ batch: [Action], _ access: Access) -> Bool {
        let response = send(batch, access)
        let isRefused = response.code == 400 || response.code == 413
        if isRefused, batch.count > 1 {
            // One action the server cannot take must not cost the others: find it by halves.
            let half = batch.count / 2
            return sendAndSettle(Array(batch[..<half]), access) && sendAndSettle(Array(batch[half...]), access)
        }
        guard isRefused || (response.result == .success && isForCurrentPerson(response, access)) else {
            return failed(response, access)
        }
        if isRefused {
            log.w("the server refused an inbox action (HTTP \(response.code)) — dropped")
        } else {
            onDeviceAccepted?()
        }
        let ids = Set(batch.map(\.id))
        return change(access.anonymousId) { saved in
            for index in saved.actions.indices where ids.contains(saved.actions[index].id) {
                saved.actions[index].isSent = true
            }
            if !isRefused { Self.endWait(&saved) }
        }
    }

    private func send(_ batch: [Action], _ access: Access) -> TransportResponse {
        guard let request = request(batch, access) else {
            return TransportResponse(result: .permanent, code: 400, body: nil, retryAfterMs: nil)
        }
        return transport.post(url: request.url, body: request.body, headers: request.headers, authenticated: true)
    }

    private func request(_ batch: [Action], _ access: Access) -> Request? {
        let body: [String: Any] = [
            "installationId": access.installationId,
            "sentAt": InAppParser.isoTimestamp(clock()),
            "types": InboxCards.types,
            "actions": batch.map { action -> [String: Any] in
                var json: [String: Any] = [
                    "actionId": action.id, "messageId": action.cardId, "type": action.type,
                    "occurredAt": InAppParser.isoTimestamp(action.atMs),
                ]
                if let buttonId = action.buttonId { json["buttonId"] = buttonId }
                return json
            },
        ]
        guard let url = URL(string: access.baseUrl + Wire.inboxActionsPath(clientKey: access.clientKey)),
              let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        return Request(url: url, headers: Self.headers(access), body: data)
    }

    private func fetch(_ access: Access) -> Bool {
        let path = Wire.inboxPath(
            clientKey: access.clientKey, installationId: access.installationId, types: InboxCards.types)
        guard let url = URL(string: access.baseUrl + path) else { return false }
        var headers = Self.headers(access)
        let before = locked { saved }
        // A 304 has no time in it, so a card that a wrong clock hides would stay hidden.
        let now = serverTime
        if let version = before.version, !locked({ cards.contains { $0.isExpired(at: now) } }) {
            headers[Wire.ifNoneMatchHeader] = "\"\(version)\""
        }
        // Only what the server had before it made this list can be in it.
        let sent = Set(before.actions.filter(\.isSent).map(\.id))

        let response = transport.get(url: url, headers: headers, authenticated: true)
        if response.code == HTTP_NOT_MODIFIED {
            onDeviceAccepted?()
            return change(access.anonymousId) {
                ($0.fetchedAtMs, $0.isStale) = (clock(), false)
                $0.actions.removeAll { sent.contains($0.id) }
                Self.endWait(&$0)
            }
        }
        guard response.result == .success, isForCurrentPerson(response, access),
              let page = Self.object(response.body), let list = page["messages"] as? [Any],
              let raw = try? JSONSerialization.data(withJSONObject: list) else { return failed(response, access) }
        onDeviceAccepted?()
        return change(access.anonymousId) {
            let now = clock()
            $0.cards = String(decoding: raw, as: UTF8.self)
            $0.version = page["version"] as? String
            ($0.fetchedAtMs, $0.isStale) = (now, false)
            let ttl = (page["ttlSeconds"] as? NSNumber)?.doubleValue ?? 0
            $0.ttlMs = ttl > 0 ? Int64(min(ttl, Self.maxTtlSeconds) * 1000) : Self.defaultTtlMs
            if let server = InAppParser.millis(from: page["serverTime"] as? String) { $0.clockSkewMs = server - now }
            $0.actions.removeAll { sent.contains($0.id) }
            Self.endWait(&$0)
        }
    }

    /// An answer that names somebody else would show one person's cards to another.
    private func isForCurrentPerson(_ response: TransportResponse, _ access: Access) -> Bool {
        guard let person = Self.object(response.body)?["person"] as? String, person != access.externalId else {
            return true
        }
        log.e("the inbox answer is for another person — ignored")
        return false
    }

    /// Always false. Notes how long to wait, and asks again after that.
    private func failed(_ response: TransportResponse, _ access: Access) -> Bool {
        if isUnknownDevice(response) {
            // No wait: once the device is registered again the core calls.
            onDeviceNotFound?()
            return false
        }
        var waitMs: Int64 = 0
        let isCurrent = change(access.anonymousId) {
            let now = clock(), passed = now - $0.waitFromMs, isUnanswered = response.code == CODE_NO_RESPONSE
            // What is left of a wait an answer caused. An early try that fails never ends it sooner, and one
            // without an answer changes nothing.
            let left = !$0.isUnanswered && (0..<$0.waitMs).contains(passed) ? $0.waitMs - passed : 0
            if isUnanswered, left > 0 {
                waitMs = left
                return
            }
            // Tries that got no answer say nothing about the server.
            if $0.isUnanswered, !isUnanswered { $0.failures = 0 }
            let next = Self.waitMs(after: response, failures: $0.failures, refusals: $0.refusals)
            waitMs = max(next, left)
            if response.code == 429 {
                $0.refusals += 1
            } else {
                $0.failures += 1
                if left == 0 { $0.refusals = 0 }
            }
            ($0.waitFromMs, $0.waitMs, $0.isUnanswered) = (now, waitMs, isUnanswered)
        }
        if isCurrent { planRun(in: waitMs) }
        return false
    }

    static func waitMs(
        after response: TransportResponse, failures: Int, refusals: Int,
        random: (ClosedRange<Double>) -> Double = { Double.random(in: $0) }
    ) -> Int64 {
        func doubled(_ ms: Int64, _ times: Int) -> Int64 { min(hourMs, ms << Int64(min(times, 10))) }
        if response.code == 429 {
            // The server's number is already another one for every phone, so it is taken as it is.
            let asked = min(response.retryAfterMs ?? Int64(random(30...300) * 1000), dayMs)
            return max(asked, refusals > 0 ? doubled(min(asked, hourMs), refusals) : 0)
        }
        let asked = min(response.retryAfterMs ?? 0, dayMs)
        // A route the server does not have yet, or a call it will not take.
        if response.result == .reauth || response.result == .permanent { return max(asked, hourMs) }
        // No answer, or not a usable one. Spread, or every phone comes back at once.
        return max(asked, doubled(Int64(5_000 * random(1...1.5)), failures))
    }

    private static func endWait(_ saved: inout Saved) {
        (saved.waitMs, saved.failures, saved.refusals, saved.hasAskedEarly) = (0, 0, 0, false)
    }

    private static func headers(_ access: Access) -> [String: String] {
        [Wire.deviceAuthHeader: access.secret, Wire.anonymousIdHeader: access.anonymousId]
    }

    private static func batches(_ actions: [Action]) -> [[Action]] {
        stride(from: 0, to: actions.count, by: Wire.inboxActionBatchMax).map {
            Array(actions[$0..<min($0 + Wire.inboxActionBatchMax, actions.count)])
        }
    }

    private static func object(_ data: Data?) -> [String: Any]? {
        data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    private static let sendDelayMs: Int64 = 2_000
    private static let hourMs: Int64 = 3_600_000
    private static let dayMs: Int64 = 24 * hourMs
    private static let defaultTtlMs: Int64 = 300_000
    private static let maxTtlSeconds: Double = 86_400
}

private extension ArselInboxCard {
    func isExpired(at now: Date) -> Bool { expiresAt.map { $0 <= now } ?? false }
}
