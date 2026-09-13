import Foundation
import CryptoKit

/// A compile-time capability: proof that a remote-capable `R2BackupStore`
/// (one with a live credential provider + transport) is being composed **here**,
/// at the single audited production boundary.
///
/// Its initializer is `fileprivate`, so `R2ProductionBackupAdapter` — defined
/// in this file — is the only code in the entire module that can mint one.
/// `R2BackupStore.authorized(...)` requires it, so no other production code and
/// no test can build a remote-capable store by any other path. `R2BackupStore`
/// itself has a `private` initializer and its only unauthenticated form
/// (`.dormant`) reaches no network. Together this makes "you cannot get a
/// remote-capable backup store except through `R2ProductionBackupAdapter`" a
/// fact the compiler enforces, not a convention.
struct RemoteBackupCompositionAuthority {
    fileprivate init() {}
}

/// The **named production boundary** for Personal AI disaster-recovery
/// backups to Cloudflare R2. It is a *composition point only* — it holds no
/// Cloudflare SDK, no account id, no endpoint constant, no R2 access key, and
/// no identity token.
///
/// R2 is reached exclusively through the two provider-neutral seams:
/// - `BackupCredentialProviding` — a short-lived, single-operation,
///   owner-scoped grant from an authenticated authorizer (a Cloudflare
///   Worker). The R2 secret lives only in the Worker.
/// - `BackupObjectTransport` — raw HTTPS over the granted URL, no credentials
///   of its own.
///
/// Every store this factory produces routes its credential provider through
/// `BackupAuthorizationClient`, so the app can never use an expired or
/// mis-scoped grant, and never asks for a key outside its own namespace.
///
/// A shipping build can only ever hold `inert` — nothing here can reach real
/// R2 without a configured `BackupCredentialProviding` **and** a live
/// `BackupObjectTransport`, both of which are injected, never constructed
/// here.
enum R2ProductionBackupAdapter {

    /// Compose a backup store from injected auth + transport. Delegates to
    /// `R2BackupStore.authorized`, so the client-side authorization guard is
    /// always in the chain (the raw `R2BackupStore` initializer is private —
    /// there is no unguarded path). Used by a future, separately approved
    /// `PersonalAIContainer` wiring once a real Worker URL and an
    /// identity-token source exist.
    static func makeStore(
        credentials: any BackupCredentialProviding,
        transport: any BackupObjectTransport
    ) -> R2BackupStore {
        R2BackupStore.authorized(
            credentials: credentials,
            transport: transport,
            authority: RemoteBackupCompositionAuthority()
        )
    }

    /// The **only posture a shipping build has today**: no authorizer, no
    /// transport. Every operation throws `notConfigured`; the on-device
    /// backup is completely unaffected. `PersonalAIContainer.live` does not
    /// even construct this — it exists so the dormant posture is nameable and
    /// testable.
    static var inert: R2BackupStore { R2BackupStore.dormant }

    /// The object-key layout the Worker maps under the bucket — the canonical
    /// **versioned** namespace, defined once in `BackupObjectNamespace`. The
    /// client and the (future) Worker agree on it without sharing code (the
    /// Worker mirrors it in `cloudflare/backup-worker/src/scope.ts`).
    /// ```
    /// backup/v1/<ownerTag>/catalog.json                        the committed BackupHandle list
    /// backup/v1/<ownerTag>/objects/<version>-<tier>-<id>.eapb   one sealed backup each
    /// ```
    /// `<ownerTag>` is `BackupOwnerTag.tag(personalAIUserID)` — a salted
    /// SHA-256, never the id, never an email or username.
    static func objectNamespaceRoot(ownerTag: String) throws -> String {
        try BackupObjectNamespace.ownerRoot(ownerTag: ownerTag)
    }
}

/// **R2 Durability V1 — the off-device backup composition seam.**
///
/// The whole encrypted-backup pipeline (archive → seal → version → store →
/// verify → restore → validate) plus the recovery-key wrapping is wired and
/// tested. The one thing V1 does **not** include is a real Cloudflare R2
/// secondary — activating R2 requires a Cloudflare payment method, an
/// explicitly-gated action. This is the single place that secondary is added
/// later.
///
/// `configuredWorkerEndpoint` is `nil` in V1 — there is no deployed Worker,
/// no R2 bucket, and no endpoint literal anywhere in the app — so
/// `PersonalAIContainer.live` keeps its `LocalDirectoryBackupStore`. When a
/// Worker exists, `makeBackupStore` returns
/// `CompositeBackupStore(primary: LocalDirectoryBackupStore(), secondaries:
/// [R2 store])` and nothing in the coordinator, encryption, recovery flow, or
/// domain layer changes — they already speak only `BackupStore`.
///
/// Lives in Infrastructure (next to the adapter it uses), *not* in the
/// composition root or the domain layer, so the provider-neutrality guard on
/// `EvenAI/Core` and on `PersonalAIContainer.swift` stays intact.
enum PersonalAIRemoteBackupComposition {

    /// The Worker `/presign` endpoint, or `nil` when no off-device backup
    /// target is configured. **Always `nil` in V1.** A future build reads it
    /// from a build setting / remote config; never a source literal.
    static var configuredWorkerEndpoint: URL? { nil }

    /// The R2 backup secondary, or `nil` when unconfigured (V1).
    static func makeRemoteSecondary(
        ownerID: @escaping @Sendable () -> String?,
        identityToken: @escaping @Sendable () async throws -> String
    ) -> (any BackupStore)? {
        guard let endpoint = configuredWorkerEndpoint, let owner = ownerID(), !owner.isEmpty else {
            return nil
        }
        return R2ProductionBackupAdapter.makeStore(
            credentials: WorkerBackupCredentialProvider(
                endpoint: endpoint,
                authenticatedUserID: owner,
                identityToken: identityToken
            ),
            transport: URLSessionBackupObjectTransport()
        )
    }

    /// On-device primary always; R2 secondary only when configured.
    static func makeBackupStore(
        ownerID: @escaping @Sendable () -> String?,
        identityToken: @escaping @Sendable () async throws -> String = { throw BackupCredentialError.notConfigured }
    ) -> any BackupStore {
        let primary = LocalDirectoryBackupStore()
        if let secondary = makeRemoteSecondary(ownerID: ownerID, identityToken: identityToken) {
            return CompositeBackupStore(primary: primary, secondaries: [secondary])
        }
        return primary
    }

    /// The ownership-adoption client, or `nil` when unconfigured (V1 — same
    /// gate as `makeRemoteSecondary`). `nil` in every shipping build today.
    ///
    /// `identityToken` is used ONLY for `/adopt/register` (publishing the
    /// ownership key on a device that already owns the namespace under
    /// whatever identity mechanism is live) — `/adopt/confirm`, the
    /// new-device path, never needs it, which is the whole point of proving
    /// itself via App Attest + the Recovery-Code-v2 signature instead.
    /// Defaults to throwing `.notConfigured`: V1 has no real identity
    /// provider, so registration stays honestly unreachable even if a
    /// future build configures `configuredWorkerEndpoint` — never a fake
    /// "always succeeds" stand-in.
    static func makeOwnershipAdopter(
        appAttest: any AppAttestProviding,
        attestKeyStore: any AppAttestKeyStoring,
        identityToken: @escaping @Sendable () async throws -> String = { throw BackupCredentialError.notConfigured }
    ) -> (any BackupOwnershipAdopting)? {
        guard let endpoint = configuredWorkerEndpoint else { return nil }
        return WorkerOwnershipAdoptionClient(
            endpoint: endpoint, appAttest: appAttest, attestKeyStore: attestKeyStore, identityToken: identityToken
        )
    }
}

// MARK: - Ownership adoption — real (HTTP) client

/// Real `BackupOwnershipAdopting` — see `BackupOwnershipAdopting`'s own doc
/// comment for the full trust model. Talks to the backup Worker's
/// `POST /adopt/register`, `POST /adopt/challenge`, `POST /adopt/confirm`.
/// **Compiled, instantiated nowhere in a shipping build** — `configuredWorkerEndpoint`
/// is `nil` in V1, so `PersonalAIRemoteBackupComposition.makeOwnershipAdopter`
/// never returns one today.
struct WorkerOwnershipAdoptionClient: BackupOwnershipAdopting {

    /// The backup Worker's base URL (same host as the `/presign` endpoint);
    /// `/adopt/…` paths are appended to it.
    let endpoint: URL
    let appAttest: any AppAttestProviding
    /// Persists the one App Attest key this device generates, and whether it
    /// has completed one-time attestation — see `AppAttestKeyStoring`.
    let attestKeyStore: any AppAttestKeyStoring
    /// Identity token for `/adopt/register` only — see `makeOwnershipAdopter`'s
    /// doc comment. Defaults to throwing (no real identity provider in V1).
    let identityToken: @Sendable () async throws -> String
    let session: URLSession

    init(
        endpoint: URL,
        appAttest: any AppAttestProviding,
        attestKeyStore: any AppAttestKeyStoring,
        identityToken: @escaping @Sendable () async throws -> String = { throw BackupCredentialError.notConfigured },
        session: URLSession = .shared
    ) {
        self.endpoint = endpoint
        self.appAttest = appAttest
        self.attestKeyStore = attestKeyStore
        self.identityToken = identityToken
        self.session = session
    }

    // MARK: wire shapes (private — this is the ONLY place they're used)

    private struct RegisterRequestBody: Encodable {
        var ownerTag: String
        var ownershipPublicKey: String   // base64
    }
    private struct RegisterResponseBody: Decodable { var ok: Bool }

    private struct ChallengeRequestBody: Encodable { var ownerTag: String }
    private struct ChallengeResponseBody: Decodable {
        var challenge: String            // base64
        var expiresInSeconds: Double
    }

    private struct ConfirmRequestBody: Encodable {
        var ownerTag: String
        var challenge: String            // base64, echoed back verbatim
        var appAttestKeyID: String
        var appAttestAssertion: String?  // base64 — present once a key is attested
        var attestationObject: String?   // base64 — present ONLY on first-ever use of a key
        /// Recovery-Code-v2 branch — both present together, or neither.
        var ownershipPublicKey: String?  // base64
        var ownershipProof: String?      // base64
        /// Apple convenience branch (Stage B) — mutually exclusive with the
        /// pair above; see `BackupOwnershipAdopting.adoptWithAppleIdentity`.
        var appleIdentityToken: String?
        var appleNonce: String?
    }
    private struct ConfirmResponseBody: Decodable {
        var token: String
        var ownerTag: String
        var expiresInSeconds: Double
    }

    private struct WireErrorBody: Decodable { var error: WireError }
    private struct WireError: Decodable { var code: String; var message: String }

    // MARK: BackupOwnershipAdopting

    func registerOwnershipKey(ownerTag: String, recoveryKey: PersonalAIRecoveryKey) async throws {
        // Reuses whatever identity mechanism already authenticates this
        // device for `ownerTag` — never the recovery key, never App Attest
        // (registration happens on a device that already legitimately owns
        // the namespace, so there is nothing to newly "prove" here beyond
        // the identity it already has).
        let bearer: String
        do { bearer = try await identityToken() }
        catch { throw BackupOwnershipError.notConfigured }
        let publicKey = RecoveryOwnershipKey.publicKeyData(for: recoveryKey)
        let body = RegisterRequestBody(ownerTag: ownerTag, ownershipPublicKey: publicKey.base64EncodedString())
        _ = try await post(path: "adopt/register", body: body, as: RegisterResponseBody.self, bearer: bearer)
    }

    func adopt(ownerTag: String, recoveryKey: PersonalAIRecoveryKey) async throws -> BackupAuthorizationSession {
        // Fail closed BEFORE any network call — a device that cannot use
        // App Attest at all must never even fetch a challenge.
        guard await appAttest.isSupported() else { throw BackupOwnershipError.attestationUnsupported }

        let challengeResponse = try await fetchChallenge(ownerTag: ownerTag)
        guard let challenge = Data(base64Encoded: challengeResponse.challenge) else {
            throw BackupOwnershipError.proofInvalid
        }
        let proof = try await performAppAttestProof(challenge: challenge)

        // Prove Recovery-Code-v2 ownership — locally derive the
        // deterministic ownership keypair and sign the SAME challenge,
        // bound to this exact ownerTag. Neither the raw code nor the raw
        // recovery key is ever read by anything past this point.
        let ownershipPublicKey = RecoveryOwnershipKey.publicKeyData(for: recoveryKey)
        let ownershipProof = RecoveryOwnershipKey.signAdoption(challenge: challenge, ownerTag: ownerTag, recoveryKey: recoveryKey)

        let confirmBody = ConfirmRequestBody(
            ownerTag: ownerTag,
            challenge: challengeResponse.challenge,
            appAttestKeyID: proof.appAttestKeyID,
            appAttestAssertion: proof.assertionB64,
            attestationObject: proof.attestationObjectB64,
            ownershipPublicKey: ownershipPublicKey.base64EncodedString(),
            ownershipProof: ownershipProof.base64EncodedString(),
            appleIdentityToken: nil,
            appleNonce: nil
        )
        let confirmed = try await post(path: "adopt/confirm", body: confirmBody, as: ConfirmResponseBody.self, bearer: nil)
        // The Worker verified the attestation/assertion for real — only now
        // is it safe to remember this key as attested.
        if proof.needsAttestation { attestKeyStore.markAttested() }

        return BackupAuthorizationSession(
            token: confirmed.token,
            ownerTag: confirmed.ownerTag,
            expiresAt: Date().addingTimeInterval(confirmed.expiresInSeconds)
        )
    }

    // MARK: - Stage B: Sign in with Apple convenience branch

    func beginAppleIdentityAdoption(ownerTag: String) async throws -> String {
        // Fail closed BEFORE any network call or Sign-in-with-Apple prompt —
        // never make the user go through the interactive Apple sheet only
        // to fail afterward because this device cannot use App Attest at all.
        guard await appAttest.isSupported() else { throw BackupOwnershipError.attestationUnsupported }
        // Just the challenge fetch — the caller uses this SAME value as the
        // Sign-in-with-Apple request's nonce before calling
        // `adoptWithAppleIdentity` with it. No further App Attest work
        // happens yet; that runs once, in `adoptWithAppleIdentity`, so it is
        // never duplicated across the two steps.
        return try await fetchChallenge(ownerTag: ownerTag).challenge
    }

    func adoptWithAppleIdentity(ownerTag: String, challenge challengeB64: String, identityToken: String) async throws -> BackupAuthorizationSession {
        guard await appAttest.isSupported() else { throw BackupOwnershipError.attestationUnsupported }
        guard let challenge = Data(base64Encoded: challengeB64) else {
            throw BackupOwnershipError.proofInvalid
        }
        let proof = try await performAppAttestProof(challenge: challenge)

        // The Apple identity token is the ownership proof here — never the
        // recovery key, never App Attest alone. `appleNonce` is the SAME
        // challenge (base64) the caller already used as the Sign-in-with-
        // Apple nonce, so the Worker's `AppleJWTVerifier` can confirm the
        // token's own `nonce` claim matches THIS exact adoption attempt.
        let confirmBody = ConfirmRequestBody(
            ownerTag: ownerTag,
            challenge: challengeB64,
            appAttestKeyID: proof.appAttestKeyID,
            appAttestAssertion: proof.assertionB64,
            attestationObject: proof.attestationObjectB64,
            ownershipPublicKey: nil,
            ownershipProof: nil,
            appleIdentityToken: identityToken,
            appleNonce: challengeB64
        )
        let confirmed = try await post(path: "adopt/confirm", body: confirmBody, as: ConfirmResponseBody.self, bearer: nil)
        if proof.needsAttestation { attestKeyStore.markAttested() }

        return BackupAuthorizationSession(
            token: confirmed.token,
            ownerTag: confirmed.ownerTag,
            expiresAt: Date().addingTimeInterval(confirmed.expiresInSeconds)
        )
    }

    // MARK: - shared helpers (challenge fetch + App Attest proof)

    private func fetchChallenge(ownerTag: String) async throws -> ChallengeResponseBody {
        do {
            return try await post(
                path: "adopt/challenge",
                body: ChallengeRequestBody(ownerTag: ownerTag),
                as: ChallengeResponseBody.self,
                bearer: nil
            )
        } catch let e as BackupOwnershipError {
            throw e
        } catch {
            throw BackupOwnershipError.network
        }
    }

    private struct AppAttestProofResult {
        var appAttestKeyID: String
        var assertionB64: String?
        var attestationObjectB64: String?
        var needsAttestation: Bool
    }

    /// Shared by both `adopt(ownerTag:recoveryKey:)` and
    /// `adoptWithAppleIdentity(ownerTag:challenge:identityToken:)` — App
    /// Attest legitimacy is proven identically regardless of which
    /// ownership-proof branch is in use; only step 3 (the ownership proof
    /// itself) ever differs between the two.
    private func performAppAttestProof(challenge: Data) async throws -> AppAttestProofResult {
        // 1. Ensure App Attest support up front — fail closed immediately,
        //    never attempt a network round trip a device cannot complete.
        guard await appAttest.isSupported() else { throw BackupOwnershipError.attestationUnsupported }

        // 2. Ensure this device has a local App Attest key (generated once,
        //    reused for the app's lifetime — never regenerated per call).
        let keyID: AppAttestKeyID
        if let existing = attestKeyStore.currentKeyID() {
            keyID = existing
        } else {
            do {
                keyID = try await appAttest.generateKey()
            } catch {
                throw BackupOwnershipError.attestationFailed
            }
            attestKeyStore.setCurrentKeyID(keyID)
        }
        let needsAttestation = !attestKeyStore.isAttested()
        let clientDataHash = Data(SHA256.hash(data: challenge))

        // 3. Prove App Attest legitimacy — a one-time attestation if this
        //    key has never been attested, else a cheap per-request assertion.
        var attestationObjectB64: String?
        var assertionB64: String?
        do {
            if needsAttestation {
                let attestation = try await appAttest.attestKey(keyID, clientDataHash: clientDataHash)
                attestationObjectB64 = attestation.base64EncodedString()
            } else {
                let assertion = try await appAttest.generateAssertion(keyID, clientDataHash: clientDataHash)
                assertionB64 = assertion.base64EncodedString()
            }
        } catch is AppAttestError {
            throw BackupOwnershipError.attestationFailed
        }

        return AppAttestProofResult(
            appAttestKeyID: keyID.value,
            assertionB64: assertionB64,
            attestationObjectB64: attestationObjectB64,
            needsAttestation: needsAttestation
        )
    }

    // MARK: HTTP plumbing

    private func post<Body: Encodable, Response: Decodable>(
        path: String,
        body: Body,
        as: Response.Type,
        bearer: String?
    ) async throws -> Response {
        var request = URLRequest(url: endpoint.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONEncoder().encode(body)

        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch { throw BackupOwnershipError.network }

        guard let http = response as? HTTPURLResponse else { throw BackupOwnershipError.network }
        guard (200..<300).contains(http.statusCode) else {
            throw Self.error(for: http.statusCode, data: data)
        }
        guard let decoded = try? JSONDecoder().decode(Response.self, from: data) else {
            throw BackupOwnershipError.network
        }
        return decoded
    }

    private static func error(for status: Int, data: Data) -> BackupOwnershipError {
        let code = (try? JSONDecoder().decode(WireErrorBody.self, from: data))?.error.code
        switch code {
        case "attestation_unsupported": return .attestationUnsupported
        case "attestation_failed": return .attestationFailed
        case "assertion_failed": return .assertionFailed
        case "challenge_expired": return .challengeExpired
        case "challenge_replayed": return .challengeReplayed
        case "proof_invalid": return .proofInvalid
        case "owner_mismatch": return .ownerMismatch
        default: return status == 401 || status == 403 ? .proofInvalid : .network
        }
    }
}
