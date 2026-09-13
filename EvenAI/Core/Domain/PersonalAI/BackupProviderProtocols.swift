import Foundation

// MARK: - Backup encryption

/// Seals / opens a backup payload. The domain layer knows only this — never
/// `CryptoKit`, never a provider. The default production conformer is
/// `AESGCMBackupEncryption` (AES-256-GCM, key from the Keychain
/// `SymmetricKeyStore`, the same key class as the local cache).
///
/// **Nothing that reaches a `BackupStore` is ever plaintext.** The coordinator
/// seals the `PersonalDataBundle` with this before `putBackup`.
protocol BackupEncryptionProviding: Sendable {
    /// Plaintext → an opaque, self-describing encrypted blob
    /// (`EncryptedBackupEnvelope` framing).
    func seal(_ plaintext: Data) throws -> Data
    /// Encrypted blob → plaintext. Throws on a wrong key, tampering, an
    /// unsupported envelope version, or an unknown scheme.
    func open(_ sealed: Data) throws -> Data
    /// Stable id of the algorithm + key class, recorded in the envelope
    /// header so a future scheme change is detectable.
    var schemeIdentifier: String { get }
}

enum BackupEncryptionError: Error, Equatable, Sendable {
    case unsupportedEnvelopeVersion(found: Int, supported: Int)
    case unsupportedScheme(String)
    case integrityMismatch
    case malformedEnvelope
    case sealFailed
    case openFailed          // wrong key / tampered ciphertext
    /// A recovery-key open was attempted on a backup that has no recovery slot
    /// (a legacy or direct-format backup).
    case recoveryNotAvailable
    /// The supplied recovery key matches no slot in this backup — e.g. a
    /// rotated recovery key against a pre-rotation backup.
    case recoveryKeyMismatch

    var code: String {
        switch self {
        case .unsupportedEnvelopeVersion: return "envelope-version"
        case .unsupportedScheme: return "scheme"
        case .integrityMismatch: return "integrity"
        case .malformedEnvelope: return "malformed-envelope"
        case .sealFailed: return "seal"
        case .openFailed: return "open"
        case .recoveryNotAvailable: return "recovery-unavailable"
        case .recoveryKeyMismatch: return "recovery-key-mismatch"
        }
    }
}

// MARK: - Object transport (the raw HTTPS verbs)

/// One object in a backup object store, as seen from outside the payload.
struct BackupObjectRef: Codable, Hashable, Sendable {
    var key: String
    var size: Int
    var etag: String?
    var lastModified: Date?
}

/// The raw object-storage operations, over **already-authorised URLs**
/// (pre-signed — see `BackupCredentialProviding`). Provider-neutral: an S3 /
/// R2 / GCS pre-signed URL all look the same here. Carries **no credentials
/// of its own**.
///
/// Production default: `DormantBackupObjectTransport` (throws `.notConfigured`).
protocol BackupObjectTransport: Sendable {
    func put(_ data: Data, to url: URL, headers: [String: String]) async throws
    func get(_ url: URL) async throws -> Data
    func delete(_ url: URL) async throws
    /// Object metadata, or `nil` for a 404.
    func head(_ url: URL) async throws -> BackupObjectRef?
}

enum BackupTransportError: Error, Equatable, Sendable {
    case notConfigured
    case network
    case http(status: Int)
    case notFound
    case truncated(expected: Int, got: Int)

    var code: String {
        switch self {
        case .notConfigured: return "not-configured"
        case .network: return "network"
        case .http(let s): return "http\(s)"
        case .notFound: return "not-found"
        case .truncated: return "truncated"
        }
    }

    var isRetryable: Bool {
        switch self {
        case .network, .truncated: return true
        case .http(let s): return s >= 500 || s == 429
        case .notConfigured, .notFound: return false
        }
    }
}

// MARK: - Credential seam (how the app is allowed to touch the store)

enum BackupObjectOperation: String, Codable, Sendable, CaseIterable {
    case put, get, delete, head, list
}

/// A short-lived, single-operation, key-scoped authorisation to touch the
/// backup object store.
struct PresignedBackupRequest: Sendable {
    var url: URL
    var headers: [String: String]
    var expiresAt: Date
    /// Opaque id the authorizer stamped on this grant (also embedded in the
    /// signed URL). Lets a store / test detect a replayed grant. `nil` for a
    /// legacy provider that does not issue one.
    var grantID: String?
    /// What this grant actually permits — one operation on one key. When
    /// present, `BackupAuthorizationClient` refuses to use the grant for
    /// anything else. `nil` for a legacy provider.
    var scope: BackupAuthorizationScope?

    init(
        url: URL,
        headers: [String: String],
        expiresAt: Date,
        grantID: String? = nil,
        scope: BackupAuthorizationScope? = nil
    ) {
        self.url = url
        self.headers = headers
        self.expiresAt = expiresAt
        self.grantID = grantID
        self.scope = scope
    }

    var isExpired: Bool { Date() >= expiresAt }

    /// True when this grant's `scope` covers exactly `operation` on `key`
    /// under `ownerTag`. Returns `false` when `scope` is `nil` — a production
    /// grant must carry its scope (`BackupAuthorizationClient` refuses one
    /// that does not).
    func covers(_ operation: BackupObjectOperation, key: String, ownerTag: String) -> Bool {
        guard let scope else { return false }
        return scope.authorizes(operation, key: key, ownerTag: ownerTag)
    }
}

/// **The security boundary.** A production iPhone app must never embed a
/// permanent object-store secret (an R2 access key). Instead it asks an
/// authenticated server endpoint — a small Cloudflare Worker — for a
/// short-lived **pre-signed URL** for exactly one operation on exactly one
/// key, scoped to the caller's own `ownerTag` prefix. The Worker holds the R2
/// credentials; it verifies the caller's identity token (Sign in with Apple /
/// the EvenAI account token) before signing.
///
/// Production default: `NotConfiguredBackupCredentialProvider`
/// (`isConfigured == false`, every call throws). Nothing about R2 is live
/// until a Worker URL is configured — which is a later, separately-approved
/// step.
protocol BackupCredentialProviding: Sendable {
    func presign(_ operation: BackupObjectOperation, key: String, ownerTag: String) async throws -> PresignedBackupRequest
    /// `false` in production today — no backup infra is deployed.
    var isConfigured: Bool { get }
}

// MARK: - Ownership adoption (App Attest + Recovery Code v2 → scoped backup auth)
//
// R2 Durability V1 — Stage 1 (code-only trust layer). Backup ownership must
// not be permanently bound to one physical device: a new iPhone holding only
// the user's Recovery Code v2 must be able to securely **adopt** the same
// `ownerTag` namespace after proving (a) it is a legitimate EvenAI app
// instance (App Attest) and (b) it genuinely holds the recovery secret for
// that namespace — **without ever sending the raw Recovery Code or the raw
// recovery key to the Worker.** See `RecoveryOwnershipKey` (deterministic,
// device-side-only Ed25519 keypair derived from the recovery key) for how
// ownership is proven with only a public key and per-challenge signatures
// ever crossing the network.
//
// App Attest here is **authorization / abuse protection only** — it answers
// "is this a genuine app instance", never "which user is this" and never
// replaces the recovery mechanism. The disaster-recovery root remains the
// user-held Recovery Code v2, exactly as before.

/// One App Attest key identifier — a Secure-Enclave-backed key the OS
/// manages; this app only ever holds the opaque string Apple's API returns
/// for it, never key material.
struct AppAttestKeyID: Hashable, Sendable, Codable {
    let value: String
}

/// Failure modes for the local App Attest calls. Every case is a **fail
/// closed** signal — none of them are ever treated as "proceed anyway".
enum AppAttestError: Error, Equatable, Sendable {
    /// This device/build cannot use App Attest at all (simulator, no Secure
    /// Enclave, or the entitlement/capability is not configured for this
    /// signing setup). Not a bug — a normal, expected posture until a paid
    /// Apple Developer Program membership + the App Attest capability exist
    /// (the same external prerequisite already tracked for CloudKit).
    case unsupported
    case keyGenerationFailed
    case attestationFailed
    case assertionFailed
}

/// Provider-neutral seam over Apple's App Attest — deliberately not
/// `DCAppAttestService` directly, so (a) the whole authorization flow is
/// testable without Apple's servers or a real device, and (b) a future
/// non-Apple attestation mechanism could conform without touching any
/// caller. `DeviceAppAttestProvider` (real, `DCAppAttestService`-backed) and
/// `FakeAppAttestProvider` (`#if DEBUG`, no Apple server contact) are the two
/// conformers.
protocol AppAttestProviding: Sendable {
    /// Whether this device/build can even attempt App Attest right now.
    /// Checked before every other call; a `false` here must short-circuit to
    /// `.unsupported`, never a silent skip of the attestation step.
    func isSupported() async -> Bool
    /// Generates a new Secure-Enclave-backed attestation key and returns its
    /// (opaque, non-secret) identifier. Called once per app install.
    func generateKey() async throws -> AppAttestKeyID
    /// One-time attestation of a freshly generated key, over a server
    /// challenge hash. Proves the key was generated by a genuine attestation
    /// environment. `clientDataHash` is `SHA256(serverChallenge)`.
    func attestKey(_ keyID: AppAttestKeyID, clientDataHash: Data) async throws -> Data
    /// A per-request assertion (a signature over `clientDataHash`, plus a
    /// monotonic counter) for an already-attested key. Cheap; called on
    /// every subsequent authorization request.
    func generateAssertion(_ keyID: AppAttestKeyID, clientDataHash: Data) async throws -> Data
}

/// A scoped, short-lived backup-authorization session — what `/adopt/confirm`
/// (or an ordinary attested `/presign`) returns after every check passes.
/// Bound to exactly one `ownerTag`; `WorkerBackupCredentialProvider` uses
/// `token` as its bearer credential for subsequent `/presign` calls. This is
/// **not** a long-lived account credential — it expires in minutes, exactly
/// like a `PresignedBackupRequest` grant.
struct BackupAuthorizationSession: Sendable, Equatable {
    var token: String
    var ownerTag: String
    var expiresAt: Date
    var isExpired: Bool { Date() >= expiresAt }

    /// The `Authorization: Bearer <this>` value the backup Worker's
    /// `/presign` (and `/delete-all`) accept for this session — the `sess:`
    /// prefix is how the Worker tells an adoption-issued session apart from
    /// the (dev-only / future-JWKS) identity-token bearer forms it already
    /// recognizes. What a `BackupCredentialProviding`'s `identityToken`
    /// closure should resolve to once a session from `adopt(...)` exists.
    var bearerToken: String { "sess:" + token }
}

enum BackupOwnershipError: Error, Equatable, Sendable {
    case attestationUnsupported
    case attestationFailed
    case assertionFailed
    case challengeExpired
    case challengeReplayed
    /// The App-Attest-verified caller and the Recovery-Code-v2-derived
    /// ownership signature do not agree on which `ownerTag` is being
    /// claimed, or the ownership signature does not verify against the
    /// namespace's registered ownership public key.
    case proofInvalid
    /// A well-formed proof for a `ownerTag` that belongs to (or was
    /// registered by) a different owner.
    case ownerMismatch
    case network
    case notConfigured

    var code: String {
        switch self {
        case .attestationUnsupported: return "attestation-unsupported"
        case .attestationFailed: return "attestation-failed"
        case .assertionFailed: return "assertion-failed"
        case .challengeExpired: return "challenge-expired"
        case .challengeReplayed: return "challenge-replayed"
        case .proofInvalid: return "proof-invalid"
        case .ownerMismatch: return "owner-mismatch"
        case .network: return "network"
        case .notConfigured: return "not-configured"
        }
    }
}

/// Client-side seam for the App-Attest + Recovery-Code-v2 ownership-adoption
/// flow against the backup Worker. `WorkerOwnershipAdoptionClient` is the
/// real (HTTP) conformer — **instantiated nowhere in a shipping build**,
/// exactly like `WorkerBackupCredentialProvider`; R2 stays dormant in V1.
protocol BackupOwnershipAdopting: Sendable {
    /// First-time registration, run on the device that **already owns**
    /// `ownerTag` (immediately after "Create Recovery Code" succeeds) —
    /// publishes the ownership *public* key so a future device can later
    /// prove it holds the matching recovery secret. Never sends the raw
    /// code, the raw recovery key, or the private ownership key.
    func registerOwnershipKey(ownerTag: String, recoveryKey: PersonalAIRecoveryKey) async throws
    /// New-device / total-loss path: prove App Attest legitimacy **and**
    /// Recovery-Code-v2 ownership of `ownerTag`, and receive a scoped,
    /// short-lived session usable for subsequent backup operations.
    func adopt(ownerTag: String, recoveryKey: PersonalAIRecoveryKey) async throws -> BackupAuthorizationSession

    // MARK: - Stage B: Sign in with Apple convenience branch
    //
    // Independent, optional SECOND door into the SAME `ownerTag` namespace
    // `adopt(ownerTag:recoveryKey:)` already opens — never a replacement for
    // it, and never sufficient on its own without also passing the SAME
    // App-Attest gate that branch requires. See the architecture review's
    // Section 5 trust split and `adopt.ts`'s server-side OR-gate
    // (pre-membership-apple-identity checkpoint), which this pair of
    // methods is the iOS-side counterpart to.

    /// Step 1 of 2. Fetches a fresh, single-use adoption challenge for
    /// `ownerTag` — the SAME challenge shape `adopt(ownerTag:recoveryKey:)`
    /// uses internally, returned here (base64) so the caller can pass it as
    /// BOTH the Sign-in-with-Apple request's nonce (so the resulting
    /// identity token's `nonce` claim matches) AND, unchanged, as
    /// `adoptWithAppleIdentity`'s `challenge` argument — the same value,
    /// used exactly once, end to end.
    func beginAppleIdentityAdoption(ownerTag: String) async throws -> String

    /// Step 2 of 2. Completes adoption using a verified Sign-in-with-Apple
    /// `identityToken` (from `AppleIdentityAuthenticating.requestSignIn`)
    /// as the ownership proof, paired with an App-Attest proof this method
    /// generates internally exactly like `adopt(ownerTag:recoveryKey:)`
    /// does. `challenge` MUST be the exact, unmodified value
    /// `beginAppleIdentityAdoption` returned for this same attempt.
    func adoptWithAppleIdentity(ownerTag: String, challenge: String, identityToken: String) async throws -> BackupAuthorizationSession
}

enum BackupCredentialError: Error, Equatable, Sendable {
    case notConfigured
    case unauthorized
    case keyOutsideOwnerScope
    case network
    /// The authorizer returned a grant that is already past its expiry.
    case expired
    /// The authorizer rejected the request as a replay (nonce / grant reused).
    case replayed
    /// A production provider returned a grant with **no `scope`** — the
    /// client cannot verify what it permits, so it is refused.
    case scopeMissing
    /// The authoritative (server-derived) grant scope disagrees with the
    /// request: a different owner than the caller is authenticated as, a
    /// different operation, or a different object key. The grant is not the
    /// authority the caller asked for, so it is refused.
    case scopeMismatch

    var code: String {
        switch self {
        case .notConfigured: return "not-configured"
        case .unauthorized: return "unauthorized"
        case .keyOutsideOwnerScope: return "scope"
        case .network: return "network"
        case .expired: return "expired"
        case .replayed: return "replayed"
        case .scopeMissing: return "scope-missing"
        case .scopeMismatch: return "scope-mismatch"
        }
    }
}
