import Foundation
import Security

/// Optional on-device storage for the **current** `PersonalAIRecoveryKey`, so
/// that after the user has set one up, future backups can be re-wrapped for it
/// without re-prompting. The *authoritative* copy is the one the user exported
/// (`recoveryCode` / recovery file) — this is a convenience cache, and losing
/// it (new device, wipe) is expected: that is exactly when the user supplies
/// the exported code.
///
/// Mirrors `SymmetricKeyStore`'s shape and protection class, in its **own**
/// Keychain service so it never collides with the device encryption key or the
/// auth token.
///
/// **Not wired into `PersonalAIContainer.live`.** It is the model seam the
/// recovery UX (a later workstream) will use.
protocol RecoveryKeyStore: Sendable {
    /// The stored recovery key, or `nil` if the user has not set one up on
    /// this device.
    func current() throws -> PersonalAIRecoveryKey?
    /// Store (or replace) the recovery key for this device.
    func store(_ key: PersonalAIRecoveryKey) throws
    /// Forget the device copy (the user's exported code still works).
    func clear() throws
}

/// Keychain-backed. `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` — never
/// synced to iCloud Keychain (that would be a deliberate, separately-reviewed
/// change), never leaves the device.
struct KeychainRecoveryKeyStore: RecoveryKeyStore {
    private let service: String
    private let account: String

    init(service: String = "com.evenai.personalai.recovery-key", account: String = "primary") {
        self.service = service
        self.account = account
    }

    func current() throws -> PersonalAIRecoveryKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { return nil }
            return try PersonalAIRecoveryKey(serialized: data)
        case errSecItemNotFound:
            return nil
        default:
            throw SymmetricKeyStoreError.keychainFailure(status)
        }
    }

    func store(_ key: PersonalAIRecoveryKey) throws {
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: key.serialized(),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemDelete(attributes as CFDictionary)
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw SymmetricKeyStoreError.keychainFailure(status) }
    }

    func clear() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SymmetricKeyStoreError.keychainFailure(status)
        }
    }
}

/// In-memory store for tests and previews.
final class InMemoryRecoveryKeyStore: RecoveryKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: PersonalAIRecoveryKey?

    init(_ key: PersonalAIRecoveryKey? = nil) { self.key = key }

    func current() throws -> PersonalAIRecoveryKey? { lock.withLock { key } }
    func store(_ key: PersonalAIRecoveryKey) throws { lock.withLock { self.key = key } }
    func clear() throws { lock.withLock { key = nil } }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock(); defer { unlock() }
        return body()
    }
}

/// **R2 Durability V1 — the recovery-key lifecycle owner.**
///
/// Generates the device's Personal AI recovery key, caches it in the Keychain
/// (`RecoveryKeyStore`) as a *convenience* so day-to-day backups re-wrap
/// without re-prompting, exposes the `recoveryCode` **once** for the user to
/// save, and tracks whether the user acknowledged saving it.
///
/// ## What lives where
///
/// - **The recovery key / code** — only in the Keychain cache
///   (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) and in whatever the
///   user saved. **Never** in `UserDefaults`, never logged, never sent
///   anywhere. `AESGCMBackupEncryption` reads the same `RecoveryKeyStore`
///   directly when sealing.
/// - **The acknowledgement flag** — a single `Bool` in `UserDefaults`, keyed
///   by the key's non-reversible `keyID` fingerprint, so rotating the key
///   resets it. It reveals nothing.
///
/// Losing the Keychain cache (a new device, a wipe) is expected and safe —
/// that is exactly when the user supplies the code they saved. The Keychain
/// cache is **not** the disaster-recovery root.
actor RecoveryKeyManager {

    private let store: any RecoveryKeyStore
    private let defaults: UserDefaults
    private let makeKey: @Sendable () -> PersonalAIRecoveryKey

    private static let acknowledgedKeyPrefix = "com.evenai.personalai.recovery-key.acknowledged."

    /// `defaultsSuiteName` is a `Sendable` `String?` (not a `UserDefaults`
    /// instance) so this actor's initializer never has a non-`Sendable`
    /// value sent across an isolation boundary. `nil` → `.standard`.
    init(
        store: any RecoveryKeyStore,
        defaultsSuiteName: String? = nil,
        makeKey: @escaping @Sendable () -> PersonalAIRecoveryKey = { PersonalAIRecoveryKey.generate() }
    ) {
        self.store = store
        self.defaults = defaultsSuiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        self.makeKey = makeKey
    }

    /// The recovery key cached on this device, or `nil` if the user has not
    /// set one up (or the cache is gone). Never fails loudly — a Keychain
    /// error is treated as "no key".
    func currentKey() -> PersonalAIRecoveryKey? {
        (try? store.current()) ?? nil
    }

    /// The status for the "Recovery Protection" UI, given whether the device
    /// has a resolved canonical owner identity (V1: always true — a
    /// Keychain-stable device identity, no account required).
    func status(hasOwnerIdentity: Bool) -> PersonalAIRecoveryProtectionStatus {
        guard hasOwnerIdentity else { return .notSignedIn }
        guard let key = currentKey() else { return .notSetUp }
        return .active(keyFingerprint: key.keyID, acknowledged: isAcknowledged(key))
    }

    /// Generate a **fresh** recovery key, cache it, and return it so the UI
    /// can show the `recoveryCode` exactly once. Clears any prior
    /// acknowledgement (the old code no longer protects new backups). If a
    /// key already exists this replaces it — the caller (`PersonalAIService`)
    /// gates that behind a confirmation.
    func generateAndCache() throws -> PersonalAIRecoveryKey {
        let key = makeKey()
        try store.store(key)
        setAcknowledged(false, for: key)
        return key
    }

    /// Rotate: same as `generateAndCache` — kept as a named action so the
    /// call site reads correctly and a future rotation-specific step (e.g.
    /// re-sealing the latest backup for the new key) has a home.
    func rotate() throws -> PersonalAIRecoveryKey {
        try generateAndCache()
    }

    /// After a successful restore that used a **user-supplied** code on a
    /// device with no cache, adopt that key so subsequent backups on this
    /// device re-wrap for it without re-prompting. The user already holds it,
    /// so it is considered acknowledged.
    func adopt(_ key: PersonalAIRecoveryKey) throws {
        try store.store(key)
        setAcknowledged(true, for: key)
    }

    /// The user confirmed they saved the current code somewhere safe.
    func markCurrentAcknowledged() {
        guard let key = currentKey() else { return }
        setAcknowledged(true, for: key)
    }

    /// Forget the device cache (the user's saved code still works). Used by
    /// full account deletion.
    func clear() {
        if let key = currentKey() { defaults.removeObject(forKey: Self.acknowledgedKeyPrefix + key.keyID) }
        try? store.clear()
    }

    // MARK: - acknowledgement flag (a Bool, keyed by fingerprint)

    private func isAcknowledged(_ key: PersonalAIRecoveryKey) -> Bool {
        defaults.bool(forKey: Self.acknowledgedKeyPrefix + key.keyID)
    }
    private func setAcknowledged(_ value: Bool, for key: PersonalAIRecoveryKey) {
        defaults.set(value, forKey: Self.acknowledgedKeyPrefix + key.keyID)
    }
}
