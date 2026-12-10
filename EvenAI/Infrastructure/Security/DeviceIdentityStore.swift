import Foundation
import Security

/// Persists a stable per-device UUID in the Keychain, independent of app
/// reinstalls. Used later to identify this device to the backend during
/// the `POST /api/auth/device` flow — see the Even AI API specification.
protocol DeviceIdentityStoring: Sendable {
    func currentDeviceID() -> UUID
}

struct KeychainDeviceIdentityStore: DeviceIdentityStoring {
    private let service = "com.evenai.app.device-identity"
    private let account = "device-id"

    func currentDeviceID() -> UUID {
        if let existing = readUUID() {
            return existing
        }
        let newID = UUID()
        write(newID)
        return newID
    }

    private func readUUID() -> UUID? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let string = String(data: data, encoding: .utf8),
              let uuid = UUID(uuidString: string) else {
            return nil
        }
        return uuid
    }

    private func write(_ id: UUID) {
        let data = Data(id.uuidString.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)

        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status != errSecSuccess {
            // Worse than a failed token write: currentDeviceID() still
            // hands back `id` even though it never persisted, so if this
            // keeps failing, every call in this process generates and
            // returns a *different* UUID (readUUID() never finds what
            // was never saved) — a device that looks like a different
            // one to the backend on every launch. The UUID itself isn't
            // sensitive; logging it is what makes this diagnosable.
            AppLogger.auth.error("Failed to save device identity \(id.uuidString, privacy: .public) to Keychain (OSStatus \(status, privacy: .public))")
        }
    }
}

// MARK: - Canonical Personal AI owner id

/// Persists the **canonical Personal AI owner id** this device currently acts
/// as — normally the device's own identity, but after a Recovery Code v2
/// restore it is the *recovered* identity (so future backups keep landing in
/// the same namespace as the restored history). Survives an app reinstall via
/// the Keychain, exactly like `KeychainDeviceIdentityStore`.
///
/// This is a small, non-secret string (an opaque, scheme-prefixed id — see
/// `PersonalAIIdentityProvider`). It is never a token, never key material.
protocol CanonicalOwnerStoring: Sendable {
    func adoptedOwnerID() -> String?
    func setAdoptedOwnerID(_ ownerID: String)
    func clear()
}

struct KeychainCanonicalOwnerStore: CanonicalOwnerStoring {
    private let service = "com.evenai.personalai.canonical-owner"
    private let account = "primary"

    func adoptedOwnerID() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { return nil }
        return value
    }

    func setAdoptedOwnerID(_ ownerID: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        var attributes = base
        attributes[kSecValueData as String] = Data(ownerID.utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(attributes as CFDictionary, nil)
    }

    func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - Personal AI canonical identity resolution

/// Resolves the **canonical Personal AI owner id** — the string that keys the
/// user's encrypted backup namespace (`BackupOwnerTag.tag(_:)`), is embedded in
/// a Recovery Code v2, and must resolve to the SAME value across an app
/// reinstall so a restore can locate the right backup.
///
/// ## V1 resolution order
/// 1. A durable, **verified account identity**, if one is ever supplied
///    (`accountID`). The decommissioned legacy EvenAI/Railway session is
///    deliberately NOT passed here — an unreliable/dead session must never key
///    disaster recovery.
/// 2. Otherwise, an owner id **adopted from a previous Recovery Code v2
///    restore** (`CanonicalOwnerStoring`), so a restored device keeps writing
///    into the recovered namespace.
/// 3. Otherwise, the Keychain-persisted **device UUID**
///    (`DeviceIdentityStoring`), which survives an app reinstall on the same
///    device.
///
/// It never returns a *different* value on repeat calls for the same inputs and
/// never silently mints a fresh id per launch — the one behaviour a recovery
/// identity must not have.
protocol PersonalAIIdentityProviding: Sendable {
    /// `accountID`: a durable, verified account identity, or `nil`. Returns the
    /// canonical owner id, or `nil` only when no identity can be resolved at
    /// all (e.g. the Keychain is entirely unavailable) — callers surface that
    /// as a clear error, never a silent no-op.
    func canonicalOwnerID(accountID: String?) -> String?
    /// Persist `ownerID` as this device's canonical owner after a successful
    /// Recovery Code v2 restore.
    func adoptRecoveredOwnerID(_ ownerID: String)
    /// Drop any adopted owner id (full Personal AI data deletion).
    func forgetRecoveredOwnerID()
}

struct PersonalAIIdentityProvider: PersonalAIIdentityProviding {
    /// Scheme prefixes keep the two identity kinds in separate namespaces so a
    /// future device→account migration is explicit, never an accidental
    /// collision.
    static let accountScheme = "eai-account:"
    static let deviceScheme = "eai-device:"

    private let deviceIdentityStore: any DeviceIdentityStoring
    private let ownerStore: any CanonicalOwnerStoring

    init(
        deviceIdentityStore: any DeviceIdentityStoring = KeychainDeviceIdentityStore(),
        ownerStore: any CanonicalOwnerStoring = KeychainCanonicalOwnerStore()
    ) {
        self.deviceIdentityStore = deviceIdentityStore
        self.ownerStore = ownerStore
    }

    func canonicalOwnerID(accountID: String?) -> String? {
        if let accountID, !accountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return Self.accountScheme + accountID
        }
        if let adopted = ownerStore.adoptedOwnerID(), !adopted.isEmpty {
            return adopted
        }
        return Self.deviceScheme + deviceIdentityStore.currentDeviceID().uuidString
    }

    func adoptRecoveredOwnerID(_ ownerID: String) {
        guard !ownerID.isEmpty else { return }
        ownerStore.setAdoptedOwnerID(ownerID)
    }

    func forgetRecoveredOwnerID() {
        ownerStore.clear()
    }
}

// MARK: - App Attest key cache

/// Persists the **one** App Attest key identifier this device generates (App
/// Attest keys are meant to be generated once per app install and reused —
/// regenerating on every launch would defeat its "stable device instance"
/// purpose) plus whether it has completed one-time attestation. Never the key
/// material itself — App Attest keys are Secure-Enclave-resident and never
/// leave it; this store only ever holds the opaque key identifier string
/// Apple's API returns, and a boolean.
protocol AppAttestKeyStoring: Sendable {
    func currentKeyID() -> AppAttestKeyID?
    func setCurrentKeyID(_ keyID: AppAttestKeyID)
    /// Whether `currentKeyID()` has already completed one-time attestation
    /// with the Worker (so subsequent calls only need a cheap assertion).
    func isAttested() -> Bool
    func markAttested()
    func clear()
}

struct KeychainAppAttestKeyStore: AppAttestKeyStoring {
    private let service = "com.evenai.personalai.app-attest-key"
    private let keyIDAccount = "key-id"
    private let attestedAccount = "attested"

    func currentKeyID() -> AppAttestKeyID? {
        readString(account: keyIDAccount).map(AppAttestKeyID.init(value:))
    }

    func setCurrentKeyID(_ keyID: AppAttestKeyID) {
        write(keyID.value, account: keyIDAccount)
        // A new key has never been attested yet.
        write("0", account: attestedAccount)
    }

    func isAttested() -> Bool {
        readString(account: attestedAccount) == "1"
    }

    func markAttested() {
        write("1", account: attestedAccount)
    }

    func clear() {
        for account in [keyIDAccount, attestedAccount] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
            SecItemDelete(query as CFDictionary)
        }
    }

    private func readString(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { return nil }
        return value
    }

    private func write(_ value: String, account: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        var attributes = base
        attributes[kSecValueData as String] = Data(value.utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(attributes as CFDictionary, nil)
    }
}

/// In-memory store for tests / previews — mirrors `InMemoryRecoveryKeyStore`'s
/// role.
final class InMemoryAppAttestKeyStore: AppAttestKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var keyID: AppAttestKeyID?
    private var attested = false

    func currentKeyID() -> AppAttestKeyID? { lock.lock(); defer { lock.unlock() }; return keyID }
    func setCurrentKeyID(_ keyID: AppAttestKeyID) { lock.lock(); self.keyID = keyID; attested = false; lock.unlock() }
    func isAttested() -> Bool { lock.lock(); defer { lock.unlock() }; return attested }
    func markAttested() { lock.lock(); attested = true; lock.unlock() }
    func clear() { lock.lock(); keyID = nil; attested = false; lock.unlock() }
}

// MARK: - Sign in with Apple identity (Stage B)

/// Persists the ONE thing Stage B ever needs to remember about a linked
/// Apple identity: Apple's own stable, opaque subject identifier
/// (`AppleIdentityCredential.appleUserID`). Never the identity token, never
/// an email, never a display name — see `AppleIdentityCredential`'s own doc
/// comment. `nil` means "not linked", the default, unremarkable state.
protocol AppleIdentityStoring: Sendable {
    func linkedAppleUserID() -> String?
    func setLinkedAppleUserID(_ appleUserID: String)
    /// Forgets the link (user-initiated "Unlink", or a detected revocation).
    /// Never touches Recovery Code v2, the recovery key cache, or
    /// `CanonicalOwnerStoring` — unlinking Apple never changes which
    /// namespace this device's local data belongs to.
    func clear()
}

struct KeychainAppleIdentityStore: AppleIdentityStoring {
    private let service = "com.evenai.personalai.apple-identity"
    private let account = "linked-apple-user-id"

    func linkedAppleUserID() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { return nil }
        return value
    }

    func setLinkedAppleUserID(_ appleUserID: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        var attributes = base
        attributes[kSecValueData as String] = Data(appleUserID.utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(attributes as CFDictionary, nil)
    }

    func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// In-memory store for tests / previews.
final class InMemoryAppleIdentityStore: AppleIdentityStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var appleUserID: String?

    init(_ appleUserID: String? = nil) { self.appleUserID = appleUserID }

    func linkedAppleUserID() -> String? { lock.lock(); defer { lock.unlock() }; return appleUserID }
    func setLinkedAppleUserID(_ appleUserID: String) { lock.lock(); self.appleUserID = appleUserID; lock.unlock() }
    func clear() { lock.lock(); appleUserID = nil; lock.unlock() }
}
