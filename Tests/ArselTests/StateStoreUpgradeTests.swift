import XCTest

@testable import Arsel

/// An SDK that cannot read the previous release's state file mints a new installation and identity
/// for every upgrading device. 1.2.0 shipped that against 1.1.0 files.
final class StateStoreUpgradeTests: XCTestCase {
    /// Each released SDK's own `PersistedState`, populated and encoded by that release's struct
    /// (`git show <tag>:Sources/Arsel/Core/StateStore.swift`). A release that changes the struct
    /// adds its file here.
    private static let releasedFiles: [(version: String, json: String, hasInstallReported: Bool)] = [
        ("1.0.0", #"{"pushToken":"a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90","installationId":"5d2c8a7e-91b4-4c3f-8e6a-2f0d1b7c4a93","backgroundedAtMs":1796000300000,"lastResponseCode":202,"email":"user@example.com","phoneNumber":"+966500000000","externalId":"customer-42","lastRegisteredFingerprint":"apns|token|anon|production|AUTHORIZED|4.0.9|26.5.2|Asia\/Riyadh|ar-SA","enablementStatus":"AUTHORIZED","optedOut":true,"lastResponsePath":"\/v1\/events\/send","pushVendor":"apns","anonymousId":"0b6f3f1e-3c1a-4f6e-9d42-7a1c5e2b9f01","lastResponseAtMs":1796000300500,"sessionStartedAtMs":1796000000000}"#, false),
        ("1.1.0", #"{"sessionStartedAtMs":1796000000000,"lastRegisteredFingerprint":"apns|token|anon|production|AUTHORIZED|4.0.9|26.5.2|Asia\/Riyadh|ar-SA","externalId":"customer-42","installationId":"5d2c8a7e-91b4-4c3f-8e6a-2f0d1b7c4a93","backgroundedAtMs":1796000300000,"lastResponsePath":"\/v1\/events\/send","lastResponseCode":202,"enablementStatus":"AUTHORIZED","phoneNumber":"+966500000000","anonymousId":"0b6f3f1e-3c1a-4f6e-9d42-7a1c5e2b9f01","email":"user@example.com","pushToken":"a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90","pushVendor":"apns","lastResponseAtMs":1796000300500,"optedOut":true}"#, false),
        ("1.2.0", #"{"anonymousId":"0b6f3f1e-3c1a-4f6e-9d42-7a1c5e2b9f01","lastRegisteredFingerprint":"apns|token|anon|production|AUTHORIZED|4.0.9|26.5.2|Asia\/Riyadh|ar-SA","lastResponseCode":202,"installReported":true,"optedOut":true,"backgroundedAtMs":1796000300000,"email":"user@example.com","sessionStartedAtMs":1796000000000,"externalId":"customer-42","phoneNumber":"+966500000000","pushToken":"a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90","pushVendor":"apns","lastResponsePath":"\/v1\/events\/send","installationId":"5d2c8a7e-91b4-4c3f-8e6a-2f0d1b7c4a93","enablementStatus":"AUTHORIZED","lastResponseAtMs":1796000300500}"#, true),
        ("1.3.0", #"{"externalId":"customer-42","backgroundedAtMs":1796000300000,"enablementStatus":"AUTHORIZED","optedOut":true,"lastResponsePath":"\/v1\/events\/send","pushToken":"a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90","email":"user@example.com","phoneNumber":"+966500000000","anonymousId":"0b6f3f1e-3c1a-4f6e-9d42-7a1c5e2b9f01","lastResponseAtMs":1796000300500,"pushVendor":"apns","lastResponseCode":202,"installReported":true,"installationId":"5d2c8a7e-91b4-4c3f-8e6a-2f0d1b7c4a93","lastRegisteredFingerprint":"apns|token|anon|production|AUTHORIZED|4.0.9|26.5.2|Asia\/Riyadh|ar-SA","sessionStartedAtMs":1796000000000}"#, true),
        ("1.4.0", #"{"email":"user@example.com","backgroundedAtMs":1796000300000,"enablementStatus":"AUTHORIZED","lastResponseCode":202,"anonymousId":"0b6f3f1e-3c1a-4f6e-9d42-7a1c5e2b9f01","installationId":"5d2c8a7e-91b4-4c3f-8e6a-2f0d1b7c4a93","lastResponseAtMs":1796000300500,"optedOut":true,"pushToken":"a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90","lastResponsePath":"\/v1\/events\/send","pushVendor":"apns","phoneNumber":"+966500000000","lastRegisteredFingerprint":"apns|token|anon|production|AUTHORIZED|4.0.9|26.5.2|Asia\/Riyadh|ar-SA","sessionStartedAtMs":1796000000000,"installReported":true,"externalId":"customer-42"}"#, true),
    ]

    private func storeReading(_ json: String) throws -> (store: StateStore, file: URL) {
        let file = tempDirectory().appendingPathComponent("state.json")
        try Data(json.utf8).write(to: file)
        return (StateStore(directory: file.deletingLastPathComponent(), log: quietLog), file)
    }

    func testEveryReleasedStateFileKeepsItsIdentity() throws {
        for file in Self.releasedFiles {
            let (store, onDisk) = try storeReading(file.json)
            let state = store.current
            XCTAssertEqual(state.installationId, "5d2c8a7e-91b4-4c3f-8e6a-2f0d1b7c4a93", file.version)
            XCTAssertEqual(state.anonymousId, "0b6f3f1e-3c1a-4f6e-9d42-7a1c5e2b9f01", file.version)
            XCTAssertEqual(state.externalId, "customer-42", file.version)
            XCTAssertEqual(state.email, "user@example.com", file.version)
            XCTAssertEqual(state.phoneNumber, "+966500000000", file.version)
            XCTAssertEqual(state.pushToken?.prefix(8), "a1b2c3d4", file.version)
            XCTAssertTrue(state.optedOut, file.version)
            XCTAssertNotNil(state.lastRegisteredFingerprint, file.version)
            XCTAssertEqual(state.sessionStartedAtMs, 1_796_000_000_000, file.version)
            XCTAssertEqual(state.installReported, file.hasInstallReported, file.version)

            store.mutate { $0.lastResponseCode = 200 }
            let rewritten = try JSONSerialization.jsonObject(with: Data(contentsOf: onDisk)) as? [String: Any]
            XCTAssertEqual(
                rewritten?["schemaVersion"] as? Int, PersistedState.currentSchemaVersion, file.version)
        }
    }

    /// The symptom 1.2.0–1.4.0 shipped: the first launch after the upgrade announced a new install
    /// and registered a new installation.
    func testUpgradingFrom110IsNotANewInstall() async throws {
        let directory = tempDirectory()
        let v110 = Self.releasedFiles.first { $0.version == "1.1.0" }!.json
        try Data(v110.utf8).write(to: directory.appendingPathComponent("state.json"))
        let transport = MockTransport()
        let core = ArselCore(
            config: ArselConfig(clientKey: "pub_test", baseUrl: "https://api.example.test"),
            directory: directory,
            transport: transport,
            secrets: InMemorySecretStore())

        core.reportInstall()
        core.track("app.opened")
        await core.flushNow()

        let events = transport.requests
            .filter { $0.url.path == "/v1/events/send" }
            .flatMap { ($0.body["events"] as? [[String: Any]]) ?? [$0.body] }
        XCTAssertEqual(events.compactMap { $0["event"] as? String }, ["app.opened"])
        XCTAssertEqual(
            events.first?["anonymous_id"] as? String, "0b6f3f1e-3c1a-4f6e-9d42-7a1c5e2b9f01")
    }

    /// 1.4.1 and earlier stored a blank `externalId`.
    func testTheFirstLoginAfterAStoredBlankIdKeepsTheAnonymousHistory() async throws {
        for blank in ["", "  "] {
            let directory = tempDirectory()
            try Data(#"{"installationId":"i","anonymousId":"before","externalId":"\#(blank)","installReported":true}"#.utf8)
                .write(to: directory.appendingPathComponent("state.json"))
            let transport = MockTransport()
            let core = ArselCore(
                config: ArselConfig(clientKey: "pub_test", baseUrl: "https://api.example.test"),
                directory: directory, transport: transport, secrets: InMemorySecretStore())
            core.track("browsed")
            await core.flushNow()
            func lastEvent() -> [String: Any]? {
                transport.requests.last { $0.url.path == "/v1/events/send" }?.body
            }
            XCTAssertNil(lastEvent()?["external_id"])
            core.identify(externalId: "u-1")
            await core.flushNow()

            XCTAssertEqual(core.anonymousId, "before")
            XCTAssertEqual(lastEvent()?["external_id"] as? String, "u-1")
            XCTAssertEqual(lastEvent()?["anonymous_id"] as? String, "before")
        }
    }

    func testAMissingOrMistypedFieldCostsOnlyThatField() throws {
        let state = try storeReading(
            #"{"installationId":"keep-me","optedOut":"yes","sessionStartedAtMs":"soon","addedInAFutureRelease":1}"#
        ).store.current

        XCTAssertEqual(state.installationId, "keep-me")
        XCTAssertFalse(state.optedOut)
        XCTAssertEqual(state.sessionStartedAtMs, 0)
    }

    /// Fails when a field is added to `PersistedState` but not to its `init(from:)`: it would be
    /// written on every save and silently dropped on every load.
    func testEveryFieldSurvivesASaveAndReload() throws {
        let directory = tempDirectory()
        let store = StateStore(directory: directory, log: quietLog)
        store.mutate {
            $0.anonymousId = "a"
            $0.externalId = "e"
            $0.email = "m@example.com"
            $0.phoneNumber = "+1"
            $0.installationId = "i"
            $0.pushToken = "t"
            $0.pushVendor = "apns"
            $0.optedOut = true
            $0.lastRegisteredFingerprint = "f"
            $0.registeredOnce = true
            $0.rebindPending = true
            $0.registeredAnonymousId = "a"
            $0.tokenWithheld = true
            $0.secretRefused = true
            $0.renewedAtMs = 4
            $0.enablementStatus = "AUTHORIZED"
            $0.installReported = true
            $0.sessionStartedAtMs = 1
            $0.backgroundedAtMs = 2
            $0.lastResponseCode = 202
            $0.lastResponsePath = "/p"
            $0.lastResponseAtMs = 3
        }
        let defaults = Dictionary(
            uniqueKeysWithValues: Mirror(reflecting: PersistedState()).children.map {
                ($0.label!, String(describing: $0.value))
            })
        for child in Mirror(reflecting: store.current).children where child.label != "schemaVersion" {
            XCTAssertNotEqual(
                String(describing: child.value), defaults[child.label!],
                "set \(child.label!) above, or this test cannot see it dropped on load")
        }
        let written = try JSONEncoder().encode(store.current)

        let reloaded = try JSONEncoder().encode(StateStore(directory: directory, log: quietLog).current)

        let before = try JSONSerialization.jsonObject(with: written) as! NSDictionary
        let after = try JSONSerialization.jsonObject(with: reloaded) as! NSDictionary
        XCTAssertEqual(after, before)
        XCTAssertEqual(after["schemaVersion"] as? Int, PersistedState.currentSchemaVersion)
    }
}
