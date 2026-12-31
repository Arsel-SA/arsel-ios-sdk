import XCTest
@testable import Arsel

/// A device whose secret is gone or refused has to come back by itself.
final class DeviceRecoveryTests: XCTestCase {
    private var device: TestDevice!
    private static let hourMs: Int64 = 60 * 60 * 1000

    override func setUp() {
        super.setUp()
        device = TestDevice()
        device.launchRegistered()
    }

    private var eventNames: [String] { device.backend.events.compactMap { $0["event"] as? String } }

    func testALostOrRefusedSecretBringsANewInstallation() {
        for held in [nil, "stale"] as [String?] {
            setUp()
            let old = device.installationId
            device.secrets.secret = held
            device.engage("m1")

            XCTAssertNotEqual(device.installationId, old)
            XCTAssertEqual(device.secrets.secret, "secret-of-\(device.installationId)")
            XCTAssertEqual(device.backend.sent("/push/engagements").last?["installationId"] as? String, device.installationId)
            XCTAssertEqual(device.core.diagnostics().pendingRequests, 0)
            XCTAssertEqual(device.backend.registrations.suffix(2).first?["installationId"] as? String, old)
        }
    }

    func testAMissingSecretIsReplacedOnForeground() {
        device.secrets.secret = nil
        device.open()
        XCTAssertEqual(device.secrets.secret, "secret-of-\(device.installationId)")
        XCTAssertNotNil(device.cachedCatalogue, "loaded right after")
    }

    func testAnOptOutIsRepeatedForANewInstallation() {
        device.core.optOut()
        device.run()
        let old = device.installationId
        device.secrets.secret = nil
        device.open()
        XCTAssertNotEqual(device.installationId, old)
        XCTAssertEqual(
            device.backend.sent("/unsubscribe").compactMap { $0["installationId"] as? String },
            [old, device.installationId])
    }

    func testDiagnosticsShowNoSecretWhileItIsRefused() {
        XCTAssertTrue(device.core.diagnostics().hasDeviceSecret)
        device.backend.refusesEverything = true
        device.engage("m1")
        XCTAssertFalse(device.core.diagnostics().hasDeviceSecret)
    }

    func testASecondSecretCountsAsARecovery() {
        let id = device.installationId
        device.backend.secrets[id] = nil
        device.engage("m1")
        XCTAssertEqual(device.installationId, id)
        XCTAssertEqual(device.core.diagnostics().pendingRequests, 0)

        device.secrets.secret = nil
        device.engage("m2")
        XCTAssertEqual(device.installationId, id)
        device.nowMs += Self.hourMs
        device.engage("m3")
        XCTAssertNotEqual(device.installationId, id)
    }

    func testARejectedRegistrationIsNotRepeatedAtOnce() {
        device.backend.rejectsRegistration = true
        let before = device.backend.attempts("/push/subscriptions")
        for _ in 0..<5 {
            device.core.setPushToken("bb", vendor: .apns)
            device.run()
        }
        XCTAssertEqual(device.backend.attempts("/push/subscriptions"), before + 1)
        device.nowMs += Self.hourMs
        device.open()
        XCTAssertEqual(device.backend.attempts("/push/subscriptions"), before + 2)
    }

    func testARefusedInAppFetchStartsTheRecovery() {
        let old = device.installationId
        device.secrets.secret = "stale"
        device.nowMs += Self.hourMs
        device.open()
        XCTAssertNotEqual(device.installationId, old)
        XCTAssertEqual(device.secrets.secret, "secret-of-\(device.installationId)")
    }

    func testRepeatedRefusedFetchesAskOnceAnHourAndDelayNoEvent() {
        let id = device.installationId
        let secret = device.secrets.secret
        device.backend.refusesEverything = true
        let before = device.backend.attempts("/push/subscriptions")
        for minute in 0..<180 {
            device.nowMs += 60 * 1000
            device.core.setPushToken("aa", vendor: .apns)
            device.core.onInAppSyncRequested()
            device.engage("m\(minute)")
            device.core.track("minute.\(minute)")
            device.open()
            XCTAssertEqual(eventNames.last { $0.hasPrefix("minute.") }, "minute.\(minute)")
        }
        XCTAssertLessThanOrEqual(device.backend.attempts("/push/subscriptions") - before, 4, "one without the token")
        XCTAssertEqual(device.secrets.secret, secret)

        // The held secret works again: no new installation.
        device.backend.refusesEverything = false
        device.nowMs += Self.hourMs
        device.open()
        XCTAssertEqual(device.installationId, id)
        XCTAssertEqual(device.core.diagnostics().pendingRequests, 0)
    }

    func testARecoveryThatWasRefusedStartsAgainOnForeground() {
        device.secrets.secret = "stale"
        device.backend.refusesEverything = true
        device.open()
        device.backend.refusesEverything = false
        device.nowMs += Self.hourMs
        device.open()
        XCTAssertEqual(device.secrets.secret, "secret-of-\(device.installationId)")
    }

    func testOneNewInstallationAnHourAtMost() {
        device.secrets.secret = nil
        device.engage("m1")
        let id = device.installationId
        device.secrets.secret = nil
        for n in 2..<10 { device.engage("m\(n)") }
        device.open()
        XCTAssertEqual(device.installationId, id)

        device.nowMs += Self.hourMs
        device.open()
        XCTAssertNotEqual(device.installationId, id)
        XCTAssertEqual(device.core.diagnostics().pendingRequests, 0)
    }

    func testAServerThatGivesNoSecretIsNotAskedOverAndOver() {
        device.backend.givesSecrets = false
        device.secrets.secret = nil
        let before = device.backend.registrations.count
        for n in 0..<20 { device.engage("m\(n)"); device.open() }
        XCTAssertEqual(device.backend.registrations.count - before, 2)
    }

    func testStorageThatKeepsNoSecretCostsNoInstallation() {
        let id = device.installationId
        device.secrets.losesWrites = true
        device.secrets.secret = nil
        for _ in 0..<3 {
            device.nowMs += 2 * Self.hourMs
            device.open()
        }
        XCTAssertEqual(Set(device.backend.registrations.compactMap { $0["installationId"] as? String }), [id])
    }

    func testAMissingRouteCostsNeitherTheSecretNorTheInstallation() {
        let id = device.installationId
        device.backend.missingRoute = "/push/engagements"
        for n in 0..<5 { device.engage("m\(n)") }
        XCTAssertEqual(device.secrets.secret, "secret-of-\(id)")
        XCTAssertEqual(device.installationId, id)
        XCTAssertEqual(device.backend.registrations.count, 1)
        XCTAssertEqual(device.backend.attempts("/push/engagements"), 1)
    }

    func testARefusedRegistrationHoldsBackOnlyWhatIsBehindIt() {
        device.backend.refusesRegistration = true
        device.core.reset()
        device.engage("m1")
        device.core.track("after")
        device.run()
        XCTAssertEqual(eventNames.last, "after")
        XCTAssertEqual(device.backend.sent("/push/engagements").count, 0)

        device.backend.refusesRegistration = false
        device.nowMs += Self.hourMs
        device.core.track("later")
        device.run()
        XCTAssertEqual(device.backend.registrations.last?["anonymousId"] as? String, device.core.anonymousId)
        XCTAssertEqual(device.core.diagnostics().pendingRequests, 0)
    }

    func testAnOptOutReachesTheServerAfterALostSecret() {
        device.secrets.secret = nil
        device.core.optOut()
        device.run()
        XCTAssertEqual(
            device.backend.sent("/unsubscribe").last?["installationId"] as? String, device.installationId)
    }
}
