import XCTest
@testable import Arsel

final class AccountSwitchTests: XCTestCase {
    private var device: TestDevice!

    override func setUp() {
        super.setUp()
        device = TestDevice()
    }

    private var lastRegisteredId: String? { device.backend.registrations.last?["anonymousId"] as? String }

    private var isCatalogueCached: Bool {
        InAppStore(directory: device.directory, log: quietLog).current.catalogueBody != nil
    }

    /// A registered device with `A` signed in and an in-app message in its cache.
    private func signInA() {
        device.launchRegistered()
        device.core.identify(externalId: "A", email: "a@example.test")
        device.open()
    }

    func testAnotherExternalIdStartsOverAndRegistersAgain() {
        signInA()
        let ofA = device.core.anonymousId
        XCTAssertTrue(isCatalogueCached)
        device.backend.isDown = true

        device.core.identify(externalId: "B")
        device.run()
        XCTAssertNotEqual(device.core.anonymousId, ofA)
        XCTAssertFalse(isCatalogueCached)
        XCTAssertNil(device.state.email)
        let fetches = device.backend.attempts("/in-app/bundle")
        device.core.onInAppSyncRequested()
        device.run()
        XCTAssertEqual(device.backend.attempts("/in-app/bundle"), fetches, "nothing is fetched before the server knows")

        device.backend.isDown = false
        device.nowMs += 10 * 60 * 1000
        device.open()
        XCTAssertEqual(lastRegisteredId, device.core.anonymousId)
        XCTAssertEqual(device.backend.events.last { $0["external_id"] as? String == "B" }?["anonymous_id"] as? String,
                       device.core.anonymousId)
        XCTAssertTrue(isCatalogueCached, "fetched again once confirmed")
    }

    func testFirstLoginAndTheSameLoginKeepTheAnonymousId() {
        device.launchRegistered()
        let id = device.core.anonymousId
        device.core.identify(externalId: "A")
        device.core.identify(externalId: "A")
        XCTAssertEqual(device.core.anonymousId, id)
        device.run()
        XCTAssertEqual(device.backend.registrations.count, 1)
    }

    private var identifies: [[String: Any]] {
        device.backend.events.filter { $0["event"] as? String == "arsel.identify" }
    }

    /// The last registration is followed by an event with this external ID and the same anonymous ID.
    private func assertIdentityFollowsTheRegistration(_ externalId: String, line: UInt = #line) {
        let requests = device.backend.requests
        let registered = requests.lastIndex { $0.path.hasSuffix("/push/subscriptions") } ?? -1
        XCTAssertEqual(lastRegisteredId, device.core.anonymousId, line: line)
        XCTAssertTrue(requests.dropFirst(registered + 1).contains { request in
            (request.body["events"] as? [[String: Any]] ?? [request.body]).contains {
                $0["external_id"] as? String == externalId && $0["anonymous_id"] as? String == lastRegisteredId
            }
        }, line: line)
    }

    func testTheIdentityFollowsEveryRegistration() {
        signInA()
        device.core.identify(externalId: "B")
        device.run()
        assertIdentityFollowsTheRegistration("B")
        XCTAssertEqual(identifies.filter { $0["external_id"] as? String == "B" }.count, 1)

        device.core.setPushToken("bb", vendor: .apns)
        device.run()
        assertIdentityFollowsTheRegistration("B")
        XCTAssertEqual(identifies.filter { $0["external_id"] as? String == "B" }.count, 2)

        // After an app update the session event is enough.
        device.appVersion = "2"
        device.nowMs += 24 * 60 * 60 * 1000
        device.launch()
        device.open()
        assertIdentityFollowsTheRegistration("B")
        XCTAssertEqual(identifies.filter { $0["external_id"] as? String == "B" }.count, 2)
    }

    func testAnEmailOrPhoneIsAlsoSentAfterARegistration() {
        for identify in [{ $0.identify(email: "a@example.test") }, { $0.identify(phoneNumber: "+966501234567") }]
            as [(ArselCore) -> Void] {
            device = TestDevice()
            device.launchRegistered()
            identify(device.core)
            device.run()
            XCTAssertEqual(identifies.count, 1)
            device.core.setPushToken("bb", vendor: .apns)
            device.run()
            XCTAssertEqual(identifies.count, 2)
        }
        device = TestDevice()
        device.launchRegistered()
        XCTAssertEqual(identifies.count, 0)
    }

    func testAnIdentityThatWasTriedBeforeTheRegistrationIsSentAgain() {
        signInA()
        device.backend.refusesRegistration = true
        device.backend.losesEventAnswers = true
        device.core.identify(externalId: "B")
        device.run()
        device.backend.refusesRegistration = false
        device.backend.losesEventAnswers = false
        device.nowMs += 60 * 60 * 1000
        device.engage("m1")
        assertIdentityFollowsTheRegistration("B")
    }

    /// The app ended after the registration was confirmed and before the identity was queued.
    func testTheIdentityFollowsTheRegistrationAfterACrash() throws {
        signInA()
        let queue = device.directory.appendingPathComponent("queue.json")
        let state = device.directory.appendingPathComponent("state.json")
        var left: Data?
        device.core.events.onEvent = { [directory = device.directory] name, _, _ in
            // The state as it was before this event.
            if name == "arsel.identify" { left = try? Data(contentsOf: directory.appendingPathComponent("state.json")) }
        }
        device.core.setPushToken("bb", vendor: .apns)
        device.run()
        try XCTUnwrap(left).write(to: state)
        try Data("[]".utf8).write(to: queue)
        let count = identifies.count
        device.launch()
        device.run()
        XCTAssertEqual(identifies.count, count + 1)
        device.launch()
        device.run()
        XCTAssertEqual(identifies.count, count + 1)
    }

    func testInAppMessagesAreLoadedAgainOnceTheIdentityWasAccepted() {
        let changes: [(ArselCore) -> Void] = [
            { $0.identify(externalId: "B") },
            { $0.reset(); self.device.run(); self.device.wait(); $0.identify(externalId: "B") },
        ]
        for (index, change) in changes.enumerated() {
            for restarts in [false, true] {
                device = TestDevice()
                signInA()
                device.wait()
                change(device.core)
                device.run()
                XCTAssertEqual(device.cachedCatalogue, "v-1")
                if restarts {
                    device.launch()
                    device.run()
                }
                device.backend.catalogueName = "2"
                device.wait()
                XCTAssertEqual(device.cachedCatalogue, "v-2", "change \(index), restarts \(restarts)")

                let fetches = device.backend.attempts("/in-app/bundle")
                device.wait()
                device.open()
                XCTAssertEqual(device.backend.attempts("/in-app/bundle"), fetches, "once")
            }
        }
    }

    func testInAppMessagesAreLoadedAgainWhenAnExternalIdFollowsAnEmail() {
        device.launchRegistered()
        device.core.identify(email: "a@example.test")
        device.open()
        device.wait()
        device.backend.catalogueName = "2"
        device.core.identify(externalId: "A")
        device.run()
        device.wait()
        XCTAssertEqual(device.cachedCatalogue, "v-2")
    }

    /// The server took the new installation and its answer was lost, then somebody else signs in.
    func testALostAnswerToANewInstallationIsSettledBeforeTheNextPersonRegisters() {
        for restarts in [false, true] {
            device = TestDevice()
            signInA()
            let ofA = device.core.anonymousId
            let id = device.installationId
            device.secrets.secret = nil
            device.backend.losesInstallationAnswers = true
            device.open()
            device.backend.losesInstallationAnswers = false
            XCTAssertEqual(device.installationId, id)
            let before = device.backend.registrations.count
            if restarts { device.launch() }
            device.core.identify(externalId: "B")
            device.run()

            let after = device.backend.registrations.dropFirst(before)
            XCTAssertEqual(after.map { $0["anonymousId"] as? String }, [ofA, device.core.anonymousId])
            XCTAssertEqual(Set(after.compactMap { $0["installationId"] as? String }), [id])
            assertIdentityFollowsTheRegistration("B")

            // Once.
            device.core.setPushToken("bb", vendor: .apns)
            device.run()
            XCTAssertEqual(device.backend.registrations.count, before + 3)
        }
    }

    func testARejectedSettlingIsNotRepeatedForGood() {
        signInA()
        device.secrets.secret = nil
        device.backend.losesInstallationAnswers = true
        device.open()
        device.backend.losesInstallationAnswers = false
        device.backend.rejectedAnonymousId = device.core.anonymousId
        device.core.identify(externalId: "B")
        device.run()
        assertIdentityFollowsTheRegistration("B")
    }

    func testARejectedSettlingIsRepeatedUntilTheNextRegistrationWentThrough() {
        signInA()
        let ofA = device.core.anonymousId
        device.secrets.secret = nil
        device.backend.losesInstallationAnswers = true
        device.open()
        device.backend.losesInstallationAnswers = false
        device.backend.rejectsRegistration = true
        device.core.reset()
        device.run()
        device.backend.rejectsRegistration = false
        let before = device.backend.registrations.count
        device.nowMs += 60 * 60 * 1000
        device.open()
        XCTAssertEqual(
            device.backend.registrations.dropFirst(before).prefix(2).map { $0["anonymousId"] as? String },
            [ofA, device.core.anonymousId])
    }

    func testAFailedSettlingHoldsTheNextRegistrationBack() {
        signInA()
        device.secrets.secret = nil
        device.backend.losesInstallationAnswers = true
        device.open()
        device.backend.losesInstallationAnswers = false
        device.backend.refusesRegistration = true
        let attempts = device.backend.attempts("/push/subscriptions")
        device.core.identify(externalId: "B")
        device.run()
        XCTAssertEqual(device.backend.attempts("/push/subscriptions"), attempts + 2, "with and without its token")
        device.backend.refusesRegistration = false
        device.nowMs += 5 * 60 * 1000
        device.open()
        assertIdentityFollowsTheRegistration("B")
    }

    func testAnswersToAMessageThatIsStillClosingAreDropped() {
        signInA()
        device.backend.refusesRegistration = true
        device.core.identify(externalId: "B")
        answerAMessage()
        device.backend.refusesRegistration = false
        device.nowMs += 60 * 60 * 1000
        device.open()
        XCTAssertEqual(lastRegisteredId, device.core.anonymousId)
        XCTAssertEqual(device.backend.attempts("/in-app/events"), 0)
    }

    func testAnswersOfTheSamePersonWaitForALostSecret() {
        signInA()
        device.secrets.secret = nil
        answerAMessage()
        XCTAssertEqual(device.backend.sent("/in-app/events").count, 1)
    }

    func testAnOpenMessageIsClosedAndTheNextOneCanShow() {
        for change in [{ $0.reset() }, { $0.identify(externalId: "B") }] as [(ArselCore) -> Void] {
            device = TestDevice()
            signInA()
            var shown = 0, closed = 0
            device.core.setInAppPresenter { _ in shown += 1 }
            device.core.inApp.closeShown = { closed += 1 }
            device.core.track("show")
            device.core.identify(externalId: "A")
            device.run()
            XCTAssertEqual([shown, closed], [1, 0])
            change(device.core)
            device.run()
            device.core.track("show")
            device.run()
            XCTAssertEqual([shown, closed], [2, 2], "closed by the call, and again once it is saved")
        }
    }

    func testAnOptOutWaitsForTheRegistrationHoweverLong() {
        for isRejected in [false, true] {
            device = TestDevice()
            signInA()
            device.backend.refusesRegistration = !isRejected
            device.backend.rejectsRegistration = isRejected
            device.core.reset()
            device.core.optOut()
            device.run()
            device.nowMs += 8 * 24 * 60 * 60 * 1000
            device.open()
            XCTAssertEqual(device.backend.attempts("/unsubscribe"), 0)

            device.backend.refusesRegistration = false
            device.backend.rejectsRegistration = false
            device.nowMs += 60 * 60 * 1000
            device.open()
            XCTAssertEqual(lastRegisteredId, device.core.anonymousId)
            XCTAssertEqual(device.backend.sent("/unsubscribe").count, 1)
        }
    }

    private func answerAMessage() {
        let message = InAppParser.catalogue(from: Data(FakeBackend.catalogue("1").utf8), nowMs: device.nowMs)!.messages[0]
        device.core.recordInAppClick(message, buttonId: "b")
        device.run()
    }

    func testInAppAnswersOfTheLastPersonAreNeverSentForTheNextOne() {
        // "stale": the refusal is found only after the switch. The last one: it was known before.
        for (secret, isKnownRefused) in [("good", false), (nil, false), ("stale", false), ("stale", true)] as [(String?, Bool)] {
            device = TestDevice()
            signInA()
            if secret != "good" { device.secrets.secret = secret }
            if isKnownRefused {
                device.backend.refusesRegistration = true
                device.engage("m1")
                XCTAssertTrue(device.state.secretRefused)
                device.backend.refusesRegistration = false
            }
            device.backend.isDown = true
            answerAMessage()
            device.core.identify(externalId: "B")
            device.run()
            device.backend.isDown = false
            device.nowMs += 60 * 60 * 1000
            device.open()
            device.wait()

            let paths = device.backend.requests.map(\.path)
            let moved = paths.lastIndex { $0.hasSuffix("/push/subscriptions") }!
            let answered = paths.firstIndex { $0.hasSuffix("/in-app/events") }
            XCTAssertEqual(answered != nil, secret == "good")
            XCTAssertLessThan(answered ?? -1, moved)
            assertIdentityFollowsTheRegistration("B")
            XCTAssertEqual(device.core.diagnostics().pendingRequests, 0)

            answerAMessage()
            XCTAssertEqual(device.backend.sent("/in-app/events").count, secret == "good" ? 2 : 1, "the next one's go out")
        }
    }

    func testInAppAnswersAreKeptThroughARepair() throws {
        for secret in [nil, "wrong"] as [String?] {
            try upgrade(Self.signedIn, secret: secret)
            RequestQueue(directory: device.directory, log: quietLog).enqueue(QueuedRequest(
                id: "a", kind: .inAppEvent, body: "{}", dedupeKey: nil, createdAtMs: device.nowMs))
            device.launch()
            device.open()
            XCTAssertEqual(device.backend.sent("/in-app/events").count, 1)
        }
    }

    func testAQueuedRegistrationOfTheLastPersonIsDropped() {
        device.launch()
        device.backend.isDown = true
        device.core.setPushToken("aa", vendor: .apns)
        device.run()
        device.core.optOut()
        device.core.reset()
        device.run()
        device.backend.isDown = false
        device.nowMs += 10 * 60 * 1000
        device.core.track("later")
        device.run()
        XCTAssertEqual(device.backend.events.count, 1)
        XCTAssertEqual(
            Set(device.backend.registrations.compactMap { $0["anonymousId"] as? String }), [device.core.anonymousId])
    }

    /// Every way to a new anonymous ID, with the queue lost and the host passing no token again.
    func testARegistrationWithTheNewIdIsMadeUpForAfterARelaunch() throws {
        for change in [{ $0.reset() }, { $0.identify(externalId: "B") }] as [(ArselCore) -> Void] {
            device = TestDevice()
            signInA()
            device.backend.isDown = true
            change(device.core)
            device.run()
            try FileManager.default.removeItem(at: device.directory.appendingPathComponent("queue.json"))

            device.backend.isDown = false
            device.launch()
            device.open()
            XCTAssertEqual(lastRegisteredId, device.core.anonymousId)
        }
    }

    func testARegistrationWithTheNewIdOutlivesSevenDaysOffline() {
        signInA()
        device.backend.isDown = true
        device.core.reset()
        device.run()
        device.nowMs += 8 * 24 * 60 * 60 * 1000
        device.backend.isDown = false
        device.core.track("back")
        device.run()
        XCTAssertEqual(lastRegisteredId, device.core.anonymousId)
    }

    func testAnOptedOutDeviceMovesAndStaysOptedOut() {
        signInA()
        device.core.optOut()
        device.core.identify(externalId: "B")
        device.run()
        XCTAssertEqual(lastRegisteredId, device.core.anonymousId)
        XCTAssertTrue(device.core.diagnostics().optedOut)

        let count = device.backend.registrations.count
        device.core.setPushToken("bb", vendor: .apns)
        device.run()
        XCTAssertEqual(device.backend.registrations.count, count, "nothing else registers it")
    }

    func testAnOptOutAfterTheSwitchGoesOutBehindTheRegistration() {
        signInA()
        device.backend.isDown = true
        device.core.identify(externalId: "B")
        device.core.optOut()
        device.core.setPushToken("bb", vendor: .apns)
        device.run()
        device.backend.isDown = false
        device.nowMs += 10 * 60 * 1000
        device.open()
        let push = device.backend.requests.map(\.path).filter { $0.contains("/push/") }
        XCTAssertTrue(push.last!.hasSuffix("/unsubscribe"))
        XCTAssertEqual(lastRegisteredId, device.core.anonymousId)
        XCTAssertEqual(device.core.diagnostics().pendingRequests, 0)
    }

    // MARK: State an earlier version left

    private static let signedIn = #"{"schemaVersion":2,"installationId":"i","anonymousId":"old","externalId":"Y","email":"y@example.test","pushToken":"aa","pushVendor":"apns","lastRegisteredFingerprint":"f","installReported":true}"#

    private func upgrade(_ state: String, secret: String? = "good", known: String? = "good") throws {
        device = try TestDevice(state: state, secret: secret)
        device.backend.secrets["i"] = known
    }

    func testASignedInDeviceGetsAFreshAnonymousIdOnce() throws {
        try upgrade(Self.signedIn)
        let inApp = InAppStore(directory: device.directory, log: quietLog)
        inApp.mutate {
            $0.catalogueBody = FakeBackend.catalogue("0")
            $0.states["m"] = InAppMessageState(shown: 2, lastShownAtMs: 1, lastSeenAtMs: 1, expiredReported: false)
        }
        device.backend.isDown = true
        device.launch()
        device.run()
        let fresh = device.core.anonymousId
        XCTAssertNotEqual(fresh, "old")
        XCTAssertFalse(isCatalogueCached)
        XCTAssertEqual(InAppStore(directory: device.directory, log: quietLog).current.states["m"]?.shown, 2)

        // Offline until the next start.
        device.launch()
        device.backend.isDown = false
        device.open()
        XCTAssertEqual(device.core.anonymousId, fresh)
        let identify = device.backend.events.filter { $0["event"] as? String == "arsel.identify" }
        XCTAssertEqual(identify.count, 1)
        XCTAssertEqual(identify.first?["anonymous_id"] as? String, fresh)
        XCTAssertEqual(identify.first?["external_id"] as? String, "Y")
        XCTAssertEqual(identify.first?["email"] as? String, "y@example.test")
        XCTAssertEqual(device.backend.registrations.map { $0["anonymousId"] as? String }, [fresh])
        XCTAssertEqual(device.backend.registrations.first?["installationId"] as? String, "i")
    }

    /// The app ended after the new ID was saved and before anything was queued.
    func testTheIdentityIsStillSentAfterACrash() throws {
        try upgrade(Self.signedIn)
        let store = StateStore(directory: device.directory, log: quietLog)
        store.mutate { $0.upgrade(hasSecret: true) }
        device.launch()
        device.run()
        XCTAssertEqual(device.core.anonymousId, store.current.anonymousId)
        XCTAssertEqual(device.backend.events.map { $0["event"] as? String }, ["arsel.identify"])
        XCTAssertEqual(lastRegisteredId, store.current.anonymousId)
    }

    func testARepairWithALostSecretRegistersTheOldInstallationFirst() throws {
        for (secret, known) in [("good", "good"), (nil, "good"), ("wrong", "good"), (nil, nil)] as [(String?, String?)] {
            try upgrade(Self.signedIn, secret: secret, known: known)
            device.launch()
            device.engage("m1")
            device.open()
            let backend = device.backend
            XCTAssertEqual(backend.registrations.first?["installationId"] as? String, "i")
            XCTAssertEqual(Set(backend.registrations.compactMap { $0["anonymousId"] as? String }), [device.core.anonymousId])
            assertIdentityFollowsTheRegistration("Y")
            XCTAssertTrue(backend.accepts(device))
            // A refused secret is only found out after the first registration.
            XCTAssertEqual(identifies.count, secret == "wrong" ? 2 : 1)
            XCTAssertEqual(device.core.diagnostics().pendingRequests, 0)
        }
    }

    /// The organization refuses registrations and still answers a device it knows.
    func testARepairThatCannotRegisterKeepsInAppMessagesAndDeviceRequests() throws {
        for isRejected in [false, true] {
            try upgrade(Self.signedIn)
            device.backend.refusesRegistration = !isRejected
            device.backend.rejectsRegistration = isRejected
            device.launch()
            device.run()
            XCTAssertNotNil(device.cachedCatalogue)
            device.engage("m1")
            device.open()
            XCTAssertEqual(device.backend.sent("/push/engagements").count, 1)
            XCTAssertEqual(identifies.count, 1)
            device.core.optOut()
            device.run()
            XCTAssertEqual(device.backend.attempts("/unsubscribe"), 0)

            device.launch()
            XCTAssertNotNil(device.cachedCatalogue, "still there on the next start")

            device.backend.refusesRegistration = false
            device.backend.rejectsRegistration = false
            device.backend.catalogueName = "2"
            device.nowMs += 60 * 1000
            device.open()
            XCTAssertEqual(device.cachedCatalogue, "v-2")
            XCTAssertFalse(device.state.repairing)
            XCTAssertEqual(device.backend.sent("/unsubscribe").count, 1)
        }
    }

    func testAChangeOfPersonDuringARefusedRepairWaits() throws {
        try upgrade(Self.signedIn)
        device.backend.refusesRegistration = true
        device.launch()
        device.open()
        device.core.identify(externalId: "Z")
        device.engage("m2")
        device.open()
        XCTAssertNil(device.cachedCatalogue)
        XCTAssertEqual(device.backend.sent("/push/engagements").count, 0)
    }

    /// 1.4.1 recorded an opt-out right after a logout and never sent it.
    func testAnOptOutThatWasNeverSentGoesOutAfterTheUpdate() throws {
        let optedOut = Self.signedIn.replacingOccurrences(of: #""installReported""#, with: #""optedOut":true,"installReported""#)
        let loggedOut = optedOut.replacingOccurrences(of: #""externalId":"Y","email":"y@example.test","#, with: "")
        for (state, registers) in [
            (optedOut, 1), (loggedOut, 1),
            (loggedOut.replacingOccurrences(of: #""lastRegisteredFingerprint":"f","#, with: ""), 1),
        ] {
            try upgrade(state)
            device.launch()
            device.run()
            let push = device.backend.requests.map(\.path).filter { $0.contains("/push/") }
            XCTAssertEqual(push.count, registers + 1)
            XCTAssertTrue(push.last?.hasSuffix("/unsubscribe") ?? false)
            device.launch()
            device.open()
            XCTAssertEqual(device.backend.sent("/unsubscribe").count, 1, "once")
        }
        try upgrade(Self.signedIn)
        device.launch()
        device.open()
        XCTAssertEqual(device.backend.sent("/unsubscribe").count, 0)
    }

    /// The secret in the Keychain is from an app that was deleted.
    func testAnOptOutFromBeforeTheFirstRegistrationIsSentWithIt() throws {
        try upgrade(#"{"schemaVersion":2,"installationId":"i","anonymousId":"a","optedOut":true,"installReported":true}"#,
                    secret: "deleted", known: nil)
        device.launchRegistered()
        XCTAssertEqual(device.backend.registrations.count, device.backend.sent("/unsubscribe").count)
        XCTAssertEqual(device.backend.sent("/unsubscribe").last?["installationId"] as? String, "i")
    }

    func testAnOptedOutDeviceIsRepairedAndStaysOptedOut() throws {
        // Without the fingerprint: what a logout after an opt-out left.
        for state in [Self.signedIn, Self.signedIn.replacingOccurrences(of: #""lastRegisteredFingerprint":"f","#, with: "")] {
            try upgrade(state.replacingOccurrences(of: #""installReported""#, with: #""optedOut":true,"installReported""#))
            device.launch()
            device.open()
            XCTAssertEqual(lastRegisteredId, device.core.anonymousId)
            XCTAssertTrue(device.core.diagnostics().optedOut)
        }
    }

    func testNobodySignedInAndAFreshInstallAreOnlyMarked() throws {
        for blank in ["", #""externalId":" ","#] {
            try upgrade(Self.signedIn.replacingOccurrences(of: #""externalId":"Y","#, with: blank))
            device.launch()
            device.core.identify(externalId: "Z")
            device.run()
            XCTAssertEqual(device.core.anonymousId, "old")
            device.launch()
            XCTAssertEqual(device.core.anonymousId, "old", "marked: the login after it is not repaired")
        }
        device = TestDevice()
        device.launch()
        let id = device.core.anonymousId
        device.core.identify(externalId: "Z")
        device.run()
        device.launch()
        XCTAssertEqual(device.core.anonymousId, id)
    }
}
