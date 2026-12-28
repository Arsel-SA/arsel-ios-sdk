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
    /// Released before devices could register without a token.
    var needsToken = false
    /// Refuses every device and forgets it, so the next registration brings a secret it refuses too.
    var refusesDevices = false
    var missingRoute: String?
    /// Runs while a request is on the wire.
    var onRequest: ((String) -> Void)?
    private(set) var requests: [(path: String, body: [String: Any])] = []
    private(set) var catalogueFetches = 0
    private var contact = ""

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
            return answer(404, #"{"message":"Not Found"}"#, authenticated)
        }
        if url.path.hasSuffix("/push/subscriptions") {
            if refusesRegistration || (hasPushOff && json["deviceToken"] != nil) {
                return answer(404, #"{"message":"Not Found"}"#, authenticated)
            }
            if needsToken, json["deviceToken"] == nil {
                return answer(400, #"{"message":"deviceToken is required for android and ios"}"#, authenticated)
            }
        }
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
        catalogueFetches += 1
        return answer(200, FakeBackend.catalogue("for-\(contact)"), authenticated)
    }

    static func catalogue(_ id: String) -> String {
        #"{"bundleVersion":"v","ttlSeconds":900,"messages":[{"campaignId":"c","messageId":"\#(id)","layout":"MODAL","trigger":{"type":"CUSTOM_EVENT","eventName":"show"},"displayRules":{"minSecondsBetween":0},"content":{"headline":"h"}}]}"#
    }

    private func answer(_ code: Int, _ body: String, _ authenticated: Bool) -> TransportResponse {
        TransportResponse(
            result: code == CODE_NO_RESPONSE ? .retryable : classify(code: code, authenticated: authenticated),
            code: code, body: Data(body.utf8), retryAfterMs: nil)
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
