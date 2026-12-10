import Foundation
import CryptoKit

/// A high-entropy **recovery key** for Personal AI backups.
///
/// It is *not* the key that encrypts a backup. It is a **key-encryption key**
/// (KEK): each backup gets a fresh random data-encryption key (DEK), and that
/// DEK is wrapped (AES-GCM) once with the device key and once with this
/// recovery key (see `AESGCMBackupEncryption` / `BackupKeyWrapping`). On a new
/// iPhone, where the device key is gone, the user supplies this recovery key
/// and the DEK — and therefore the backup — is recoverable.
///
/// - **256 bits of entropy** (`SymmetricKey(size: .bits256)`). Never derived
///   from a passphrase — a passphrase path would require a memory-hard KDF
///   (Argon2id / scrypt), which is a deliberate future choice, not this.
/// - **Versioned** (`version`), **integrity-protected** (a truncated SHA-256
///   checksum inside the export string catches a mistyped code before any
///   decryption is attempted), and **round-trips** through `recoveryCode` and
///   `serialized()`.
/// - `keyID` is a deterministic, non-reversible fingerprint. It is what a
///   backup envelope records ("this DEK slot is wrapped for recovery key X"),
///   so on import the supplied key can be matched to the right slot. It is
///   **not** the key and reveals nothing about it.
/// - **No plaintext key** goes into a log, a backup manifest, an envelope
///   header, or any remote payload. The `recoveryCode` / `serialized()` forms
///   ARE key material and must be handled like a password.
struct PersonalAIRecoveryKey: Sendable, Equatable {

    /// Bump when the derivation of `keyID` / `checksum` / the code format
    /// changes. A backup envelope records the version it was wrapped under.
    static let currentVersion = 1

    let version: Int
    /// 16-hex-char deterministic fingerprint of the raw key. Safe to store in
    /// an envelope header.
    let keyID: String
    /// The raw 256-bit key. Never serialized except inside `recoveryCode` /
    /// `serialized()`, never logged.
    let rawKey: SymmetricKey

    enum RecoveryKeyError: Error, Equatable, Sendable {
        case unsupportedVersion(Int)
        case malformedCode
        case checksumMismatch
        /// v2: the HMAC authentication tag did not verify — a changed owner-id
        /// byte, a changed key byte, or a changed tag byte. The code is
        /// rejected before it can be used for anything.
        case integrityMismatch
        case malformedSerialization
        case wrongKeyLength
    }

    private init(version: Int, keyID: String, rawKey: SymmetricKey) {
        self.version = version
        self.keyID = keyID
        self.rawKey = rawKey
    }

    // MARK: - Generation

    /// A fresh random recovery key.
    static func generate() -> PersonalAIRecoveryKey {
        make(from: SymmetricKey(size: .bits256))
    }

    /// Rebuild from exactly 32 raw bytes (e.g. after unwrapping from storage).
    static func fromRawBytes(_ bytes: Data) throws -> PersonalAIRecoveryKey {
        guard bytes.count == 32 else { throw RecoveryKeyError.wrongKeyLength }
        return make(from: SymmetricKey(data: bytes))
    }

    private static func make(from key: SymmetricKey) -> PersonalAIRecoveryKey {
        PersonalAIRecoveryKey(version: currentVersion, keyID: Self.keyID(for: key), rawKey: key)
    }

    private var rawKeyBytes: Data { rawKey.withUnsafeBytes { Data($0) } }

    static func keyID(for key: SymmetricKey) -> String {
        let bytes = key.withUnsafeBytes { Data($0) }
        let digest = SHA256.hash(data: Data("evenai.personal-ai.recovery-key.v1.id".utf8) + bytes)
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func checksum(for keyBytes: Data) -> Data {
        Data(SHA256.hash(data: Data("evenai.personal-ai.recovery-key.v1.checksum".utf8) + keyBytes).prefix(4))
    }

    // MARK: - Export / import — the human-transferable "recovery code"

    /// `EARK1-XXXX-XXXX-…` — RFC 4648 base32 (upper, no padding) of
    /// `rawKey(32) ‖ checksum(4)`, grouped in 4s. This IS key material.
    var recoveryCode: String {
        let payload = rawKeyBytes + Self.checksum(for: rawKeyBytes)
        let body = Base32.encode(payload)
        let groups = stride(from: 0, to: body.count, by: 4).map { start -> String in
            let s = body.index(body.startIndex, offsetBy: start)
            let e = body.index(s, offsetBy: 4, limitedBy: body.endIndex) ?? body.endIndex
            return String(body[s..<e])
        }
        return (["EARK\(version)"] + groups).joined(separator: "-")
    }

    /// Parse a `recoveryCode`. Case-insensitive; spaces and the grouping
    /// dashes *within the body* are optional — the `EARK<version>-` head and
    /// its separating dash are required (the version digit would otherwise run
    /// into the body). Rejects a wrong version, a bad charset, a wrong length,
    /// or a checksum mismatch (a mistyped code) — *before* it can be used for
    /// decryption.
    init(recoveryCode code: String) throws {
        // Spaces are accepted anywhere a dash is (so "EARK1 XXXX XXXX" works).
        let compact = code.uppercased().replacingOccurrences(of: " ", with: "-")
        guard let firstDash = compact.firstIndex(of: "-") else { throw RecoveryKeyError.malformedCode }
        let head = String(compact[..<firstDash])
        let body = String(compact[compact.index(after: firstDash)...]).replacingOccurrences(of: "-", with: "")
        guard head.hasPrefix("EARK"), let v = Int(head.dropFirst(4)) else { throw RecoveryKeyError.malformedCode }
        guard v == Self.currentVersion else { throw RecoveryKeyError.unsupportedVersion(v) }
        guard !body.isEmpty, let payload = Base32.decode(body), payload.count == 36 else {
            throw RecoveryKeyError.malformedCode
        }
        let keyBytes = payload.prefix(32)
        let given = Data(payload.suffix(4))
        guard given == Self.checksum(for: Data(keyBytes)) else { throw RecoveryKeyError.checksumMismatch }
        self = Self.make(from: SymmetricKey(data: keyBytes))
    }

    // MARK: - Export / import — the programmatic "recovery file"

    /// A small framed binary form for programmatic storage (e.g. a document the
    /// user keeps in Files / on a Mac). Same content as `recoveryCode`; still
    /// key material.
    ///
    /// ```
    /// "EARKF" + versionByte(1) + UInt16BE(headerLen) + headerJSON{version,keyID} + rawKey(32) + checksum(4)
    /// ```
    func serialized() -> Data {
        let header = try! JSONEncoder().encode(SerializedHeader(version: version, keyID: keyID))
        var out = Data("EARKF".utf8)
        out.append(UInt8(version & 0xFF))
        var len = UInt16(header.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(header)
        out.append(rawKeyBytes)
        out.append(Self.checksum(for: rawKeyBytes))
        return out
    }

    init(serialized data: Data) throws {
        let magic = Data("EARKF".utf8)
        guard data.count > magic.count + 3, data.prefix(magic.count) == magic else {
            throw RecoveryKeyError.malformedSerialization
        }
        var cursor = data.index(data.startIndex, offsetBy: magic.count)
        let versionByte = Int(data[cursor]); cursor = data.index(after: cursor)
        guard versionByte == Self.currentVersion else { throw RecoveryKeyError.unsupportedVersion(versionByte) }
        let lenBytes = data[cursor ..< data.index(cursor, offsetBy: 2)]
        let headerLen = Int(UInt16(bigEndian: lenBytes.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }))
        cursor = data.index(cursor, offsetBy: 2)
        guard data.distance(from: cursor, to: data.endIndex) == headerLen + 32 + 4 else {
            throw RecoveryKeyError.malformedSerialization
        }
        cursor = data.index(cursor, offsetBy: headerLen)   // header content not required to reconstruct
        let keyBytes = Data(data[cursor ..< data.index(cursor, offsetBy: 32)])
        let given = Data(data[data.index(cursor, offsetBy: 32) ..< data.endIndex])
        guard given == Self.checksum(for: keyBytes) else { throw RecoveryKeyError.checksumMismatch }
        self = Self.make(from: SymmetricKey(data: keyBytes))
    }

    private struct SerializedHeader: Codable { var version: Int; var keyID: String }
}

extension PersonalAIRecoveryKey: Identifiable {
    /// The non-reversible fingerprint — stable per key, safe to use as a
    /// SwiftUI `.sheet(item:)` identity. Not the key.
    var id: String { keyID }
}

// MARK: - RFC 4648 base32 (upper, no padding)

private enum Base32 {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    static func encode(_ data: Data) -> String {
        var out = ""
        var buffer = 0
        var bits = 0
        for byte in data {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                out.append(alphabet[(buffer >> bits) & 0x1F])
                buffer &= (1 << bits) - 1
            }
        }
        if bits > 0 {
            out.append(alphabet[(buffer << (5 - bits)) & 0x1F])
        }
        return out
    }

    static func decode(_ string: String) -> Data? {
        var lookup: [Character: Int] = [:]
        for (i, c) in alphabet.enumerated() { lookup[c] = i }
        var out = Data()
        var buffer = 0
        var bits = 0
        for c in string {
            guard let value = lookup[c] else { return nil }
            buffer = (buffer << 5) | value
            bits += 5
            if bits >= 8 {
                bits -= 8
                out.append(UInt8((buffer >> bits) & 0xFF))
                buffer &= (1 << bits) - 1
            }
        }
        return out
    }
}

/// **R2 Durability V1 — the recovery identity contract.**
///
/// Personal AI memory is recoverable after total local loss (app deleted,
/// device wiped, new iPhone) from **two independent factors**, neither of
/// which is a server-held plaintext secret:
///
/// 1. **Account identity** — the signed-in EvenAI account id (`ownerID`,
///    already flowing through `PersonalOwnerBox`). It binds deterministically
///    to an object namespace via `BackupOwnerTag.tag(_:)` — the same salted
///    SHA-256 the backup envelope header records and the (future) Worker
///    derives server-side from the verified token. It decides *which* backup
///    objects belong to this user and lets a restore reject a foreign backup
///    before any decryption.
/// 2. **User-held recovery code** — the `EARK1-…` string (or the exported
///    recovery file) the user saved when they turned on off-device backup. It
///    is the *only* way to unwrap a wrapped backup's data key on a device
///    that no longer has the original Keychain key. A checksum inside the
///    code catches a mistyped entry before any decryption is attempted.
///
/// The device Keychain may cache the recovery key for convenience (so
/// day-to-day backups re-wrap without re-prompting), but that cache is
/// **never the disaster-recovery root** — losing it (a new device) is exactly
/// the case the user-held code covers.
struct PersonalAIRecoveryIdentity: Sendable, Equatable {
    /// The signed-in EvenAI account id.
    let ownerID: String
    /// `BackupOwnerTag.tag(ownerID)` — deterministic, opaque, no PII. The only
    /// owner identifier that appears in an object key or an envelope header.
    let ownerTag: String
    /// The recovery key reconstructed from the user's saved code / file.
    let recoveryKey: PersonalAIRecoveryKey

    init(ownerID: String, recoveryKey: PersonalAIRecoveryKey) {
        self.ownerID = ownerID
        self.ownerTag = BackupOwnerTag.tag(ownerID)
        self.recoveryKey = recoveryKey
    }

    /// Parse + validate a user-typed recovery code against the current
    /// account. Throws `PersonalAIRecoveryKey.RecoveryKeyError` for a
    /// malformed / mistyped / wrong-version code — *before* it can be used
    /// for decryption, so a bad entry changes nothing.
    static func fromRecoveryCode(_ code: String, ownerID: String) throws -> PersonalAIRecoveryIdentity {
        PersonalAIRecoveryIdentity(ownerID: ownerID, recoveryKey: try PersonalAIRecoveryKey(recoveryCode: code))
    }

    /// Parse + validate a picked recovery file (`serialized()` form).
    static func fromRecoveryFile(_ data: Data, ownerID: String) throws -> PersonalAIRecoveryIdentity {
        PersonalAIRecoveryIdentity(ownerID: ownerID, recoveryKey: try PersonalAIRecoveryKey(serialized: data))
    }
}

/// What the "Recovery Protection" UI shows — a plain state, no secret.
enum PersonalAIRecoveryProtectionStatus: Sendable, Equatable {
    /// No canonical owner identity could be resolved at all (e.g. the Keychain
    /// is unavailable). In V1 this is effectively unreachable — the device's
    /// own Keychain-stable identity keys the namespace, no account required.
    case notSignedIn
    /// Signed in, but the user has not generated a recovery code yet. Backups
    /// (if any) are `"EAPB1"` direct — restorable only on this device.
    case notSetUp
    /// A recovery key exists on this device. `acknowledged` is `true` once the
    /// user confirmed they saved the code somewhere safe. `keyFingerprint` is
    /// the non-reversible `PersonalAIRecoveryKey.keyID` — safe to display.
    case active(keyFingerprint: String, acknowledged: Bool)

    var isActive: Bool { if case .active = self { return true } else { return false } }
    var needsAcknowledgement: Bool {
        if case .active(_, let acknowledged) = self { return !acknowledged } else { return false }
    }
}

/// The outcome of a recovery-code restore attempt — drives the restore UI
/// without leaking anything.
enum PersonalAIRecoveryRestoreOutcome: Sendable, Equatable {
    case restored(memories: Int, messages: Int)
    /// The typed code / picked file was malformed or the wrong version.
    case invalidCode
    /// The code parsed but matches no recovery slot in the newest backup
    /// (e.g. a rotated code against a pre-rotation backup, or the wrong key).
    case codeDoesNotMatchBackup
    /// No backup was found for this account off-device.
    case noBackupFound
    /// A backup was found but its owner does not match the signed-in account.
    case ownerMismatch
    /// The backup could not be decrypted / validated (corruption) and no
    /// earlier valid backup was available.
    case backupUnreadable
    /// No account is signed in.
    case notSignedIn

    var succeeded: Bool { if case .restored = self { return true } else { return false } }
}

// MARK: - Recovery Code v2 (carries the canonical owner id)

/// **Recovery Code v2.**
///
/// A v1 code (`EARK1-…`) carries only key material, so a brand-new device — no
/// Keychain, no account, no backend — cannot learn *which* backup namespace to
/// open. A v2 code (`EARK2-…`) additionally carries the **canonical Personal AI
/// owner id**, HMAC-authenticated under the recovery key itself, so the code
/// alone reconstructs BOTH recovery factors after total local loss.
///
/// The version digit is the **code-format** version, independent of
/// `PersonalAIRecoveryKey.currentVersion` (still 1): a v2 code wraps a v1 key
/// plus the owner id.
///
/// Base32 body (RFC 4648 upper, no padding, dash-grouped in 4s):
/// ```
///   ownerIDLength : UInt16 big-endian
///   ownerID       : UTF-8 bytes (ownerIDLength)   — an opaque scheme-prefixed id, never PII / a token
///   rawKey        : 32 bytes
///   tag           : 16 bytes = HMAC-SHA256(key: rawKey,
///                     message: DOMAIN ‖ 0x02 ‖ ownerIDLength ‖ ownerID ‖ rawKey)[0..<16]
/// ```
/// The tag binds owner id ↔ key: any changed body byte fails verification
/// (`integrityMismatch`) before the code can be used. It contains **no**
/// account/session token, Worker secret, OpenAI key, password, or plaintext
/// memory — only high-entropy key material and the opaque owner id.
enum RecoveryCodeV2 {

    static let codeVersion = 2
    static let maxOwnerIDBytes = 512
    private static let tagLength = 16
    private static let domain = Data("evenai.personal-ai.recovery-code.v2".utf8)

    struct Parsed: Sendable, Equatable {
        let ownerID: String
        let recoveryKey: PersonalAIRecoveryKey
    }

    /// Whether `code` is shaped like a v2 code (`EARK2` head). Cheap; does not
    /// validate the body.
    static func looksLikeV2(_ code: String) -> Bool {
        let head = code.uppercased().replacingOccurrences(of: " ", with: "-")
        return head == "EARK2" || head.hasPrefix("EARK2-")
    }

    static func encode(ownerID: String, recoveryKey: PersonalAIRecoveryKey) -> String {
        let ownerBytes = Data(ownerID.utf8)
        let rawKey = recoveryKey.rawKey.withUnsafeBytes { Data($0) }

        var body = Data()
        appendUInt16BE(UInt16(truncatingIfNeeded: ownerBytes.count), to: &body)
        body.append(ownerBytes)
        body.append(rawKey)
        body.append(tag(ownerBytes: ownerBytes, rawKey: rawKey))

        let base = Base32.encode(body)
        let groups = stride(from: 0, to: base.count, by: 4).map { start -> String in
            let s = base.index(base.startIndex, offsetBy: start)
            let e = base.index(s, offsetBy: 4, limitedBy: base.endIndex) ?? base.endIndex
            return String(base[s..<e])
        }
        return (["EARK\(codeVersion)"] + groups).joined(separator: "-")
    }

    /// Parse + authenticate a v2 code. Case-insensitive; spaces and the
    /// body-grouping dashes are optional (the `EARK2-` head and its dash are
    /// required). Rejects a wrong version, bad charset/length, or a failed
    /// authentication tag — all *before* the key or owner id can be used.
    static func decode(_ code: String) throws -> Parsed {
        let compact = code.uppercased().replacingOccurrences(of: " ", with: "-")
        guard let firstDash = compact.firstIndex(of: "-") else {
            throw PersonalAIRecoveryKey.RecoveryKeyError.malformedCode
        }
        let head = String(compact[..<firstDash])
        let bodyText = String(compact[compact.index(after: firstDash)...]).replacingOccurrences(of: "-", with: "")
        guard head.hasPrefix("EARK"), let v = Int(head.dropFirst(4)) else {
            throw PersonalAIRecoveryKey.RecoveryKeyError.malformedCode
        }
        guard v == codeVersion else { throw PersonalAIRecoveryKey.RecoveryKeyError.unsupportedVersion(v) }
        guard !bodyText.isEmpty, let body = Base32.decode(bodyText), body.count >= 2 + 32 + tagLength else {
            throw PersonalAIRecoveryKey.RecoveryKeyError.malformedCode
        }

        let bytes = [UInt8](body)
        let ownerLen = Int(bytes[0]) << 8 | Int(bytes[1])
        guard ownerLen > 0, ownerLen <= maxOwnerIDBytes, bytes.count == 2 + ownerLen + 32 + tagLength else {
            throw PersonalAIRecoveryKey.RecoveryKeyError.malformedCode
        }
        let ownerBytes = Data(bytes[2 ..< 2 + ownerLen])
        let rawKey = Data(bytes[2 + ownerLen ..< 2 + ownerLen + 32])
        let givenTag = Data(bytes[2 + ownerLen + 32 ..< bytes.count])

        guard constantTimeEquals(givenTag, tag(ownerBytes: ownerBytes, rawKey: rawKey)) else {
            throw PersonalAIRecoveryKey.RecoveryKeyError.integrityMismatch
        }
        guard let ownerID = String(data: ownerBytes, encoding: .utf8), !ownerID.isEmpty else {
            throw PersonalAIRecoveryKey.RecoveryKeyError.malformedCode
        }
        return Parsed(ownerID: ownerID, recoveryKey: try PersonalAIRecoveryKey.fromRawBytes(rawKey))
    }

    private static func tag(ownerBytes: Data, rawKey: Data) -> Data {
        var message = domain
        message.append(UInt8(codeVersion))
        appendUInt16BE(UInt16(truncatingIfNeeded: ownerBytes.count), to: &message)
        message.append(ownerBytes)
        message.append(rawKey)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: rawKey))
        return Data(mac).prefix(tagLength)
    }

    private static func appendUInt16BE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value >> 8))
        data.append(UInt8(value & 0xFF))
    }

    private static func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }
}

extension PersonalAIRecoveryKey {
    /// The **v2** recovery code for this key, bound to `ownerID`. Key material —
    /// show once, never log, never persist outside the Keychain cache.
    func recoveryCodeV2(ownerID: String) -> String {
        RecoveryCodeV2.encode(ownerID: ownerID, recoveryKey: self)
    }
}

extension PersonalAIRecoveryIdentity {
    /// **New-device / total-loss path.** Reconstruct BOTH recovery factors from
    /// a v2 code alone — no externally-supplied owner id (the code carries it,
    /// HMAC-authenticated). A malformed / tampered code throws before anything
    /// is touched.
    static func fromRecoveryCodeV2(_ code: String) throws -> PersonalAIRecoveryIdentity {
        let parsed = try RecoveryCodeV2.decode(code)
        return PersonalAIRecoveryIdentity(ownerID: parsed.ownerID, recoveryKey: parsed.recoveryKey)
    }
}

/// What the "Your Recovery Code" sheet shows: the code string (key material —
/// shown once) plus the non-reversible key fingerprint (safe as a view id and
/// for the `.active` status). Never persisted or logged by the UI.
struct PersonalAIRecoveryCode: Sendable, Equatable, Identifiable {
    let text: String
    let keyFingerprint: String
    var id: String { keyFingerprint }
}

// MARK: - Recovery-Code-v2-derived ownership proof (App Attest adoption)

/// **Proves "I hold the recovery secret for this namespace" to the backup
/// Worker without ever sending the recovery code, the raw recovery key, or
/// any symmetric secret the Worker could reuse to forge a proof.**
///
/// The Worker's ownership check has to work with **zero knowledge of the
/// recovery key** (that key is the whole point of the recovery mechanism —
/// it never touches the network). A shared-secret challenge-response (HMAC)
/// cannot satisfy that: the verifier would need the same secret the prover
/// has, which is exactly what must never be sent. The answer is asymmetric:
///
///  1. **Deterministically derive** an Ed25519 signing keypair from the
///     recovery key's raw bytes (`HKDF-SHA256`, domain-separated). Nothing is
///     stored — the same recovery key always re-derives the same keypair, on
///     any device, the moment the user re-enters their Recovery Code v2.
///  2. On the device that **already owns** a namespace, publish only the
///     **public** key to the Worker (`registerOwnershipKey`) — a one-time
///     step, right after "Create Recovery Code" succeeds.
///  3. On a **new** device, reconstruct the same keypair from the re-entered
///     code, sign a Worker-issued single-use challenge bound to the claimed
///     `ownerTag`, and send only `{publicKey, signature}`. The Worker
///     verifies the signature against the *registered* public key — it can
///     verify a proof it could never have forged itself, and it still never
///     learns anything that would let it decrypt a single byte of the backup.
///
/// Changing the Recovery Code (rotation) changes `recoveryKey.rawKey`, which
/// changes the derived keypair, which makes every prior registration/proof
/// stop matching — rotation invalidates old proofs by construction, with no
/// separate revocation step needed.
enum RecoveryOwnershipKey {

    private static let domain = Data("evenai.personal-ai.backup.ownership-key.v1".utf8)

    /// Deterministically derives the Ed25519 signing keypair for `recoveryKey`.
    /// Pure function of the recovery key's raw bytes — **never persisted**;
    /// recomputed on demand every time it's needed (registration, adoption).
    /// The private key this returns must never be sent anywhere; only
    /// `publicKeyData(for:)` and `signAdoption(...)`'s output are safe to
    /// transmit.
    static func signingKey(for recoveryKey: PersonalAIRecoveryKey) -> Curve25519.Signing.PrivateKey {
        let seed = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: recoveryKey.rawKey,
            info: domain,
            outputByteCount: 32
        )
        // A 32-byte HKDF output is always a valid Curve25519 signing seed —
        // this initializer does not fail for any 32-byte input.
        return seed.withUnsafeBytes { try! Curve25519.Signing.PrivateKey(rawRepresentation: Data($0)) }
    }

    /// The public half — safe to send to the Worker and to store there
    /// (`registerOwnershipKey`). Reveals nothing about the recovery key.
    static func publicKeyData(for recoveryKey: PersonalAIRecoveryKey) -> Data {
        signingKey(for: recoveryKey).publicKey.rawRepresentation
    }

    /// Signs a Worker-issued adoption `challenge`, binding the signature to
    /// the specific `ownerTag` being claimed — so a signature captured for
    /// one namespace/challenge can never be replayed for another. Only this
    /// signature (never the recovery key) is sent to the Worker.
    static func signAdoption(challenge: Data, ownerTag: String, recoveryKey: PersonalAIRecoveryKey) -> Data {
        let message = adoptionMessage(challenge: challenge, ownerTag: ownerTag)
        return (try? signingKey(for: recoveryKey).signature(for: message)) ?? Data()
    }

    /// Verifies a claimed adoption signature against a **registered** public
    /// key (never the recovery key itself — this is what makes the Worker's
    /// side of the check possible with zero knowledge of the secret).
    static func verifyAdoption(signature: Data, challenge: Data, ownerTag: String, publicKeyData: Data) -> Bool {
        guard let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData) else { return false }
        let message = adoptionMessage(challenge: challenge, ownerTag: ownerTag)
        return publicKey.isValidSignature(signature, for: message)
    }

    private static func adoptionMessage(challenge: Data, ownerTag: String) -> Data {
        domain + challenge + Data(ownerTag.utf8)
    }
}
