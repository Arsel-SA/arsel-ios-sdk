import Foundation
import XCTest
@testable import Arsel

/// Records every request and answers from a scripted queue (last response repeats).
final class MockTransport: Transport {
    struct Recorded {
        let url: URL
        let body: [String: Any]
        let headers: [String: String]
        let authenticated: Bool
    }

    private(set) var requests: [Recorded] = []
    var responses: [TransportResponse] = []

    static func ok(body: String = "{}") -> TransportResponse {
        TransportResponse(result: .success, code: 200, body: Data(body.utf8), retryAfterMs: nil)
    }

    static func status(_ code: Int, authenticated: Bool = false, retryAfterMs: Int64? = nil) -> TransportResponse {
        TransportResponse(
            result: classify(code: code, authenticated: authenticated),
            code: code, body: nil, retryAfterMs: retryAfterMs)
    }

    func post(url: URL, body: Data, headers: [String: String], authenticated: Bool) -> TransportResponse {
        let parsed = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
        requests.append(Recorded(url: url, body: parsed, headers: headers, authenticated: authenticated))
        if responses.count > 1 { return responses.removeFirst() }
        return responses.first ?? Self.ok()
    }

    func get(url: URL, headers: [String: String], authenticated: Bool) -> TransportResponse {
        requests.append(Recorded(url: url, body: [:], headers: headers, authenticated: authenticated))
        if responses.count > 1 { return responses.removeFirst() }
        return responses.first ?? Self.ok()
    }

    static func notModified() -> TransportResponse {
        TransportResponse(result: .success, code: HTTP_NOT_MODIFIED, body: nil, retryAfterMs: nil)
    }
}

/// Gives a secret only with the registration that creates an installation, and answers a bare 404 to
/// a device it refuses.
final class FakeBackend: Transport {
    var secrets: [String: String] = [:]
    var isDown = false
    var refusesRegistration = false
    var rejectsRegistration = false
    /// Answers 400 to a registration with this anonymous ID.
    var rejectedAnonymousId: String?
    /// Takes events and lets the answer get lost.
    var losesEventAnswers = false
    /// Creates installations and lets the answer get lost.
    var losesInstallationAnswers = false
    /// Names what a catalogue fetch answers.
    var catalogueName = "1"
    /// Every device route answers a bare 404.
    var refusesEverything = false
    var givesSecrets = true
    /// The organization has push switched off: a push token gets the same bare 404.
    var hasPushOff = false
    /// Answers 400 to a registration without a token.
    var needsToken = false
    /// Refuses every device and forgets it, so the next registration brings a secret it refuses too.
    var refusesDevices = false
    let inbox = FakeInbox()
    var missingRoute: String?
    /// Called on the core's queue with the path of every request.
    var onRequest: ((String) -> Void)?
    private(set) var attempts: [String] = []
    private(set) var requests: [(path: String, body: [String: Any], key: String?)] = []

    var registrations: [[String: Any]] { sent("/push/subscriptions") }

    /// Events in the order they were taken, out of their batches.
    var events: [[String: Any]] {
        sent("/events/send").flatMap { $0["events"] as? [[String: Any]] ?? [$0] }
    }

    func sent(_ route: String) -> [[String: Any]] {
        requests.filter { $0.path.hasSuffix(route) }.map(\.body)
    }

    func forgetRequests() { requests = [] }

    func attempts(_ route: String) -> Int { attempts.filter { $0.hasSuffix(route) }.count }

    func post(url: URL, body: Data, headers: [String: String], authenticated: Bool) -> TransportResponse {
        attempts.append(url.path)
        onRequest?(url.path)
        if isDown { return answer(CODE_NO_RESPONSE, "", authenticated) }
        let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
        let id = json["installationId"] as? String ?? ""
        let registers = url.path.hasSuffix("/push/subscriptions")
        if let missingRoute, url.path.hasSuffix(missingRoute) {
            return answer(404, #"{"message":"Cannot POST \#(url.path)"}"#, authenticated)
        }
        if refusesEverything && !url.path.hasSuffix("/events/send") || registers && refusesRegistration
            || authenticated && !accepts(id, headers) {
            if authenticated, refusesDevices { secrets[id] = nil }
            return answer(404, url.path.contains("/app-inbox/") ? FakeInbox.refusal : #"{"message":"Not Found"}"#, authenticated)
        }
        if registers, hasPushOff, needsToken || json["deviceToken"] != nil {
            return answer(404, #"{"message":"Not Found"}"#, authenticated)
        }
        if registers, needsToken, json["deviceToken"] == nil { return answer(400, "{}", authenticated) }
        if url.path.hasSuffix("/app-inbox/actions") { return inbox.act(json, headers: headers) }
        let isRejected = rejectsRegistration
            || rejectedAnonymousId != nil && rejectedAnonymousId == json["anonymousId"] as? String
        if registers, isRejected { return answer(400, "{}", authenticated) }
        let key = headers["Idempotency-Key"]
        if key == nil || !requests.contains(where: { $0.key == key }) { requests.append((url.path, json, key)) }
        if losesEventAnswers, key != nil { return answer(CODE_NO_RESPONSE, "", authenticated) }
        guard registers else { return answer(202, "{}", authenticated) }
        if secrets[id] != nil || !givesSecrets { return answer(200, "{}", authenticated) }
        secrets[id] = "secret-of-\(id)"
        if losesInstallationAnswers { return answer(CODE_NO_RESPONSE, "", authenticated) }
        return answer(201, #"{"deviceSecret":"secret-of-\#(id)"}"#, authenticated)
    }

    func get(url: URL, headers: [String: String], authenticated: Bool) -> TransportResponse {
        attempts.append(url.path)
        onRequest?(url.path)
        if isDown { return answer(CODE_NO_RESPONSE, "", authenticated) }
        if url.path.contains("/app-inbox/") { return inbox.list(url: url, headers: headers, backend: self) }
        let id = url.query?.replacingOccurrences(of: "installationId=", with: "") ?? ""
        if refusesEverything || !accepts(id, headers) {
            return answer(404, #"{"message":"Not Found"}"#, authenticated)
        }
        return answer(200, Self.catalogue(catalogueName), authenticated)
    }

    func accepts(_ device: TestDevice) -> Bool {
        accepts(device.installationId, ["X-Arsel-Device-Auth": device.secrets.secret ?? ""])
    }

    private func accepts(_ id: String, _ headers: [String: String]) -> Bool {
        !refusesDevices && secrets[id] != nil && secrets[id] == headers["X-Arsel-Device-Auth"]
    }

    static func catalogue(_ name: String) -> String {
        #"{"bundleVersion":"v-\#(name)","ttlSeconds":900,"messages":[{"campaignId":"c","messageId":"m","layout":"MODAL","trigger":{"type":"CUSTOM_EVENT","eventName":"show"},"displayRules":{"minSecondsBetween":0},"content":{"headline":"h"}}]}"#
    }

    fileprivate func answer(_ code: Int, _ body: String, _ authenticated: Bool) -> TransportResponse {
        TransportResponse(
            result: code == CODE_NO_RESPONSE ? .retryable : classify(code: code, authenticated: authenticated),
            code: code, body: Data(body.utf8), retryAfterMs: nil)
    }
}

/// The inbox routes. Card IDs name the installation and the anonymous ID the list was asked with.
final class FakeInbox {
    /// The campaigns that are live, in the order the server shows them.
    var campaigns = ["c1", "c2"]
    /// More fields for a card, by campaign, or a value that replaces the card.
    var extra: [String: [String: Any]] = [:]
    var raw: [Any] = []
    var person: Any?
    /// The person an answer to actions names.
    var actionPerson: String?
    var ttlSeconds = 300
    var serverTimeMs: Int64?
    /// Answered instead, one after the other.
    var answers: [(code: Int, retryAfterMs: Int64?)] = []
    /// Answers 400 to a batch that has an action of this type.
    var refusedType: String?
    private(set) var lists: [(query: String, headers: [String: String])] = []
    private(set) var batches: [[String: Any]] = []
    private(set) var actionHeaders: [[String: String]] = []
    /// "campaign type", as the server counted them: each action ID once.
    private(set) var counted: [String] = []
    private var seen = Set<String>()
    private var states: [String: Set<String>] = [:]

    func forget() { states = [:] }

    static let refusal = #"{"code":"device_not_found","message":"Device not found"}"#

    static func cardId(_ campaign: String, owner: String) -> String { "\(campaign)-of-\(owner)" }

    fileprivate func list(url: URL, headers: [String: String], backend: FakeBackend) -> TransportResponse {
        let query = url.query ?? ""
        lists.append((query, headers))
        let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "installationId" }?.value ?? ""
        if let missing = backend.missingRoute, url.path.hasSuffix(missing) {
            return backend.answer(404, #"{"message":"Cannot GET \#(url.path)"}"#, true)
        }
        if let answer = scripted() { return answer }
        if backend.refusesDevices || backend.secrets[id] == nil || backend.secrets[id] != headers["X-Arsel-Device-Auth"] {
            if backend.refusesDevices { backend.secrets[id] = nil }
            return backend.answer(404, FakeInbox.refusal, true)
        }
        let owner = "\(id)/\(headers["X-Arsel-Anonymous-ID"] ?? "")"
        let cards: [Any] = campaigns.compactMap { campaign in
            let cardId = Self.cardId(campaign, owner: owner)
            let done = states[cardId] ?? []
            if done.contains("deleted") { return nil }
            func at(_ type: String) -> Any { done.contains(type) ? "2026-12-28T10:00:00.000Z" : NSNull() }
            let card: [String: Any] = [
                "id": cardId, "type": "basic", "content": ["title": "Title \(campaign)", "body": "Body"],
                "deliveredAt": "2026-12-28T09:00:00.000Z", "viewedAt": at("viewed"), "readAt": at("read"),
                "clickedAt": at("clicked"),
            ]
            return card.merging(extra[campaign] ?? [:]) { $1 }
        } + raw
        let text = String(decoding: try! JSONSerialization.data(withJSONObject: cards, options: .sortedKeys), as: UTF8.self)
        let version = "v\(owner)\(text)".utf8.reduce(UInt64(5381)) { $0 &* 33 &+ UInt64($1) }
        if headers["If-None-Match"] == "\"\(version)\"" {
            return TransportResponse(result: .success, code: 304, body: nil, retryAfterMs: nil)
        }
        var page: [String: Any] = [
            "contractVersion": 1, "version": "\(version)", "ttlSeconds": ttlSeconds, "personal": false,
            "unreadCount": 99, "messages": cards, "nextCursor": NSNull(),
        ]
        if let serverTimeMs { page["serverTime"] = InAppParser.isoTimestamp(serverTimeMs) }
        if let person { page["person"] = person }
        return backend.answer(200, String(decoding: try! JSONSerialization.data(withJSONObject: page), as: UTF8.self), true)
    }

    fileprivate func act(_ body: [String: Any], headers: [String: String]) -> TransportResponse {
        batches.append(body)
        actionHeaders.append(headers)
        if let answer = scripted() { return answer }
        let actions = body["actions"] as! [[String: Any]]
        if let refusedType, actions.contains(where: { $0["type"] as? String == refusedType }) {
            return TransportResponse(result: .permanent, code: 400, body: nil, retryAfterMs: nil)
        }
        for action in actions where seen.insert(action["actionId"] as! String).inserted {
            let cardId = action["messageId"] as! String, type = action["type"] as! String
            guard cardId.hasSuffix("/\(headers["X-Arsel-Anonymous-ID"] ?? "")") else { continue }
            let implied = ["read": ["viewed", "read"], "clicked": ["viewed", "read", "clicked"]][type] ?? [type]
            states[cardId, default: []].formUnion(implied)
            counted.append("\(cardId.prefix(while: { $0 != "-" })) \(type)")
        }
        let named = actionPerson.map { #","person":"\#($0)""# } ?? ""
        return MockTransport.ok(body: #"{"results":[]\#(named)}"#)
    }

    private func scripted() -> TransportResponse? {
        guard !answers.isEmpty else { return nil }
        let next = answers.removeFirst()
        return TransportResponse(
            result: next.code == CODE_NO_RESPONSE ? .retryable : classify(code: next.code, authenticated: true),
            code: next.code, body: nil, retryAfterMs: next.retryAfterMs)
    }
}

/// A device against `FakeBackend`, end to end through `ArselCore`.
final class TestDevice {
    private(set) var directory = tempDirectory()
    let backend = FakeBackend()
    let secrets = InMemorySecretStore()
    var nowMs: Int64 = 1_796_000_000_000
    /// Called whenever the SDK reads the time.
    var onClock: (() -> Void)?
    var appVersion = "1"
    private var wakeUps: [(DispatchQueue, () -> Void)] = []
    private(set) var core: ArselCore!

    init() {}

    /// Starts from `state.json` as an earlier version left it.
    init(state: String, secret: String?) throws {
        try Data(state.utf8).write(to: directory.appendingPathComponent("state.json"))
        secrets.secret = secret
    }

    func launch() {
        core = ArselCore(
            config: ArselConfig(clientKey: "pub_test", baseUrl: "https://api.example.test", logLevel: .none),
            directory: directory, transport: backend, secrets: secrets,
            clock: { self.onClock?(); return self.nowMs },
            deviceSnapshot: { DeviceSnapshot(appVersion: self.appVersion) },
            wakeUp: { queue, _, work in self.wakeUps.append((queue, work)) })
    }

    /// A few seconds on: what the SDK put off is due.
    func wait() {
        nowMs += 6_000
        let due = wakeUps
        wakeUps = []
        for (queue, work) in due { queue.async(execute: work) }
        run()
    }

    /// Runs `change` while the next request to `route` waits for its answer.
    func whileWaiting(for route: String, sentBy cause: (ArselCore) -> Void, _ change: () throws -> Void) rethrows {
        let isSent = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        backend.onRequest = { [backend] path in
            guard path.hasSuffix(route) else { return }
            backend.onRequest = nil
            isSent.signal()
            _ = release.wait(timeout: .now() + 30)
        }
        cause(core)
        XCTAssertEqual(isSent.wait(timeout: .now() + 30), .success)
        defer {
            release.signal()
            run()
        }
        try change()
    }

    /// Starts again from the files as they are when `change` returns, with a request still waiting.
    func launchAfterAKill(
        whileWaitingFor route: String = "/events/send", sentBy cause: (ArselCore) -> Void = { $0.track("slow") },
        _ change: (ArselCore) -> Void
    ) throws {
        let left = tempDirectory().appendingPathComponent("left")
        try whileWaiting(for: route, sentBy: cause) {
            change(core)
            try FileManager.default.copyItem(at: directory, to: left)
        }
        launch(from: left)
    }

    /// Starts again from a copy of the files.
    func launch(from left: URL) {
        directory = left
        // The app that ended has gone on in this test.
        backend.forgetRequests()
        launch()
    }

    var cachedCatalogue: String? {
        InAppStore(directory: directory, log: quietLog).current.catalogueBody?
            .components(separatedBy: "\"").first { $0.hasPrefix("v-") }
    }

    func launchRegistered() {
        launch()
        core.setPushToken("aa", vendor: .apns)
        run()
    }

    /// Lets everything the calls before it caused run, waits included.
    func run() { for _ in 0..<6 { _ = core.diagnostics() } }

    func open() {
        core.onForeground()
        run()
    }

    func engage(_ id: String) {
        core.engagement(EngagementRecord(messageId: id, eventType: .opened, timestampMs: nowMs))
        run()
    }

    var installationId: String { core.diagnostics().installationId! }
    var state: PersistedState { StateStore(directory: directory, log: quietLog).current }
}

final class InMemorySecretStore: SecretStore {
    var secret: String?
    /// As a Keychain with a wrong access group: every write is lost.
    var losesWrites = false
    func read() -> String? { secret }
    /// Called after a write.
    var onWrite: (() -> Void)?
    func write(_ value: String) {
        if !losesWrites { secret = value }
        onWrite?()
    }
    func canStore() -> Bool { !losesWrites }
}

func tempDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("arsel-tests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

let quietLog = ArselLog(level: .none)

extension Drainer.Context {
    static func testContext() -> Drainer.Context {
        Drainer.Context(
            clientKey: "pub_test",
            baseUrl: URL(string: "https://api.example.test")!,
            installationId: "install-1")
    }
}

func makeQueuedEvent(
    id: String = UUID().uuidString,
    name: String = "order.placed",
    createdAtMs: Int64 = nowMillis(),
    externalId: String? = nil
) -> QueuedRequest {
    var body: [String: Any] = [
        "event": name,
        "anonymous_id": "anon-1",
        "data": [:] as [String: Any],
        "timestamp": EventBodies.iso8601(timestampMs: createdAtMs),
    ]
    if let externalId { body["external_id"] = externalId }
    let json = String(data: try! JSONSerialization.data(withJSONObject: body), encoding: .utf8)!
    return QueuedRequest(id: id, kind: .event, body: json, dedupeKey: nil, createdAtMs: createdAtMs)
}

func makeQueuedEngagement(id: String = UUID().uuidString, messageId: String = "mid-1") -> QueuedRequest {
    let record = EngagementRecord(messageId: messageId, eventType: .opened, timestampMs: nowMillis())
    let json = String(data: try! JSONSerialization.data(withJSONObject: record.toJSON()), encoding: .utf8)!
    return QueuedRequest(id: id, kind: .engagement, body: json, dedupeKey: nil, createdAtMs: nowMillis())
}
