import XCTest
@testable import Arsel

/// A logout has to move the device off the last person whatever else happened. End to end through
/// `ArselCore`.
final class LogoutTests: XCTestCase {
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

    func testLogoutAfterOptOutStillMovesTheDevice() async {
        let core = await registeredCore()
        core.optOut()
        await settle(core)

        core.reset()
        await settle(core)

        XCTAssertEqual(backend.registrations.count, 2)
        XCTAssertEqual(backend.registrations.last?["anonymousId"] as? String, core.anonymousId)
        XCTAssertTrue(core.diagnostics().optedOut)

        core.setPushToken("bb", vendor: .apns)
        await settle(core)
        XCTAssertEqual(backend.registrations.count, 2, "nothing else registers an opted-out device")
    }

    func testOptedOutDeviceTheServerNeverSawIsNotRegisteredByALogout() async {
        let core = makeCore()
        core.optOut()
        core.setPushToken("aa", vendor: .apns)
        core.reset()
        engage(core, "m1")
        core.onForeground()
        await settle(core)
        XCTAssertTrue(backend.registrations.isEmpty)
    }

    /// 1.4.1: an opt-out, then a logout, forgot the registration and never sent the new one.
    func testADeviceThat141LeftWithTheLastPersonMovesAfterTheUpgrade() async throws {
        try Data(#"{"schemaVersion":2,"installationId":"i","anonymousId":"b","pushToken":"aa","pushVendor":"apns","optedOut":true,"installReported":true}"#.utf8)
            .write(to: directory.appendingPathComponent("state.json"))
        backend.secrets["i"] = "good"
        secrets.secret = "good"
        let core = makeCore()
        core.onForeground()
        await settle(core)
        XCTAssertEqual(backend.registrations.map { $0["anonymousId"] as? String }, ["b"])

        core.reset()
        core.onForeground()
        await settle(core)
        XCTAssertEqual(backend.registrations.last?["anonymousId"] as? String, core.anonymousId)
        XCTAssertGreaterThan(backend.catalogueFetches, 0)
        XCTAssertTrue(core.diagnostics().optedOut)
    }

    /// The Keychain outlives the app. Nothing of this installation is registered, whatever secret is left.
    func testAnOptOutAfterAReinstallIsNotTakenForWhat141Left() async {
        secrets.secret = "of the app before"
        var core = makeCore()
        core.optOut()
        await settle(core)
        _ = StateStore(directory: directory, log: quietLog).installationIdOrCreate()

        core = makeCore()
        core.setPushToken("aa", vendor: .apns)
        core.onForeground()
        await settle(core)

        XCTAssertEqual(backend.registrations.count, 0)
        XCTAssertTrue(core.diagnostics().optedOut)
    }

    // MARK: Whose in-app messages

    func testAMessageOnScreenIsClosedWhenThePersonChanges() async {
        let core = await registeredCore()
        var closed = 0
        core.inApp.closeShown = { closed += 1 }
        core.identify(externalId: "A")
        XCTAssertEqual(closed, 0, "the first login is the same person")
        core.identify(externalId: "B")
        XCTAssertEqual(closed, 1)
        core.reset()
        XCTAssertEqual(closed, 2)
    }

    private func watchShown(_ core: ArselCore) -> () -> [String] {
        var shown: [String] = []
        core.setInAppPresenter { shown.append($0.messageId); core.releaseInAppSlot() }
        return { _ = core.diagnostics(); return shown }
    }

    func testLogoutAndChangeOfPersonLeaveNoneOfTheLastPersonsMessages() async {
        for change in [{ $0.reset() }, { $0.identify(externalId: "B") }] as [(ArselCore) -> Void] {
            startOver()
            let core = await registeredCore()
            core.identify(externalId: "A")
            let personA = core.anonymousId
            core.onForeground()
            await settle(core)
            let shown = watchShown(core)
            core.track("show")
            XCTAssertEqual(shown(), ["for-\(personA)"])

            // Offline: nothing old, no request for more, and no event lost.
            backend.isDown = true
            change(core)
            XCTAssertNotEqual(core.anonymousId, personA)
            core.onInAppSyncRequested()
            core.track("show")
            await settle(core)
            XCTAssertEqual(shown().count, 1)
            let restored = InAppStore(directory: directory, log: quietLog).current.catalogueBody
            XCTAssertNil(restored)

            backend.isDown = false
            let fetches = backend.catalogueFetches
            await settle(core)
            XCTAssertEqual(backend.catalogueFetches, fetches + 1, "the confirmation fetches by itself")
            XCTAssertEqual(
                backend.sent("/events/send").flatMap { $0["events"] as? [[String: Any]] ?? [$0] }
                    .filter { $0["event"] as? String == "show" }.count, 2)
            core.track("show")
            XCTAssertEqual(shown().last, "for-\(core.anonymousId)")
        }
    }

    func testNothingIsFetchedWhileTheServerHasNotHeardOfTheLogout() async {
        let core = await registeredCore()
        backend.missingRoute = "/push/subscriptions"
        core.reset()
        core.onInAppSyncRequested()
        await settle(core)
        XCTAssertEqual(backend.catalogueFetches, 0)
    }

    func testUnconfirmedLogoutIsSentAgainAfterARelaunch() async {
        var core: ArselCore? = await registeredCore()
        backend.isDown = true
        core?.reset()
        _ = core?.diagnostics()
        core = nil
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("queue.json"))

        backend.isDown = false
        let relaunched = makeCore()
        relaunched.onForeground()
        await settle(relaunched)
        XCTAssertEqual(backend.registrations.last?["anonymousId"] as? String, relaunched.anonymousId)
        XCTAssertGreaterThan(backend.catalogueFetches, 0)
    }

    /// A request can hold the serial queue for seconds, with the next person already looking.
    func testLogoutCountsWhileARequestIsStillOnTheWire() async {
        let core = await registeredCore()
        core.onForeground()
        await settle(core)
        let shown = watchShown(core)
        _ = shown()
        let chosenFor = core.inApp.audience
        XCTAssertTrue(core.inApp.isCurrent(chosenFor))

        let onTheWire = expectation(description: "request")
        let release = DispatchSemaphore(value: 0)
        backend.onRequest = { [weak backend] _ in
            backend?.onRequest = nil
            onTheWire.fulfill()
            _ = release.wait(timeout: .now() + 5)
        }
        core.track("other")
        await fulfillment(of: [onTheWire], timeout: 5)
        core.track("show") // chosen for the last person, but not looked at before the logout
        core.reset()
        XCTAssertFalse(core.inApp.isCurrent(chosenFor), "a delayed message is dropped at once")
        release.signal()
        XCTAssertEqual(shown(), [])
        XCTAssertTrue(core.inApp.isCurrent(core.inApp.audience))
    }

    func testReadingTheAnonymousIdDoesNotWaitForTheNetwork() async {
        let core = await registeredCore()
        let onTheWire = expectation(description: "request")
        let release = DispatchSemaphore(value: 0)
        backend.onRequest = { [weak backend] _ in
            backend?.onRequest = nil
            onTheWire.fulfill()
            _ = release.wait(timeout: .now() + 2)
        }
        core.track("x")
        await fulfillment(of: [onTheWire], timeout: 5)
        let started = Date()
        _ = core.anonymousId
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        release.signal()
    }
}
