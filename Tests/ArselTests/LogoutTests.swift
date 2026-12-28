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

    /// It needs the inbox, not push: the token stays on the phone and the opt-out goes out.
    func testOptedOutDeviceTheServerNeverSawRegistersWithoutItsToken() async {
        let core = makeCore()
        core.optOut()
        core.setPushToken("aa", vendor: .apns)
        core.reset()
        engage(core, "m1")
        core.onForeground()
        await settle(core)
        XCTAssertEqual(backend.registrations.last?["anonymousId"] as? String, core.anonymousId)
        XCTAssertTrue(backend.registrations.allSatisfy { $0["deviceToken"] == nil })
        XCTAssertEqual(backend.sent("/push/subscriptions/unsubscribe").count, 1)
        XCTAssertTrue(core.diagnostics().optedOut)
        let count = backend.registrations.count

        core.setPushToken("bb", vendor: .apns)
        core.setEnablementStatus(.authorized)
        core.onForeground()
        await settle(core)
        XCTAssertEqual(backend.registrations.count, count, "a token changes nothing after an opt-out")

        // Not even when the device has to come back as a new installation.
        secrets.secret = nil
        core.onForeground()
        await settle(core)
        XCTAssertNotNil(secrets.secret)
        XCTAssertTrue(backend.registrations.allSatisfy { $0["deviceToken"] == nil })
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

        XCTAssertEqual(backend.registrations.count, 1)
        XCTAssertNil(backend.registrations.last?["deviceToken"], "a device 1.4.1 had registered would send it")
        XCTAssertEqual(backend.sent("/push/subscriptions/unsubscribe").count, 1)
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

    /// Calls `change` while a request hangs, and returns the app as it starts again after it was killed then.
    private func startAfterAKill(duringAnEventBefore change: (ArselCore) -> Void) async throws -> ArselCore {
        let core = await registeredCore()
        core.identify(externalId: "A", email: "a@example.test")
        core.onForeground()
        await settle(core)
        let onTheWire = expectation(description: "request")
        let release = DispatchSemaphore(value: 0)
        backend.onRequest = { [weak backend] _ in
            backend?.onRequest = nil
            onTheWire.fulfill()
            _ = release.wait(timeout: .now() + 5)
        }
        core.track("slow")
        await fulfillment(of: [onTheWire], timeout: 5)
        change(core)
        let left = tempDirectory().appendingPathComponent("left")
        try FileManager.default.copyItem(at: directory, to: left)
        release.signal()
        await settle(core)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("next-person.json").path),
            "of no more use once the state has it")
        directory = left
        return makeCore()
    }

    private func lastEvent(_ name: String) -> [String: Any]? {
        backend.sent("/events/send").flatMap { $0["events"] as? [[String: Any]] ?? [$0] }
            .last { $0["event"] as? String == name }
    }

    func testALogoutOutlivesAKillWhileARequestIsOnTheWire() async throws {
        var loggedOutId: String?
        let next = try await startAfterAKill {
            $0.reset()
            loggedOutId = $0.anonymousId
        }
        XCTAssertEqual(next.anonymousId, loggedOutId)
        XCTAssertFalse(next.diagnostics().hasAssertedIdentity)
        XCTAssertNil(InAppStore(directory: directory, log: quietLog).current.catalogueBody)

        next.track("later")
        next.onForeground()
        await settle(next)
        XCTAssertNotNil(lastEvent("later"))
        XCTAssertNil(lastEvent("later")?["external_id"])
        XCTAssertEqual(lastEvent("later")?["anonymous_id"] as? String, loggedOutId)
        XCTAssertEqual(backend.registrations.last?["anonymousId"] as? String, loggedOutId, "the device moves too")
        // It was noted once and is not applied again.
        next.identify(externalId: "C")
        await settle(next)
        XCTAssertTrue(makeCore().diagnostics().hasAssertedIdentity)
    }

    func testAnotherLoginOutlivesAKillWhileARequestIsOnTheWire() async throws {
        let changes: [(ArselCore) -> Void] = [
            { $0.identify(externalId: "B") },
            { $0.reset(); $0.identify(externalId: "B") },
        ]
        for change in changes {
            startOver()
            var id: String?
            let next = try await startAfterAKill { change($0); id = $0.anonymousId }
            next.track("later")
            await settle(next)
            XCTAssertEqual(lastEvent("later")?["external_id"] as? String, "B")
            XCTAssertNil(lastEvent("later")?["email"], "that was the last person's")
            XCTAssertEqual(lastEvent("later")?["anonymous_id"] as? String, id)
        }
    }

    /// The state has the logout already, or there was none: the login is the only thing left to lose.
    func testALoginOutlivesAKillWhileARequestIsOnTheWire() async throws {
        for isAfterLogout in [true, false] {
            startOver()
            let core = await registeredCore()
            let firstId = core.anonymousId
            let onTheWire = expectation(description: "request")
            let release = DispatchSemaphore(value: 0)
            backend.onRequest = { [weak backend] path in
                guard path.hasSuffix(isAfterLogout ? "/push/subscriptions" : "/events/send") else { return }
                backend?.onRequest = nil
                onTheWire.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
            if isAfterLogout { core.reset() } else { core.track("slow") }
            await fulfillment(of: [onTheWire], timeout: 5)
            let id = core.anonymousId
            XCTAssertEqual(id == firstId, !isAfterLogout)
            core.identify(externalId: "B")
            let left = tempDirectory().appendingPathComponent("left")
            try FileManager.default.copyItem(at: directory, to: left)
            release.signal()
            await settle(core)
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("next-person.json").path))

            directory = left
            let next = makeCore()
            XCTAssertEqual(next.anonymousId, id, "a login keeps the anonymous history")
            next.track("later")
            await settle(next)
            XCTAssertEqual(lastEvent("later")?["external_id"] as? String, "B")
            XCTAssertEqual(lastEvent("later")?["anonymous_id"] as? String, id)
        }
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
