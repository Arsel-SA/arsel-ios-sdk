import XCTest
@testable import Arsel

/// Calls that name the person count when they return, also while a request waits for its answer.
final class LogoutTests: XCTestCase {
    private var device: TestDevice!

    override func setUp() {
        super.setUp()
        startOver()
    }

    private func startOver() {
        device = TestDevice()
        device.launchRegistered()
    }

    private func signInA() {
        device.core.identify(externalId: "A", email: "a@example.test")
        device.open()
    }

    private func lastEvent(_ name: String) -> [String: Any]? {
        device.backend.events.last { $0["event"] as? String == name }
    }

    private var isChangeNoted: Bool {
        FileManager.default.fileExists(atPath: device.directory.appendingPathComponent("next-person.json").path)
    }

    func testALogoutOutlivesAKill() throws {
        signInA()
        XCTAssertNotNil(device.cachedCatalogue)
        var loggedOutId: String?
        try device.launchAfterAKill {
            $0.reset()
            loggedOutId = $0.anonymousId
        }
        XCTAssertEqual(device.core.anonymousId, loggedOutId)
        XCTAssertFalse(device.core.diagnostics().hasAssertedIdentity)
        XCTAssertNil(device.cachedCatalogue)
        XCTAssertFalse(isChangeNoted, "the state has it now")

        device.core.track("later")
        device.open()
        XCTAssertNotNil(lastEvent("later"))
        XCTAssertNil(lastEvent("later")?["external_id"])
        XCTAssertEqual(lastEvent("later")?["anonymous_id"] as? String, loggedOutId)
        XCTAssertEqual(device.backend.registrations.last?["anonymousId"] as? String, loggedOutId)
        // It is not applied again.
        device.core.identify(externalId: "C")
        device.run()
        device.launch()
        XCTAssertTrue(device.core.diagnostics().hasAssertedIdentity)
    }

    func testALoginOutlivesAKill() throws {
        let changes: [(ArselCore) -> Void] = [
            { $0.identify(externalId: "B") },
            { $0.reset(); $0.identify(externalId: "B") },
        ]
        for change in changes {
            startOver()
            signInA()
            var id: String?
            try device.launchAfterAKill { change($0); id = $0.anonymousId }
            XCTAssertEqual(device.core.anonymousId, id)
            device.open()
            // Sent without another call from the app, behind the registration.
            let paths = device.backend.requests.map(\.path)
            let registered = paths.lastIndex { $0.hasSuffix("/push/subscriptions") } ?? .max
            XCTAssertLessThan(registered, paths.lastIndex { $0.hasSuffix("/events/send") } ?? 0)
            let identify = lastEvent("arsel.identify")
            XCTAssertEqual(identify?["external_id"] as? String, "B")
            XCTAssertEqual(identify?["anonymous_id"] as? String, id)
            XCTAssertNil(identify?["email"], "that was the last person's")
        }
    }

    /// The state has the logout already, or there was none: the login is the only thing left to lose.
    func testAFirstLoginOutlivesAKillAndKeepsTheAnonymousId() throws {
        for isAfterLogout in [true, false] {
            startOver()
            let firstId = device.core.anonymousId
            var id: String?
            try device.launchAfterAKill(
                whileWaitingFor: isAfterLogout ? "/push/subscriptions" : "/events/send",
                sentBy: { if isAfterLogout { $0.reset() } else { $0.track("slow") } },
                {
                    id = $0.anonymousId
                    $0.identify(externalId: "B")
                })
            XCTAssertEqual(id == firstId, !isAfterLogout)
            XCTAssertEqual(device.core.anonymousId, id)
            device.open()
            XCTAssertEqual(lastEvent("arsel.identify")?["external_id"] as? String, "B")
            XCTAssertEqual(lastEvent("arsel.identify")?["anonymous_id"] as? String, id)
            XCTAssertFalse(isChangeNoted)
        }
    }

    /// What the last person left in the queue is handled as after a logout that was saved.
    func testALogoutThatOutlivedAKillLeavesNoRegistrationAndKeepsTheOptOut() throws {
        let firstId = device.core.anonymousId
        device.backend.isDown = true
        device.core.optOut()
        device.run()
        device.nowMs += 10 * 60 * 1000
        try device.launchAfterAKill(whileWaitingFor: "/unsubscribe") { $0.reset() }
        device.core.optOut()
        device.run()
        device.backend.isDown = false
        device.nowMs += 10 * 60 * 1000
        device.open()
        XCTAssertEqual(pushCalls, ["unsubscribe", "subscriptions", "unsubscribe"])
        XCTAssertNotEqual(device.backend.registrations.last?["anonymousId"] as? String, firstId)
    }

    func testARegistrationOfTheLastPersonIsNotSentAfterAKill() throws {
        let firstId = device.core.anonymousId
        device.backend.isDown = true
        device.core.setPushToken("bb", vendor: .apns)
        device.run()
        device.nowMs += 10 * 60 * 1000
        try device.launchAfterAKill(whileWaitingFor: "/push/subscriptions") { $0.reset() }
        device.backend.isDown = false
        device.nowMs += 10 * 60 * 1000
        device.core.track("early")
        device.run()
        XCTAssertNotNil(lastEvent("early"))
        device.open()
        XCTAssertFalse(device.backend.registrations.contains { $0["anonymousId"] as? String == firstId })
        XCTAssertEqual(device.backend.registrations.last?["anonymousId"] as? String, device.core.anonymousId)
    }

    func testAnOptOutBehindAnUnsentRegistrationStaysTheLastPersonsAfterAKill() throws {
        device.backend.isDown = true
        device.core.setPushToken("bb", vendor: .apns)
        device.core.optOut()
        device.run()
        device.nowMs += 10 * 60 * 1000
        try device.launchAfterAKill(whileWaitingFor: "/push/subscriptions") { $0.reset() }
        device.backend.isDown = false
        device.nowMs += 10 * 60 * 1000
        device.open()
        XCTAssertEqual(pushCalls, ["unsubscribe", "subscriptions"])
        XCTAssertEqual(device.backend.registrations.last?["anonymousId"] as? String, device.core.anonymousId)
    }

    func testAMessageForTheLastPersonIsClosedAtOnceAndNoneFollows() {
        for change in [{ $0.reset() }, { $0.identify(externalId: "B") }] as [(ArselCore) -> Void] {
            startOver()
            signInA()
            var shown = 0, closed = 0
            device.core.setInAppPresenter { _ in shown += 1 }
            device.core.inApp.closeShown = { closed += 1 }
            device.whileWaiting(for: "/events/send", sentBy: { $0.track("slow") }) {
                device.core.track("show") // before the change, and not looked at yet
                change(device.core)
                XCTAssertEqual(closed, 1, "at once")
            }
            XCTAssertEqual(shown, 0)
            device.core.track("show")
            device.run()
            XCTAssertEqual(shown, 1)
        }
    }

    func testReadingTheAnonymousIdDoesNotWaitForAnAnswer() {
        device.whileWaiting(for: "/events/send", sentBy: { $0.track("slow") }) {
            let started = Date()
            _ = device.core.anonymousId
            XCTAssertLessThan(Date().timeIntervalSince(started), 15)
        }
    }

    // MARK: Opt-outs

    private var pushCalls: [String] {
        device.backend.requests.map(\.path).filter { $0.contains("/push/") }.map { String($0.split(separator: "/").last!) }
    }

    func testTheOptOutsOfTwoPeopleEachGoOutInTheirPlace() {
        device.backend.isDown = true
        device.core.optOut()
        device.core.reset()
        device.core.optOut()
        device.core.optOut()
        device.run()
        device.backend.isDown = false
        device.nowMs += 10 * 60 * 1000
        device.open()
        XCTAssertEqual(pushCalls, ["subscriptions", "unsubscribe", "subscriptions", "unsubscribe"])
        XCTAssertEqual(device.core.diagnostics().pendingRequests, 0)
    }

    func testAnOptOutOutlivesAKillAndStaysWithWhoMadeIt() throws {
        let cases: [(change: (ArselCore) -> Void, calls: [String])] = [
            ({ $0.optOut() }, ["unsubscribe"]),
            ({ $0.optOut(); $0.reset() }, ["unsubscribe", "subscriptions"]),
            ({ $0.reset(); $0.optOut() }, ["subscriptions", "unsubscribe"]),
            ({ $0.optOut(); $0.identify(externalId: "B") }, ["unsubscribe", "subscriptions"]),
            ({ $0.optOut(); $0.reset(); $0.optOut() }, ["unsubscribe", "subscriptions", "unsubscribe"]),
        ]
        for (index, (change, calls)) in cases.enumerated() {
            startOver()
            signInA()
            try device.launchAfterAKill(change)
            XCTAssertTrue(device.core.diagnostics().optedOut, "case \(index)")
            device.open()
            XCTAssertEqual(pushCalls, calls, "case \(index)")
            // It is not made again.
            device.launch()
            device.open()
            XCTAssertEqual(pushCalls, calls, "case \(index)")
            XCTAssertEqual(device.core.diagnostics().pendingRequests, 0)
        }
    }

    /// The app ended after the logout was saved and before the registration for it was queued.
    func testAnOptOutStaysWithWhoMadeItWhenOnlyTheLogoutWasSaved() {
        for isByNextPerson in [false, true] {
            for hasOldRegistration in [false, true] {
                startOver()
                signInA()
                let ofA = device.core.anonymousId
                if hasOldRegistration {
                    device.backend.isDown = true
                    device.core.setPushToken("bb", vendor: .apns)
                    device.run()
                    device.backend.isDown = false
                }
                StateStore(directory: device.directory, log: quietLog).mutate {
                    $0.forgetPerson(newAnonymousId: "next")
                    $0.optOutsBy = [isByNextPerson ? "next" : ofA]
                }
                device.backend.forgetRequests()
                device.nowMs += 10 * 60 * 1000
                device.launch()
                device.open()
                let label = "next: \(isByNextPerson), old registration: \(hasOldRegistration)"
                XCTAssertEqual(
                    pushCalls, isByNextPerson ? ["subscriptions", "unsubscribe"] : ["unsubscribe", "subscriptions"], label)
                XCTAssertEqual(device.backend.registrations.map { $0["anonymousId"] as? String }, ["next"], label)
                XCTAssertTrue(device.core.diagnostics().optedOut)
                XCTAssertEqual(device.core.diagnostics().pendingRequests, 0)
            }
        }
    }

    /// The app ended between the answer to the first registration and the note of it.
    func testAnOptOutAfterAKillAtTheFirstAnswerReachesTheServer() throws {
        device = TestDevice()
        device.launch()
        let left = tempDirectory().appendingPathComponent("left")
        device.secrets.onWrite = { [device] in try? FileManager.default.copyItem(at: device!.directory, to: left) }
        device.core.setPushToken("aa", vendor: .apns)
        device.run()
        device.secrets.onWrite = nil
        let id = device.installationId

        device.launch(from: left)
        device.core.optOut()
        device.open()
        XCTAssertEqual(pushCalls, ["subscriptions", "unsubscribe"], "registered twice, which changes nothing")
        XCTAssertEqual(device.installationId, id)
        XCTAssertEqual(device.core.diagnostics().pendingRequests, 0)
    }

    func testAnOptOutIsNotedOnlyOnceItsRequestIsSaved() {
        var early = 0
        device.onClock = { [device] in
            let queue = try? String(contentsOf: device!.directory.appendingPathComponent("queue.json"), encoding: .utf8)
            if device!.state.optedOut, queue?.contains("\"unsubscribe\"") != true { early += 1 }
        }
        device.backend.isDown = true
        device.core.optOut()
        device.run()
        device.onClock = nil
        XCTAssertTrue(device.state.optedOut)
        XCTAssertEqual(early, 0)
    }

    func testAnOptOutBeforeTheFirstAnswerOutlivesALogoutAndAKill() throws {
        device = TestDevice()
        device.launch()
        device.backend.losesInstallationAnswers = true
        device.core.setPushToken("aa", vendor: .apns)
        device.run()
        device.backend.losesInstallationAnswers = false
        device.nowMs += 10 * 60 * 1000
        try device.launchAfterAKill(whileWaitingFor: "/push/subscriptions") {
            $0.optOut()
            $0.reset()
        }
        device.nowMs += 10 * 60 * 1000
        device.open()
        XCTAssertTrue(device.core.diagnostics().optedOut)
        XCTAssertEqual(device.backend.sent("/unsubscribe").count, 1)
    }

    /// Without a secret the first one cannot go in time.
    func testAnOptOutThatIsTooLateIsDroppedForTheNextPersonsOwn() {
        device.secrets.secret = nil
        device.backend.isDown = true
        device.core.optOut()
        device.core.reset()
        device.core.optOut()
        device.run()
        device.backend.isDown = false
        device.nowMs += 10 * 60 * 1000
        device.open()
        XCTAssertEqual(pushCalls.filter { $0 == "unsubscribe" }.count, 1)
        XCTAssertEqual(pushCalls.last, "unsubscribe")
        XCTAssertEqual(device.core.diagnostics().pendingRequests, 0)
    }

    /// The app may end at any moment while the opt-out moves behind the registration.
    func testAnOptOutThatIsMadeAgainNeverLeavesTheDisk() throws {
        device.secrets.secret = nil
        device.backend.isDown = true
        device.core.optOut()
        device.core.reset()
        device.run()
        device.backend.isDown = false
        device.nowMs += 10 * 60 * 1000
        let queue = device.directory.appendingPathComponent("queue.json")
        var isSent = false, missing = 0
        device.backend.onRequest = { if $0.hasSuffix("/unsubscribe") { isSent = true } }
        device.onClock = {
            let saved = (try? String(contentsOf: queue, encoding: .utf8)) ?? ""
            if !isSent, !saved.contains("\"unsubscribe\"") { missing += 1 }
        }
        device.open()
        device.onClock = nil
        XCTAssertTrue(isSent)
        XCTAssertEqual(missing, 0)
    }

    /// The answer to the registration was lost.
    func testAnOptOutBeforeTheFirstAnswerSurvivesALogout() {
        device = TestDevice()
        device.launch()
        device.backend.losesInstallationAnswers = true
        device.core.setPushToken("aa", vendor: .apns)
        device.run()
        device.backend.losesInstallationAnswers = false
        device.core.optOut()
        device.core.reset()
        device.run()
        device.nowMs += 10 * 60 * 1000
        device.open()
        XCTAssertEqual(pushCalls.last, "unsubscribe")
        XCTAssertEqual(device.backend.registrations.last?["anonymousId"] as? String, device.core.anonymousId)
        XCTAssertEqual(device.backend.registrations.last?["deviceToken"] as? String, "aa", "the server has it already")
        XCTAssertEqual(device.core.diagnostics().pendingRequests, 0)
        XCTAssertTrue(device.core.diagnostics().optedOut)
    }
}
