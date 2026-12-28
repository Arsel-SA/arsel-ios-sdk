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

/// Answers as the backend does: a secret only with the registration that creates an installation, a
/// bare 404 for a device it refuses, a 404 that names the path for a route it does not have, and
/// in-app messages of whoever the device was last registered for.
final class FakeBackend: Transport {
    var secrets: [String: String] = [:]
    var isDown = false
    var givesSecrets = true
    /// Knows no registration at all, as with a client key it does not have.
    var refusesRegistration = false
    /// The organization has push switched off: a push token gets the same bare 404.
    var hasPushOff = false
    /// Released before devices could register without a token. With push off it answers 404 to every one.
    var needsToken = false
    /// Refuses every device and forgets it, so the next registration brings a secret it refuses too.
    var refusesDevices = false
    var missingRoute: String?
    /// Runs while a request is on the wire.
    var onRequest: ((String) -> Void)?
    private(set) var requests: [(path: String, body: [String: Any])] = []
    private(set) var catalogueFetches = 0
    fileprivate(set) var contact = ""
    let inbox = FakeInbox()

    var registrations: [[String: Any]] { sent("/push/subscriptions") }

    func sent(_ route: String) -> [[String: Any]] {
        requests.filter { $0.path.hasSuffix(route) }.map(\.body)
    }

    func post(url: URL, body: Data, headers: [String: String], authenticated: Bool) -> TransportResponse {
        onRequest?(url.path)
        if isDown { return answer(CODE_NO_RESPONSE, "", authenticated) }
        let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
        let id = json["installationId"] as? String ?? ""
        if let missingRoute, url.path.hasSuffix(missingRoute) {
            return answer(404, #"{"message":"Cannot POST \#(url.path)"}"#, authenticated)
        }
        if authenticated, refusesDevices || secrets[id] == nil || secrets[id] != headers["X-Arsel-Device-Auth"] {
            if refusesDevices { secrets[id] = nil }
            return answer(404, Self.refusal(url), authenticated)
        }
        if url.path.hasSuffix("/push/subscriptions") {
            if refusesRegistration || (hasPushOff && (needsToken || json["deviceToken"] != nil)) {
                return answer(404, #"{"message":"Not Found"}"#, authenticated)
            }
            if needsToken, json["deviceToken"] == nil {
                return answer(400, #"{"message":"deviceToken is required for android and ios"}"#, authenticated)
            }
        }
        if url.path.hasSuffix("/app-inbox/actions") { return inbox.act(json, headers: headers) }
        requests.append((url.path, json))
        guard url.path.hasSuffix("/push/subscriptions") else { return answer(202, "{}", authenticated) }
        contact = json["anonymousId"] as? String ?? ""
        if secrets[id] != nil || !givesSecrets { return answer(200, #"{"status":"ACTIVE"}"#, authenticated) }
        secrets[id] = "secret-of-\(id)"
        return answer(201, #"{"status":"ACTIVE","deviceSecret":"secret-of-\#(id)"}"#, authenticated)
    }

    func get(url: URL, headers: [String: String], authenticated: Bool) -> TransportResponse {
        onRequest?(url.path)
        if isDown { return answer(CODE_NO_RESPONSE, "", authenticated) }
        if url.path.contains("/app-inbox/") { return inbox.list(url: url, headers: headers, backend: self) }
        catalogueFetches += 1
        return answer(200, FakeBackend.catalogue("for-\(contact)"), authenticated)
    }

    static func catalogue(_ id: String) -> String {
        #"{"bundleVersion":"v","ttlSeconds":900,"messages":[{"campaignId":"c","messageId":"\#(id)","layout":"MODAL","trigger":{"type":"CUSTOM_EVENT","eventName":"show"},"displayRules":{"minSecondsBetween":0},"content":{"headline":"h"}}]}"#
    }

    /// The inbox names the reason, the older routes answer a bare 404.
    fileprivate static func refusal(_ url: URL) -> String {
        url.path.contains("/app-inbox/")
            ? #"{"code":"device_not_found","message":"Device not found"}"# : #"{"message":"Not Found"}"#
    }

    fileprivate func answer(_ code: Int, _ body: String, _ authenticated: Bool) -> TransportResponse {
        TransportResponse(
            result: code == CODE_NO_RESPONSE ? .retryable : classify(code: code, authenticated: authenticated),
            code: code, body: Data(body.utf8), retryAfterMs: nil)
    }
}

/// The inbox routes: one list for each installation and anonymous ID, with card IDs of its own.
final class FakeInbox {
    /// The campaigns that are live, in the order the server shows them.
    var campaigns = ["c1", "c2"]
    /// More fields for a card, by campaign, or a value that replaces the card.
    var extra: [String: [String: Any]] = [:]
    var raw: [Any] = []
    var person: Any?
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
    private var owner = ""

    func forget() { states = [:] }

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
            return backend.answer(404, FakeBackend.refusal(url), true)
        }
        owner = "\(id)/\(backend.contact)"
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
            guard cardId.hasSuffix("-of-\(owner)") else { continue }
            let implied = ["read": ["viewed", "read"], "clicked": ["viewed", "read", "clicked"]][type] ?? [type]
            states[cardId, default: []].formUnion(implied)
            counted.append("\(cardId.prefix(while: { $0 != "-" })) \(type)")
        }
        return MockTransport.ok(body: #"{"results":[]}"#)
    }

    private func scripted() -> TransportResponse? {
        guard !answers.isEmpty else { return nil }
        let next = answers.removeFirst()
        return TransportResponse(
            result: next.code == CODE_NO_RESPONSE ? .retryable : classify(code: next.code, authenticated: true),
            code: next.code, body: nil, retryAfterMs: next.retryAfterMs)
    }
}

final class InMemorySecretStore: SecretStore {
    var secret: String?
    /// As a Keychain with a wrong access group: every write is lost.
    var losesWrites = false
    func read() -> String? { secret }
    func write(_ value: String) { if !losesWrites { secret = value } }
    func removeSecret() { secret = nil }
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
