import Foundation

/// Everything the SDK persists apart from the request queue and the device secret.
/// One JSON file, rewritten atomically on every mutation — small, and the write
/// pattern that survives a process kill mid-write.
///
/// Every SDK version must read the files every earlier one wrote: a new field gets a default in
/// `init(from:)`, and a release that changes this struct adds its file to `StateStoreUpgradeTests`.
struct PersistedState: Codable {
    /// Files from 1.0.0–1.4.0 have no version and read as 1. 1.4.1 wrote 2.
    static let currentSchemaVersion = 3

    var schemaVersion: Int = PersistedState.currentSchemaVersion
    var anonymousId: String?
    var externalId: String?
    var email: String?
    var phoneNumber: String?
    var installationId: String?
    /// The push token the host last passed in, persisted so a relaunch can
    /// re-register without waiting for the host to hand it over again.
    var pushToken: String?
    var pushVendor: String?
    var optedOut: Bool = false
    /// Fingerprint of the last registration a drain confirmed, so an unchanged
    /// device is never re-reported.
    var lastRegisteredFingerprint: String?
    /// The server has confirmed a registration, whatever happened to the fingerprint since.
    var registeredOnce: Bool = false
    /// True from logout until the server confirms this device moved to the new anonymous contact.
    var rebindPending: Bool = false
    /// The anonymous ID of the last registration the server confirmed. The inbox belongs to the device
    /// and this ID, so nothing asks for it until the two agree. Nil in files of 1.4.1 and older.
    var registeredAnonymousId: String?
    /// The user opted out before the server knew this device: it registers without its push token.
    var tokenWithheld: Bool = false
    /// The server refused the secret we hold. The secret stays until a new one is in hand: it is
    /// never given twice.
    var secretRefused: Bool = false
    /// When the device last came back as a new installation, so a server that refuses everything
    /// cannot cause installations without end.
    var renewedAtMs: Int64 = 0
    var enablementStatus: String?
    var installReported: Bool = false
    var sessionStartedAtMs: Int64 = 0
    var backgroundedAtMs: Int64 = 0
    // Diagnostics only; nothing branches on these.
    var lastResponseCode: Int?
    var lastResponsePath: String?
    var lastResponseAtMs: Int64?
}

extension PersistedState {
    var isKnownToServer: Bool { registeredOnce || lastRegisteredFingerprint != nil }

    /// Everything about the person who used this device so far.
    mutating func forgetPerson(newAnonymousId: String) {
        externalId = nil
        email = nil
        phoneNumber = nil
        sessionStartedAtMs = 0
        backgroundedAtMs = 0
        anonymousId = newAnonymousId
        // The registration carried the old anonymousId; invalidate so the
        // next one re-sends the new binding.
        registeredOnce = isKnownToServer
        lastRegisteredFingerprint = nil
        rebindPending = true
    }

    /// The server has this device as the person who uses it now.
    var isRegisteredAsCurrentPerson: Bool {
        !rebindPending && anonymousId != nil && registeredAnonymousId == anonymousId
    }

    /// Field by field, so a missing key or a wrong type costs that field its default rather than
    /// the whole file. The synthesized decoder ignores property defaults and throws `keyNotFound`:
    /// 1.2.0–1.4.0 read a 1.1.0 file that way, failed, and minted a new installation and identity
    /// for every upgrading device.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys) -> T? {
            (try? container.decodeIfPresent(T.self, forKey: key)) ?? nil
        }
        self.init()
        schemaVersion = read(.schemaVersion) ?? 1
        anonymousId = read(.anonymousId)
        // 1.4.1 and earlier could store a blank one, and the first real login would then look like a
        // change of person.
        externalId = read(.externalId).flatMap { (id: String) in
            id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : id
        }
        email = read(.email)
        phoneNumber = read(.phoneNumber)
        installationId = read(.installationId)
        pushToken = read(.pushToken)
        pushVendor = read(.pushVendor)
        optedOut = read(.optedOut) ?? false
        lastRegisteredFingerprint = read(.lastRegisteredFingerprint)
        registeredOnce = read(.registeredOnce) ?? false
        rebindPending = read(.rebindPending) ?? false
        registeredAnonymousId = read(.registeredAnonymousId)
        tokenWithheld = read(.tokenWithheld) ?? false
        secretRefused = read(.secretRefused) ?? false
        renewedAtMs = read(.renewedAtMs) ?? 0
        enablementStatus = read(.enablementStatus)
        installReported = read(.installReported) ?? false
        sessionStartedAtMs = read(.sessionStartedAtMs) ?? 0
        backgroundedAtMs = read(.backgroundedAtMs) ?? 0
        lastResponseCode = read(.lastResponseCode)
        lastResponsePath = read(.lastResponsePath)
        lastResponseAtMs = read(.lastResponseAtMs)
    }
}

/// Who uses the device after a logout or a login, noted by that call itself. The state waits for the
/// serial queue, where a request can hold it up for seconds, and the app may be gone by then.
struct NextPerson: Codable, Equatable {
    var anonymousId: String
    var externalId: String?
}

final class StateStore {
    private let fileURL: URL
    private let nextPersonURL: URL
    private var nextPerson: NextPerson?
    private var state: PersistedState
    private let log: ArselLog
    /// The version of the file this launch found. Nil without one, as on a fresh install.
    let loadedSchemaVersion: Int?
    /// Lets `anonymousId` be read without queueing behind a request on the core's serial queue.
    private let lock = NSRecursiveLock()

    init(directory: URL, log: ArselLog) {
        self.fileURL = directory.appendingPathComponent("state.json")
        self.nextPersonURL = directory.appendingPathComponent("next-person.json")
        self.log = log
        if let data = try? Data(contentsOf: fileURL),
           var decoded = try? JSONDecoder().decode(PersistedState.self, from: data) {
            // A migration keyed on the file's version belongs here, before the stamp: the next
            // save writes the current format.
            self.loadedSchemaVersion = decoded.schemaVersion
            decoded.schemaVersion = PersistedState.currentSchemaVersion
            self.state = decoded
        } else {
            self.loadedSchemaVersion = nil
            self.state = PersistedState()
        }
        // The app ended before the last change of person reached the state.
        if let data = try? Data(contentsOf: nextPersonURL),
           let next = try? JSONDecoder().decode(NextPerson.self, from: data) {
            nextPerson = next
            mutate {
                if $0.anonymousId != next.anonymousId { $0.forgetPerson(newAnonymousId: next.anonymousId) }
                $0.externalId = next.externalId
            }
        }
    }

    /// Any thread. On disk when it returns; the running SDK goes on with the state until that is changed too.
    func note(_ next: NextPerson) {
        lock.lock()
        defer { lock.unlock() }
        nextPerson = next
        do {
            try JSONEncoder().encode(next).write(to: nextPersonURL, options: .atomic)
        } catch {
            log.e("could not persist the change of person: \(error)")
        }
    }

    /// Somebody logs in and keeps the anonymous ID: the one of a change that still waits to reach the state, or
    /// the current one.
    func noteLogin(_ externalId: String) {
        lock.lock()
        defer { lock.unlock() }
        guard nextPerson != nil || state.externalId != externalId else { return }
        note(NextPerson(anonymousId: nextPerson?.anonymousId ?? anonymousIdOrCreate(), externalId: externalId))
    }

    var current: PersistedState {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    func mutate(_ change: (inout PersistedState) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        change(&state)
        persist()
    }

    func anonymousIdOrCreate() -> String {
        lock.lock()
        defer { lock.unlock() }
        if let existing = state.anonymousId { return existing }
        let minted = UUID().uuidString.lowercased()
        mutate { $0.anonymousId = minted }
        return minted
    }

    func installationIdOrCreate() -> String {
        lock.lock()
        defer { lock.unlock() }
        if let existing = state.installationId { return existing }
        let minted = UUID().uuidString.lowercased()
        mutate { $0.installationId = minted }
        return minted
    }

    private func persist() {
        do {
            let data = try JSONEncoder().encode(state)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            log.e("could not persist SDK state: \(error)")
            return
        }
        if let next = nextPerson, next.anonymousId == state.anonymousId, next.externalId == state.externalId {
            nextPerson = nil
            try? FileManager.default.removeItem(at: nextPersonURL)
        }
    }
}

/// Where the device secret lives. A protocol so the Linux tests (no Security
/// framework) and the Keychain-backed production store share the call sites.
protocol SecretStore {
    func read() -> String?
    func write(_ secret: String)
    func removeSecret()
    /// Whether a write would last, found out without touching the secret.
    func canStore() -> Bool
}

#if canImport(Security)
import Security

/// Keychain, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`: readable by a
/// background drain after reboot-then-unlock, never migrated to a new device —
/// the backend binds the secret to this installation.
final class KeychainSecretStore: SecretStore {
    private let service = "sa.arsel.push"
    private let accessGroup: String?

    /// - Parameter accessGroup: a shared keychain access group so a Notification
    ///   Service Extension can read the secret for `delivered` engagements. Both
    ///   targets must carry the matching entitlement.
    init(accessGroup: String?) {
        self.accessGroup = accessGroup
    }

    private func baseQuery(account: String = "deviceSecret") -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    func read() -> String? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func write(_ secret: String) {
        removeSecret()
        var query = baseQuery()
        query[kSecValueData as String] = Data(secret.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(query as CFDictionary, nil)
    }

    func removeSecret() {
        SecItemDelete(baseQuery() as CFDictionary)
    }

    func canStore() -> Bool {
        let probe = baseQuery(account: "probe")
        SecItemDelete(probe as CFDictionary)
        var query = probe
        query[kSecValueData as String] = Data("probe".utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let stored = SecItemAdd(query as CFDictionary, nil) == errSecSuccess
        SecItemDelete(probe as CFDictionary)
        return stored
    }
}
#endif

/// File-backed fallback for platforms without the Security framework (the Linux
/// test toolchain). Never the store on iOS.
final class FileSecretStore: SecretStore {
    private let fileURL: URL

    init(directory: URL) {
        self.fileURL = directory.appendingPathComponent("secret")
    }

    func read() -> String? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func write(_ secret: String) {
        try? Data(secret.utf8).write(to: fileURL, options: .atomic)
    }

    func removeSecret() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    func canStore() -> Bool {
        FileManager.default.isWritableFile(atPath: fileURL.deletingLastPathComponent().path)
    }
}
