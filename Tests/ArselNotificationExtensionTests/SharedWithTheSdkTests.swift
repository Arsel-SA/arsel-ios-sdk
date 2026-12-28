import Foundation
import XCTest
@testable import Arsel
@testable import ArselNotificationExtension

/// The extension carries its own copy of what it shares with the SDK. These hold the copies together.
final class SharedWithTheSdkTests: XCTestCase {
    func testBothReportTheSameVersion() {
        XCTAssertEqual(ExtensionWire.sdkVersion, Wire.sdkVersion)
        XCTAssertEqual(ExtensionWire.sdkHeaderValue, Wire.sdkHeaderValue)
    }

    func testBothUseTheSameRouteHeadersAndPushKeys() {
        XCTAssertEqual(ExtensionWire.engagementsPath(clientKey: "pub_a"), Wire.engagementsPath(clientKey: "pub_a"))
        XCTAssertEqual(ExtensionWire.sdkHeader, Wire.sdkHeader)
        XCTAssertEqual(ExtensionWire.deviceAuthHeader, Wire.deviceAuthHeader)
        XCTAssertEqual(ExtensionWire.messageIdKey, Wire.DataKey.messageId)
        XCTAssertEqual(ExtensionWire.versionKey, Wire.DataKey.version)
        XCTAssertEqual(ExtensionWire.signatureKey, Wire.DataKey.signature)
        XCTAssertEqual(ExtensionWire.signatureKeyIdKey, Wire.DataKey.signatureKeyId)
        XCTAssertEqual(ExtensionWire.imageKey, Wire.DataKey.image)
    }

    /// Reports of a delivered push name the installation the server knows, also when the device registered
    /// before it had a push token.
    func testTheExtensionReadsTheInstallationTheSdkRegistered() async throws {
        let transport = RegistersEverything()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("arsel-tests-\(UUID().uuidString)")
        let core = ArselCore(
            config: ArselConfig(
                clientKey: "pub_a", baseUrl: "https://api.example.test", logLevel: .none,
                keychainAccessGroup: "TEAM.group"),
            directory: directory, transport: transport, secrets: FileSecretStore(directory: directory))
        core.onForeground()
        await core.flushNow()
        core.setPushToken("aa", vendor: .apns)
        await core.flushNow()

        let context = try XCTUnwrap(core.extensionContext().flatMap(ExtensionContext.decode))
        XCTAssertEqual(context.clientKey, "pub_a")
        XCTAssertEqual(context.baseUrl, "https://api.example.test")
        XCTAssertEqual(context.keychainAccessGroup, "TEAM.group")
        XCTAssertEqual(transport.registered, [context.installationId, context.installationId])
    }

    private final class RegistersEverything: Transport {
        var registered: [String] = []

        func post(url: URL, body: Data, headers: [String: String], authenticated: Bool) -> TransportResponse {
            if url.path.hasSuffix("/push/subscriptions"),
               let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let id = json["installationId"] as? String { registered.append(id) }
            return TransportResponse(
                result: .success, code: 200, body: Data(#"{"deviceSecret":"s"}"#.utf8), retryAfterMs: nil)
        }

        func get(url: URL, headers: [String: String], authenticated: Bool) -> TransportResponse {
            TransportResponse(result: .retryable, code: CODE_NO_RESPONSE, body: nil, retryAfterMs: nil)
        }
    }
}
