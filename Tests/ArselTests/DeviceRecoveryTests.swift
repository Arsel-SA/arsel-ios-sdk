import XCTest
@testable import Arsel

/// A device whose secret is gone or refused has to come back by itself. End to end through `ArselCore`.
final class DeviceRecoveryTests: XCTestCase {
    private var directory: URL!
    private var backend: FakeBackend!
    private var secrets: InMemorySecretStore!
    private var nowMs: Int64 = 1_796_000_000_000
    private var wakeUps = 0
    private var attempts: [String: Int] = [:]

    override func setUp() {
        super.setUp()
        startOver()
    }

    private func startOver() {
        directory = tempDirectory()
        backend = FakeBackend()
        secrets = InMemorySecretStore()
        wakeUps = 0
        attempts = [:]
    }

    private func makeCore() -> ArselCore {
        ArselCore(
            config: ArselConfig(clientKey: "pub_test", baseUrl: "https://api.example.test", logLevel: .none),
            directory: directory, transport: backend, secrets: secrets,
            clock: { self.nowMs }, deviceSnapshot: { DeviceSnapshot() },
            wakeUp: { _, _, _ in self.wakeUps += 1 })
    }

    /// Lets the drains the calls before it caused run, without `flushNow()`, which waits for nothing.
    private func run(_ core: ArselCore) {
        for _ in 0..<4 { _ = core.diagnostics() }
    }

    /// Every request on the wire, answered or refused.
    private func countAttempts() {
        backend.onRequest = { path in self.attempts[String(path.split(separator: "/").last!), default: 0] += 1 }
    }

    /// Somebody who opens the app and does something every hour, for `days`.
    private func use(_ core: ArselCore, days: Int) {
        for hour in 0..<(days * 24) {
            nowMs += 60 * 60 * 1000
            core.setPushToken("aa", vendor: .apns)
            core.onForeground()
            core.track("hour.\(hour)")
            run(core)
        }
    }

    private func sentEvents() -> [String] {
        backend.sent("/events/send").flatMap { $0["events"] as? [[String: Any]] ?? [$0] }.compactMap { $0["event"] as? String }
    }

    /// Twice: work queued by the first drain (a refresh, a registration) runs before the second.
    private func settle(_ core: ArselCore) async {
        await core.flushNow()
        await core.flushNow()
    }

    private func registeredCore() async -> ArselCore {
        let core = makeCore()
        core.setPushToken("aa", vendor: .apns)
        await settle(core)
        return core
    }

    private func engage(_ core: ArselCore, _ messageId: String) {
        core.engagement(EngagementRecord(messageId: messageId, eventType: .opened, timestampMs: nowMs))
    }

    private func installationId(_ core: ArselCore) -> String { core.diagnostics().installationId! }

    // MARK: The secret

    func testDeviceThatLostItsSecretComesBackAsANewInstallation() async {
        for held in [nil, "stale"] as [String?] {
            startOver()
            let core = await registeredCore()
            let old = installationId(core)
            secrets.secret = held

            engage(core, "m1")
            await settle(core)

            XCTAssertNotEqual(installationId(core), old)
            XCTAssertEqual(secrets.secret, "secret-of-\(installationId(core))")
            XCTAssertEqual(backend.sent("/push/engagements").count, 1)
            XCTAssertEqual(core.diagnostics().pendingRequests, 0)
            // The old installation moved to this person first, or the server would hand back its last one.
            let last = backend.registrations.suffix(2)
            XCTAssertEqual(last.first?["installationId"] as? String, old)
            XCTAssertEqual(last.first?["anonymousId"] as? String, last.last?["anonymousId"] as? String)
            XCTAssertEqual(last.last?["deviceToken"] as? String, "aa")
        }
    }

    func testMissingSecretIsRepairedOnForegroundWithNothingQueued() async {
        let core = await registeredCore()
        secrets.secret = nil
        core.onForeground()
        await settle(core)
        XCTAssertEqual(secrets.secret, "secret-of-\(installationId(core))")
    }

    func testRouteTheServerDoesNotHaveCostsNeitherTheSecretNorTheInstallation() async {
        let core = await registeredCore()
        let id = installationId(core)
        backend.missingRoute = "/push/engagements"

        engage(core, "m1")
        await settle(core)

        XCTAssertEqual(secrets.secret, "secret-of-\(id)")
        XCTAssertEqual(installationId(core), id)
        XCTAssertEqual(backend.registrations.count, 1)
    }

    func testServerThatNeverGivesASecretIsNotAskedOverAndOver() async {
        backend.givesSecrets = false
        let core = await registeredCore()
        let before = backend.registrations.count
        engage(core, "m1")
        run(core)
        XCTAssertLessThanOrEqual(backend.registrations.count - before, 2)
    }

    func testOneNewInstallationAnHourAtMost() async {
        let core = await registeredCore()
        secrets.secret = nil
        engage(core, "m1")
        await settle(core)
        let id = installationId(core)

        secrets.secret = nil
        engage(core, "m2")
        await settle(core)
        XCTAssertEqual(installationId(core), id)

        nowMs += 60 * 60 * 1000
        await settle(core)
        XCTAssertNotEqual(installationId(core), id)
        XCTAssertEqual(backend.sent("/push/engagements").count, 2)
    }

    func testStorageThatCannotKeepASecretCostsNoInstallation() async {
        secrets.losesWrites = true
        let core = await registeredCore()
        let id = installationId(core)
        for _ in 0..<3 {
            nowMs += 2 * 60 * 60 * 1000
            core.onForeground()
            await settle(core)
        }
        XCTAssertEqual(installationId(core), id)
        XCTAssertEqual(Set(backend.registrations.compactMap { $0["installationId"] as? String }), [id])

        // Repaired, for example by an app update: the device comes back.
        secrets.losesWrites = false
        nowMs += 2 * 60 * 60 * 1000
        core.onForeground()
        await settle(core)
        XCTAssertEqual(secrets.secret, "secret-of-\(installationId(core))")
    }

    func testRefusedRegistrationHoldsBackOnlyWhatDependsOnIt() async {
        let core = await registeredCore()
        backend.refusesRegistration = true
        core.reset()
        core.track("after")
        engage(core, "m1")
        core.optOut()
        await settle(core)

        XCTAssertEqual(backend.sent("/events/send").last?["event"] as? String, "after")
        XCTAssertEqual(backend.sent("/events/send").last?["anonymous_id"] as? String, core.anonymousId)
        // The server still has the device as the last person's, and the opt-out is the next one's.
        XCTAssertEqual(backend.sent("/push/subscriptions/unsubscribe").count, 0)
        XCTAssertEqual(backend.sent("/push/engagements").count, 0)

        backend.refusesRegistration = false
        await settle(core)
        XCTAssertEqual(deviceCalls().suffix(3), ["subscriptions", "engagements", "unsubscribe"])
        XCTAssertEqual(backend.registrations.last?["anonymousId"] as? String, core.anonymousId)
        XCTAssertEqual(core.diagnostics().pendingRequests, 0)
    }

    private func deviceCalls() -> [String] {
        backend.requests.map(\.path).filter { $0.contains("/push/") }.map { String($0.split(separator: "/").last!) }
    }

    func testAnOptOutMadeBeforeTheLogoutGoesOutWithoutTheRefusedRegistration() async {
        let core = await registeredCore()
        backend.isDown = true
        core.optOut()
        core.reset()
        run(core)
        backend.isDown = false
        backend.refusesRegistration = true
        await settle(core)
        XCTAssertEqual(deviceCalls(), ["subscriptions", "unsubscribe"])
    }

    func testTheOptOutsOfTwoPeopleEachGoOutAroundTheLogout() async {
        let core = await registeredCore()
        backend.isDown = true
        core.optOut()
        core.reset()
        core.optOut()
        core.optOut()
        run(core)
        backend.isDown = false
        await settle(core)
        XCTAssertEqual(deviceCalls(), ["subscriptions", "unsubscribe", "subscriptions", "unsubscribe"])
        XCTAssertEqual(core.diagnostics().pendingRequests, 0)
    }

    /// Without a secret the first one can only go once the device has moved, where the second one counts.
    func testTheOptOutsOfTwoPeopleDoNotBothCountForTheSecond() async {
        let core = await registeredCore()
        secrets.secret = nil
        backend.isDown = true
        core.optOut()
        core.reset()
        core.optOut()
        run(core)
        backend.isDown = false
        await settle(core)
        XCTAssertEqual(deviceCalls().filter { $0 == "unsubscribe" }.count, 1)
        XCTAssertEqual(deviceCalls().last, "unsubscribe")
        XCTAssertEqual(core.diagnostics().pendingRequests, 0)
    }

    /// The newer registration goes to the end of the queue, behind the opt-out.
    func testANewTokenDoesNotLetAnOptOutOvertakeTheLogout() async {
        let core = await registeredCore()
        backend.isDown = true
        core.reset()
        core.optOut()
        core.setPushToken("bb", vendor: .apns)
        run(core)
        backend.isDown = false
        await settle(core)
        XCTAssertEqual(deviceCalls(), ["subscriptions", "subscriptions", "unsubscribe"])
        XCTAssertEqual(backend.registrations.last?["anonymousId"] as? String, core.anonymousId)
    }

    func testEventTrackedAfterARefusedRegistrationGoesOutAtOnce() {
        backend.refusesRegistration = true
        countAttempts()
        let core = makeCore()
        core.setPushToken("aa", vendor: .apns)
        run(core)
        for name in ["first", "second"] {
            core.track(name)
            engage(core, name)
            run(core)
            XCTAssertEqual(sentEvents().last, name)
        }
        XCTAssertEqual(attempts["subscriptions"], 2, "with the token and without it, then it waits for its own time")
        XCTAssertEqual(wakeUps, 0)

        backend.refusesRegistration = false
        nowMs += 8_000
        core.track("third")
        run(core)
        XCTAssertEqual(backend.registrations.count, 1)
        XCTAssertEqual(core.diagnostics().pendingRequests, 0)
    }

    /// Later drains know as little about whose device it is as the one that was refused.
    func testWhatDependsOnARefusedRegistrationWaitsInLaterDrainsToo() async {
        let core = await registeredCore()
        backend.refusesRegistration = true
        core.reset()
        run(core)
        engage(core, "m1")
        run(core)
        XCTAssertEqual(backend.sent("/push/engagements").count, 0)
    }

    /// 30 days of push switched off, with an opt-out made on the first.
    func testAnOptOutThatCannotBeSentCostsNothing() {
        backend.refusesRegistration = true
        countAttempts()
        let core = makeCore()
        core.setPushToken("aa", vendor: .apns)
        run(core)
        core.optOut()
        use(core, days: 30)

        XCTAssertEqual(sentEvents().filter { $0.hasPrefix("hour.") }.count, 30 * 24)
        XCTAssertEqual(core.diagnostics().pendingRequests, 2, "the opt-out and the registration")
        XCTAssertLessThanOrEqual(attempts["subscriptions"]!, 30 * 24 + 2)
        XCTAssertNil(attempts["unsubscribe"])
        XCTAssertEqual(wakeUps, 0)
        print("BOUND push off, 30 days, opted out:", attempts.sorted { $0.key < $1.key }, "wake-ups", wakeUps)

        backend.refusesRegistration = false
        use(core, days: 1)
        XCTAssertEqual(backend.registrations.count, 1)
        XCTAssertEqual(backend.sent("/push/subscriptions/unsubscribe").count, 1)
        XCTAssertEqual(core.diagnostics().pendingRequests, 0)
    }

    /// Opened every second, the device still asks at the pace of its own wait.
    func testARefusedRegistrationIsAskedForAtItsOwnPace() {
        backend.refusesRegistration = true
        countAttempts()
        let core = makeCore()
        for second in 0..<3_600 {
            nowMs += 1_000
            core.setPushToken("aa", vendor: .apns)
            core.onForeground()
            core.track("second.\(second)")
            run(core)
        }
        XCTAssertLessThanOrEqual(attempts["subscriptions"]!, 20)
        XCTAssertEqual(sentEvents().filter { $0.hasPrefix("second.") }.count, 3_600)
        print("BOUND push off, 1 hour of calls every second:", attempts.sorted { $0.key < $1.key }, "wake-ups", wakeUps)
    }

    /// Registrations go through, and every secret they bring is refused.
    func testAServerThatRefusesEverySecretIsAskedAtTheDevicesOwnPace() async {
        let core = await registeredCore()
        backend.refusesDevices = true
        countAttempts()
        core.optOut()
        for second in 0..<3_600 {
            nowMs += 1_000
            core.setPushToken("aa", vendor: .apns)
            core.onForeground()
            core.track("second.\(second)")
            run(core)
        }
        XCTAssertLessThanOrEqual(attempts["subscriptions"]!, 40)
        XCTAssertLessThanOrEqual(attempts["unsubscribe"]!, 40)
        XCTAssertEqual(sentEvents().filter { $0.hasPrefix("second.") }.count, 3_600)
        XCTAssertEqual(wakeUps, 0)
        print("BOUND every secret refused, 1 hour of calls every second:", attempts.sorted { $0.key < $1.key }, "wake-ups", wakeUps)

        backend.refusesDevices = false
        use(core, days: 1)
        XCTAssertEqual(backend.sent("/push/subscriptions/unsubscribe").count, 1)
        XCTAssertEqual(core.diagnostics().pendingRequests, 0)
    }

    func testARefusedDeviceIsNotRegisteredAgainEachTimeTheHostHandsOverItsToken() async {
        let core = await registeredCore()
        backend.refusesDevices = true
        countAttempts()
        engage(core, "m1")
        for _ in 0..<600 {
            nowMs += 1_000
            core.setPushToken("aa", vendor: .apns)
            run(core)
        }
        XCTAssertLessThanOrEqual(attempts["subscriptions"]!, 15)

        // A logout is not a repair: it goes out at once.
        let before = attempts["subscriptions"]!
        core.reset()
        run(core)
        XCTAssertEqual(attempts["subscriptions"], before + 1)
    }

    func testALogoutMadeOfflineReachesTheServerHoweverLate() async {
        let core = await registeredCore()
        backend.isDown = true
        core.reset()
        run(core)
        nowMs += 8 * 24 * 60 * 60 * 1000
        backend.isDown = false
        core.onForeground()
        run(core)
        XCTAssertEqual(backend.registrations.last?["anonymousId"] as? String, core.anonymousId)
    }

    // MARK: Opt-out

    /// 1.4.1 dropped the secret and what it knew of the registration on a 404, and kept the opt-out.
    func testAnOptOutRefusedOnAReleasedVersionGoesOutAndDelaysNothing() throws {
        try Data(#"{"installationId":"i","anonymousId":"a","pushToken":"aa","pushVendor":"apns","optedOut":true,"installReported":true}"#.utf8)
            .write(to: directory.appendingPathComponent("state.json"))
        let optOut = QueuedRequest(id: "o", kind: .unsubscribe, body: "{}", dedupeKey: "unsubscribe", createdAtMs: nowMs)
        try JSONEncoder().encode([optOut]).write(to: directory.appendingPathComponent("queue.json"))
        backend.secrets["i"] = "lost"
        backend.refusesRegistration = true
        let core = makeCore()
        for name in ["first", "second"] {
            core.track(name)
            run(core)
            XCTAssertEqual(sentEvents().last, name)
        }
        XCTAssertEqual(wakeUps, 0)

        backend.refusesRegistration = false
        use(core, days: 1)
        XCTAssertEqual(backend.sent("/push/subscriptions/unsubscribe").count, 1)
        XCTAssertEqual(core.diagnostics().pendingRequests, 0)
    }

    func testOptOutBeforeTheFirstRegistrationLandedWins() async {
        let core = makeCore()
        backend.isDown = true
        core.setPushToken("aa", vendor: .apns)
        await settle(core)
        core.optOut()
        backend.isDown = false
        await settle(core)

        let device = backend.requests.map(\.path).filter { $0.contains("/push/") }.map { $0.split(separator: "/").last! }
        XCTAssertEqual(device, ["subscriptions", "unsubscribe"])
        XCTAssertEqual(core.diagnostics().pendingRequests, 0)
    }

    func testOptOutDoesNotRunOutOfTime() async {
        let core = await registeredCore()
        backend.isDown = true
        core.optOut()
        await settle(core)
        backend.isDown = false
        nowMs += 8 * 24 * 60 * 60 * 1000
        await settle(core)
        XCTAssertEqual(backend.sent("/push/subscriptions/unsubscribe").count, 1)
    }

    func testOptOutReachesTheServerAfterALostSecret() async {
        let core = await registeredCore()
        secrets.secret = nil
        core.optOut()
        await settle(core)
        XCTAssertEqual(
            backend.sent("/push/subscriptions/unsubscribe").last?["installationId"] as? String, installationId(core))
    }
}
