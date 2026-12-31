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
    /// True from a new anonymous ID until the server confirms a registration with it.
    var rebindPending: Bool = false
    /// The anonymous ID of the last confirmed registration. Nil in files of versions without the inbox,
    /// which needs one more.
    var registeredAnonymousId: String?
    /// The user opted out before the first registration: it goes without the push token.
    var tokenWithheld: Bool = false
    /// The stored identity has to be sent again with the new anonymous ID.
    var identifyPending: Bool = false
    /// An earlier version may not have sent the opt-out.
    var optOutPending: Bool = false
    /// The anonymous IDs of those who called `optOut()`, until each opt-out is in the queue.
    var optOutsBy: [String] = []
    /// The new anonymous ID is for the same person: until it is confirmed, the registration from
    /// before the update still serves.
    var repairing: Bool = false
    /// When to load the in-app messages again. 0: not at all. -1: once the identity is accepted.
    var inAppRefetchAtMs: Int64 = 0
    /// The server refused the secret we hold. It stays until a new one is in hand: it is never
    /// given twice.
    var secretRefused: Bool = false
    /// When the device last tried to come back as a new installation.
    var renewedAtMs: Int64 = 0
    /// The registration to repeat before the next one with a push token. Set while the answer to a new
    /// installation is outstanding, and after one that had to go without the token.
    var unconfirmedRenewal: String?
    /// ID of the last event in the batch being sent, so a retry sends the same batch.
    var eventBatchEnd: String?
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

    /// From a logout or a change of person until the server has confirmed it.
    var isBetweenPeople: Bool { rebindPending && !repairing }

    /// The last confirmed registration is for whoever uses the device now.
    var isRegisteredAsCurrentPerson: Bool {
        !rebindPending && anonymousId != nil && registeredAnonymousId == anonymousId
    }

    var hasIdentity: Bool { externalId != nil || email != nil || phoneNumber != nil }

    mutating func rotateAnonymousId(to id: String = UUID().uuidString.lowercased()) {
        anonymousId = id
        // The registration carried the old anonymousId; invalidate so the
        // next one re-sends the new binding.
        registeredOnce = isKnownToServer
        lastRegisteredFingerprint = nil
        rebindPending = true
    }

    /// Everything about the person who used this device so far.
    mutating func forgetPerson(newAnonymousId: String) {
        externalId = nil
        email = nil
        phoneNumber = nil
        sessionStartedAtMs = 0
        backgroundedAtMs = 0
        repairing = false
        inAppRefetchAtMs = 0
        rotateAnonymousId(to: newAnonymousId)
    }

    mutating func logIn(_ externalId: String?) {
        if !hasIdentity || externalId != nil && externalId != self.externalId { inAppRefetchAtMs = -1 }
        self.externalId = externalId ?? self.externalId
    }

    /// Once, on state an earlier version wrote.
    mutating func upgrade(hasSecret: Bool) {
        optOutPending = optedOut
        // Earlier versions forgot the registration on a logout. A secret proves there was one.
        if installationId != nil, hasSecret { registeredOnce = true }
        if externalId != nil {
            rotateAnonymousId()
            identifyPending = true
            repairing = true
        } else if optedOut, registeredOnce, lastRegisteredFingerprint == nil {
            // A logout after an opt-out was never sent.
            rebindPending = true
        }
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
        // Earlier versions could store a blank one.
        externalId = read(.externalId).flatMap { (id: String) in id.nonBlank }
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
        identifyPending = read(.identifyPending) ?? false
        optOutPending = read(.optOutPending) ?? false
        optOutsBy = read(.optOutsBy) ?? []
        repairing = read(.repairing) ?? false
        inAppRefetchAtMs = read(.inAppRefetchAtMs) ?? 0
        secretRefused = read(.secretRefused) ?? false
        renewedAtMs = read(.renewedAtMs) ?? 0
        unconfirmedRenewal = read(.unconfirmedRenewal)
        eventBatchEnd = read(.eventBatchEnd)
        enablementStatus = read(.enablementStatus)
        installReported = read(.installReported) ?? false
        sessionStartedAtMs = read(.sessionStartedAtMs) ?? 0
        backgroundedAtMs = read(.backgroundedAtMs) ?? 0
        lastResponseCode = read(.lastResponseCode)
        lastResponsePath = read(.lastResponsePath)
        lastResponseAtMs = read(.lastResponseAtMs)
    }
}

extension String {
    var nonBlank: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}

/// Who uses the device after a logout or a login, saved by that call itself. The state waits for the
/// serial queue, where a request can take seconds, and the app may end before that.
struct NextPerson: Codable {
    var anonymousId: String
    var externalId: String?
}

final class StateStore {
    private let fileURL: URL
    private let nextPersonURL: URL
    private var nextPerson: NextPerson?
    private let lock = NSRecursiveLock()
    private var state: PersistedState
    private let log: ArselLog
    /// The version of the file this launch found. Nil without one, as on a fresh install.
    let loadedSchemaVersion: Int?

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
    }

    /// Finishes a logout or login the app did not live to save. True for another person.
    func resumeChange() -> Bool {
        guard let data = try? Data(contentsOf: nextPersonURL),
              let next = try? JSONDecoder().decode(NextPerson.self, from: data) else { return false }
        nextPerson = next
        let isOther = state.anonymousId != next.anonymousId
        mutate {
            if isOther { $0.forgetPerson(newAnonymousId: next.anonymousId) }
            guard $0.externalId != next.externalId else { return }
            $0.logIn(next.externalId)
            $0.identifyPending = true
        }
        return isOther
    }

    /// Any thread. On disk when it returns; the state follows on the serial queue. Nil is a logout.
    ///
    /// - Returns: the new anonymous ID when this is another person.
    func name(_ externalId: String?) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let named = nextPerson ?? NextPerson(anonymousId: anonymousIdOrCreate(), externalId: state.externalId)
        if externalId != nil, externalId == named.externalId { return nil }
        let isOther = externalId == nil || named.externalId != nil
        let next = NextPerson(
            anonymousId: isOther ? UUID().uuidString.lowercased() : named.anonymousId, externalId: externalId)
        nextPerson = next
        do {
            try JSONEncoder().encode(next).write(to: nextPersonURL, options: .atomic)
        } catch {
            log.e("could not persist the change of person: \(error)")
        }
        return isOther ? next.anonymousId : nil
    }

    /// Any thread. As the last call left it.
    var namedAnonymousId: String {
        lock.lock()
        defer { lock.unlock() }
        return nextPerson?.anonymousId ?? anonymousIdOrCreate()
    }

    /// Another person was named and the state does not have them yet.
    var isChangingPerson: Bool {
        lock.lock()
        defer { lock.unlock() }
        return nextPerson.map { $0.anonymousId != state.anonymousId } ?? false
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
        SecItemDelete(baseQuery() as CFDictionary)
        var query = baseQuery()
        query[kSecValueData as String] = Data(secret.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(query as CFDictionary, nil)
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

    func canStore() -> Bool {
        FileManager.default.isWritableFile(atPath: fileURL.deletingLastPathComponent().path)
    }
}
