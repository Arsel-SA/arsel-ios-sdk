import XCTest
@testable import Arsel

/// The inbox and in-app messages need a registered device, not push. End to end through `ArselCore`.
final class RegistrationWithoutTokenTests: XCTestCase {
    private var directory = tempDirectory()
    private let backend = FakeBackend()
    private let secrets = InMemorySecretStore()
    private var nowMs: Int64 = 1_796_000_000_000
    private var attempts = 0

    private func makeCore() -> ArselCore {
        ArselCore(
            config: ArselConfig(clientKey: "pub_test", baseUrl: "https://api.example.test", logLevel: .none),
            directory: directory, transport: backend, secrets: secrets,
            clock: { self.nowMs }, deviceSnapshot: { DeviceSnapshot() }, wakeUp: { _, _, _ in })
    }

    /// Lets the drains the calls before it caused run, each at its own pace.
    private func run(_ core: ArselCore) {
        for _ in 0..<6 { _ = core.diagnostics() }
    }

    private func countAttempts() {
        backend.onRequest = { if $0.hasSuffix("/push/subscriptions") { self.attempts += 1 } }
    }

    private var tokens: [String?] { backend.registrations.map { $0["deviceToken"] as? String } }

    func testAPhoneWithoutATokenRegistersOnceAndAgainWhenOneComes() {
        let core = makeCore()
        core.onForeground()
        run(core)
        core.onForeground()
        run(core)
        XCTAssertEqual(tokens, [nil])
        for key in ["vendor", "apnsEnvironment"] { XCTAssertNil(backend.registrations[0][key], key) }
        XCTAssertNotNil(secrets.secret)

        core.setPushToken("aa", vendor: .apns)
        run(core)
        XCTAssertEqual(tokens, [nil, "aa"])
        XCTAssertEqual(
            backend.registrations[0]["installationId"] as? String, backend.registrations[1]["installationId"] as? String)
        XCTAssertEqual(core.diagnostics().pendingRequests, 0)
    }

    func testALogoutWithoutATokenMovesTheDevice() {
        let core = makeCore()
        core.onForeground()
        run(core)
        core.reset()
        run(core)
        XCTAssertEqual(tokens, [nil, nil])
        XCTAssertEqual(backend.registrations.last?["anonymousId"] as? String, core.anonymousId)
    }

    func testWithPushOffThePhoneRegistersWithoutItsTokenAndSendsItOncePushIsOn() {
        backend.hasPushOff = true
        countAttempts()
        let core = makeCore()
        core.setPushToken("aa", vendor: .apns)
        run(core)
        XCTAssertEqual(tokens, [nil])
        XCTAssertNotNil(secrets.secret)

        // What needs a registered device no longer waits, nor does the next person.
        core.engagement(EngagementRecord(messageId: "m1", eventType: .opened, timestampMs: nowMs))
        run(core)
        XCTAssertEqual(backend.sent("/push/engagements").count, 1)
        core.reset()
        run(core)
        XCTAssertEqual(backend.registrations.last?["anonymousId"] as? String, core.anonymousId)

        backend.hasPushOff = false
        nowMs += 10 * 60 * 1000
        core.onForeground()
        run(core)
        XCTAssertEqual(tokens.last, "aa")
        XCTAssertEqual(core.diagnostics().pendingRequests, 0)
    }

    /// An hour with push off, the app used every ten seconds, and requests that do get through.
    func testWithPushOffTheTokenIsOfferedAtItsOwnPace() {
        backend.hasPushOff = true
        countAttempts()
        let core = makeCore()
        for step in 0..<360 {
            nowMs += 10_000
            core.setPushToken("aa", vendor: .apns)
            core.onForeground()
            core.engagement(EngagementRecord(messageId: "m\(step)", eventType: .opened, timestampMs: nowMs))
            run(core)
        }
        XCTAssertEqual(backend.sent("/push/engagements").flatMap { $0["events"] as! [Any] }.count, 360)
        XCTAssertEqual(tokens, [nil], "registered without it once")
        XCTAssertLessThanOrEqual(attempts, 20)
    }

    /// The app can reach phones before the server takes a registration without a token.
    func testAnOlderServerIsAskedAtTheDevicesOwnPaceAndGetsTheTokenAtOnce() {
        backend.needsToken = true
        for isPushOff in [false, true] {
            directory = tempDirectory()
            secrets.secret = nil
            backend.hasPushOff = isPushOff
            attempts = 0
            countAttempts()
            let before = steps(), registered = tokens.count
            let core = makeCore()
            for step in 0..<360 {
                nowMs += 10_000
                core.onForeground()
                core.track("step.\(step)")
                run(core)
            }
            XCTAssertLessThanOrEqual(attempts, 20, "push off: \(isPushOff)")
            XCTAssertEqual(steps() - before, 360)

            core.setPushToken("aa", vendor: .apns)
            run(core)
            if isPushOff {
                XCTAssertEqual(tokens.count, registered)
                backend.hasPushOff = false
                nowMs += 86_400_000
                core.onForeground()
                run(core)
            }
            XCTAssertEqual(tokens.dropFirst(registered), ["aa"])
            XCTAssertEqual(core.diagnostics().pendingRequests, 0)
        }
    }

    private func steps() -> Int {
        backend.sent("/events/send").flatMap { $0["events"] as? [[String: Any]] ?? [$0] }
            .filter { ($0["event"] as? String)?.hasPrefix("step.") == true }.count
    }

    /// The server learns the anonymous ID of the inbox from a registration, and 1.4.1 sent its last one
    /// before the server kept it.
    func testAPhoneThat141RegisteredRegistersOnceMore() throws {
        for optedOut in [false, true] {
            directory = tempDirectory()
            try Data(#"{"schemaVersion":2,"installationId":"i","anonymousId":"a","pushToken":"aa","pushVendor":"apns","optedOut":\#(optedOut),"installReported":true,"lastRegisteredFingerprint":"old"}"#.utf8)
                .write(to: directory.appendingPathComponent("state.json"))
            backend.secrets["i"] = "good"
            secrets.secret = "good"
            let before = tokens.count
            let core = makeCore()
            for _ in 0..<3 {
                core.onForeground()
                run(core)
            }
            XCTAssertEqual(Array(tokens.dropFirst(before)), ["aa"])
            XCTAssertEqual(core.diagnostics().installationId, "i")
            XCTAssertEqual(core.diagnostics().optedOut, optedOut)
        }
    }
}
