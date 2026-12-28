import XCTest
@testable import Arsel

/// A device whose secret is gone or refused has to come back by itself. End to end through `ArselCore`.
final class DeviceRecoveryTests: XCTestCase {
    private var directory: URL!
    private var backend: FakeBackend!
    private var secrets: InMemorySecretStore!
    private var nowMs: Int64 = 1_796_000_000_000

    override func setUp() {
        super.setUp()
        startOver()
    }

    private func startOver() {
        directory = tempDirectory()
        backend = FakeBackend()
        secrets = InMemorySecretStore()
    }

    private func makeCore() -> ArselCore {
        ArselCore(
            config: ArselConfig(clientKey: "pub_test", baseUrl: "https://api.example.test", logLevel: .none),
            directory: directory, transport: backend, secrets: secrets,
            clock: { self.nowMs }, deviceSnapshot: { DeviceSnapshot() })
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
        await core.flushNow()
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
        XCTAssertEqual(backend.sent("/push/subscriptions/unsubscribe").count, 1)
        XCTAssertEqual(backend.sent("/push/engagements").count, 0)

        backend.refusesRegistration = false
        await settle(core)
        XCTAssertEqual(backend.sent("/push/engagements").count, 1)
        XCTAssertEqual(core.diagnostics().pendingRequests, 0)
    }

    // MARK: Opt-out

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
