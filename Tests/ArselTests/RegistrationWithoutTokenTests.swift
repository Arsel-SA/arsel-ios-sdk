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

    /// Takes the server down for the registration with this number, and for nothing else.
    private func loseRegistration(_ number: Int) {
        attempts = 0
        backend.onRequest = { [backend] path in
            backend.isDown = false
            guard path.hasSuffix("/push/subscriptions") else { return }
            self.attempts += 1
            backend.isDown = self.attempts == number
        }
    }

    func testWithPushOffARegistrationWithoutAnAnswerIsRepeatedSoon() {
        backend.hasPushOff = true
        // The one without the token.
        loseRegistration(2)
        let core = makeCore()
        core.setPushToken("aa", vendor: .apns)
        run(core)
        XCTAssertNil(secrets.secret)
        nowMs += 60_000
        core.onForeground()
        run(core)
        XCTAssertEqual(tokens, [nil])
        XCTAssertNotNil(secrets.secret)
    }

    func testANewInstallationWithoutAnAnswerIsSettledWithPushOff() {
        let core = makeCore()
        core.setPushToken("aa", vendor: .apns)
        run(core)
        secrets.secret = nil
        nowMs += 400_000
        loseRegistration(2)
        core.onForeground()
        run(core)
        XCTAssertNil(secrets.secret)

        backend.hasPushOff = true
        backend.onRequest = nil
        backend.isDown = false
        nowMs += 2 * 3_600_000
        core.onForeground()
        run(core)
        XCTAssertNotNil(secrets.secret)
        XCTAssertNil(tokens.last ?? "none")

        // The token goes to its person first, also after a logout.
        let ofA = core.anonymousId
        core.reset()
        run(core)
        backend.hasPushOff = false
        backend.forgetRequests()
        nowMs += 2 * 3_600_000
        core.onForeground()
        run(core)
        XCTAssertEqual(tokens, ["aa", "aa"])
        XCTAssertEqual(backend.registrations.map { $0["anonymousId"] as? String }, [ofA, core.anonymousId])
        XCTAssertNil(StateStore(directory: directory, log: quietLog).current.unconfirmedRenewal)
    }

    /// The first registration with the token is for whoever used the phone when it became a new installation.
    func testALogoutWhilePushIsOffLeavesTheTokenWithItsPersonFirst() {
        for (losesTwice, restarts) in [(false, false), (true, false), (false, true)] {
            directory = tempDirectory()
            secrets.secret = nil
            backend.hasPushOff = false
            var core = makeCore()
            core.setPushToken("aa", vendor: .apns)
            core.identify(externalId: "A")
            run(core)
            let ofA = core.anonymousId, first = core.diagnostics().installationId

            backend.hasPushOff = true
            secrets.secret = nil
            nowMs += 2 * 3_600_000
            core.onForeground()
            run(core)
            XCTAssertNotNil(secrets.secret)
            core.reset()
            run(core)
            XCTAssertEqual(backend.registrations.last?["anonymousId"] as? String, core.anonymousId, "with push off too")
            if losesTwice {
                secrets.secret = nil
                nowMs += 2 * 3_600_000
                core.onForeground()
                run(core)
                XCTAssertNotNil(secrets.secret)
            }
            if restarts { core = makeCore() }

            backend.hasPushOff = false
            backend.forgetRequests()
            nowMs += 2 * 3_600_000
            for _ in 0..<2 {
                core.onForeground()
                run(core)
            }
            let current = core.diagnostics().installationId
            XCTAssertNotEqual(current, first)
            XCTAssertEqual(tokens, ["aa", "aa"])
            XCTAssertEqual(backend.registrations.map { $0["installationId"] as? String }, [current, current])
            XCTAssertEqual(backend.registrations.map { $0["anonymousId"] as? String }, [ofA, core.anonymousId])
            XCTAssertEqual(core.diagnostics().pendingRequests, 0)
        }
    }

    // MARK: The token goes to its person first

    /// Logged out since the phone had to register without its token, and push is on again.
    private func logoutWithPushOff() -> (device: TestDevice, ofA: String) {
        let device = TestDevice()
        device.launchRegistered()
        device.core.identify(externalId: "A")
        device.open()
        let ofA = device.core.anonymousId
        device.backend.hasPushOff = true
        device.secrets.secret = nil
        device.nowMs += 2 * 3_600_000
        device.open()
        device.core.reset()
        device.open()
        XCTAssertNotNil(device.secrets.secret)
        device.backend.hasPushOff = false
        device.backend.forgetRequests()
        device.nowMs += 2 * 3_600_000
        return (device, ofA)
    }

    private func owner(_ device: TestDevice) -> String? {
        device.backend.registrations.last?["anonymousId"] as? String
    }

    private func fetches(_ device: TestDevice) -> Int {
        device.backend.inbox.lists.count + device.backend.attempts("/in-app/bundle")
    }

    /// Changes the backend right before its answer to the registration with this number.
    private func beforeRegistration(_ number: Int, _ device: TestDevice, _ change: @escaping (FakeBackend) -> Void) {
        var count = 0
        device.backend.onRequest = { [backend = device.backend] path in
            guard path.hasSuffix("/push/subscriptions") else { return }
            count += 1
            if count == number { change(backend) }
        }
    }

    private func recover(_ device: TestDevice) {
        device.backend.onRequest = nil
        (device.backend.isDown, device.backend.rejectsRegistration, device.backend.refusesRegistration) = (false, false, false)
        device.nowMs += 2 * 3_600_000
        device.open()
    }

    func testNothingIsLoadedUntilTheCurrentPersonHasThePhoneAgain() {
        let failures: [(FakeBackend) -> Void] = [
            { $0.isDown = true }, { $0.rejectsRegistration = true }, { $0.refusesRegistration = true },
        ]
        for (index, failure) in failures.enumerated() {
            for restarts in [false, true] {
                let (device, ofA) = logoutWithPushOff()
                var before = 0
                beforeRegistration(2, device) {
                    before = self.fetches(device)
                    failure($0)
                }
                device.open()
                XCTAssertEqual(owner(device), ofA)
                device.backend.isDown = false
                if restarts { device.launch() }
                device.core.track("between")
                device.core.optOut()
                device.core.onForeground()
                device.core.refreshInbox { _ in }
                device.run()
                if owner(device) == ofA { XCTAssertEqual(fetches(device), before, "failure \(index)") }

                recover(device)
                XCTAssertEqual(owner(device), device.core.anonymousId)
                XCTAssertGreaterThan(device.backend.inbox.lists.count, 0)
                XCTAssertEqual(device.backend.inbox.lists.last?.headers["X-Arsel-Anonymous-ID"], device.core.anonymousId)
                XCTAssertGreaterThan(fetches(device), before, "loaded again")
                XCTAssertEqual(device.backend.events.filter { $0["event"] as? String == "between" }.count, 1)
                XCTAssertEqual(device.backend.sent("/unsubscribe").count, 1, "failure \(index)")
                XCTAssertEqual(device.core.diagnostics().pendingRequests, 0)
                XCTAssertFalse(device.state.isBetweenPeople)
            }
        }
    }

    func testPushOffAgainBetweenTheTwoMovesThePhoneWithoutItsToken() {
        let (device, _) = logoutWithPushOff()
        beforeRegistration(2, device) { $0.hasPushOff = true }
        device.open()
        XCTAssertEqual(owner(device), device.core.anonymousId)
        XCTAssertNil(device.backend.registrations.last?["deviceToken"])
        XCTAssertFalse(device.state.isBetweenPeople)
    }

    func testAnAppKilledDuringTheFirstOfTheTwoEndsOnTheCurrentPerson() throws {
        for isPushOff in [false, true] {
            let (device, _) = logoutWithPushOff()
            try device.launchAfterAKill(whileWaitingFor: "/push/subscriptions", sentBy: { $0.onForeground() }) { _ in }
            XCTAssertTrue(device.state.isBetweenPeople)
            device.backend.hasPushOff = isPushOff
            device.open()
            XCTAssertEqual(owner(device), device.core.anonymousId)
            XCTAssertEqual(device.backend.registrations.last?["deviceToken"] as? String, isPushOff ? nil : "aa")
            XCTAssertFalse(device.state.isBetweenPeople)
            XCTAssertEqual(device.core.diagnostics().pendingRequests, isPushOff ? 1 : 0)
        }
    }

    /// The server still has the phone with the current person.
    func testARefusalOfTheFirstOfTheTwoClosesNothing() {
        for isRejected in [false, true] {
            let (device, ofA) = logoutWithPushOff()
            if isRejected {
                device.backend.rejectedAnonymousId = ofA
                beforeRegistration(2, device) { $0.isDown = true }
            } else {
                device.backend.hasPushOff = true
            }
            device.open()
            XCTAssertFalse(device.state.isBetweenPeople, "rejected: \(isRejected)")
            XCTAssertEqual(device.backend.registrations.count, 0, "it is registered already")
        }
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

    /// A registration without a token is rejected.
    func testAServerThatNeedsATokenIsAskedAtTheDevicesOwnPaceAndGetsTheTokenAtOnce() {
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

    /// The token stays on the phone, and the opt-out goes out once.
    func testAnOptOutBeforeTheFirstRegistrationWithholdsTheToken() {
        let core = makeCore()
        core.optOut()
        core.setPushToken("aa", vendor: .apns)
        core.reset()
        core.onForeground()
        run(core)
        XCTAssertEqual(backend.registrations.last?["anonymousId"] as? String, core.anonymousId)
        XCTAssertEqual(backend.sent("/push/subscriptions/unsubscribe").count, 1)
        XCTAssertTrue(core.diagnostics().optedOut)
        let count = backend.registrations.count

        core.setPushToken("bb", vendor: .apns)
        core.setEnablementStatus(.authorized)
        core.onForeground()
        run(core)
        XCTAssertEqual(backend.registrations.count, count, "a token changes nothing after an opt-out")

        // Not even as a new installation.
        secrets.secret = nil
        core.onForeground()
        run(core)
        XCTAssertNotNil(secrets.secret)
        XCTAssertTrue(tokens.allSatisfy { $0 == nil })
        XCTAssertEqual(backend.sent("/push/subscriptions/unsubscribe").count, 2, "once for each installation")
    }

    func testTheIdentityFollowsARegistrationWithoutAToken() {
        for hasToken in [false, true] {
            directory = tempDirectory()
            secrets.secret = nil
            backend.hasPushOff = true
            backend.forgetRequests()
            let core = makeCore()
            if hasToken { core.setPushToken("aa", vendor: .apns) }
            core.onForeground()
            core.identify(externalId: "A")
            core.identify(externalId: "B")
            run(core)
            let paths = backend.requests.map(\.path)
            XCTAssertLessThan(
                paths.lastIndex { $0.hasSuffix("/push/subscriptions") }!, paths.lastIndex { $0.hasSuffix("/events/send") }!)
            XCTAssertEqual(backend.registrations.last?["anonymousId"] as? String, core.anonymousId)
            XCTAssertEqual(backend.events.last?["external_id"] as? String, "B")
            XCTAssertEqual(backend.events.last?["anonymous_id"] as? String, core.anonymousId)
        }
    }

    func testAnUnchangedPhoneRegistersOnceMoreForTheInbox() throws {
        let core = makeCore()
        core.setPushToken("aa", vendor: .apns)
        run(core)
        let state = directory.appendingPathComponent("state.json")
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as! [String: Any]
        XCTAssertNotNil(json.removeValue(forKey: "registeredAnonymousId"))
        try JSONSerialization.data(withJSONObject: json).write(to: state)
        let next = makeCore()
        for _ in 0..<3 {
            next.onForeground()
            run(next)
        }
        XCTAssertEqual(tokens, ["aa", "aa"])
    }

    func testANewTokenThatIsRefusedHoldsNothingBack() {
        let core = makeCore()
        core.setPushToken("aa", vendor: .apns)
        run(core)
        backend.hasPushOff = true
        backend.isDown = true
        core.setPushToken("bb", vendor: .apns)
        core.engagement(EngagementRecord(messageId: "m1", eventType: .opened, timestampMs: nowMs))
        run(core)
        backend.isDown = false
        nowMs += 10 * 60 * 1000
        core.track("wake")
        run(core)
        XCTAssertEqual(tokens, ["aa"], "it is registered already, so not again without one")
        XCTAssertEqual(backend.sent("/push/engagements").count, 1)
        let sent = backend.requests.map(\.path)
        XCTAssertLessThan(
            sent.firstIndex { $0.hasSuffix("/push/engagements") }!, sent.lastIndex { $0.hasSuffix("/events/send") }!)
    }

    /// The inbox needs a registration that a version without it did not note.
    func testAPhoneRegisteredByAVersionWithoutTheInboxRegistersOnceMore() throws {
        for (version, optedOut) in [(2, false), (2, true), (3, false), (3, true)] {
            directory = tempDirectory()
            try Data(#"{"schemaVersion":\#(version),"installationId":"i","anonymousId":"a","pushToken":"aa","pushVendor":"apns","optedOut":\#(optedOut),"installReported":true,"registeredOnce":true,"lastRegisteredFingerprint":"old"}"#.utf8)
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
