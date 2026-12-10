import Foundation
import CryptoKit
#if canImport(DeviceCheck)
import DeviceCheck
#endif

/// **Production default.** No backup credential service (Worker) is deployed,
/// so no operation can be authorised. `isConfigured == false`; every
/// `presign` throws. This is what `PersonalAIContainer.live` uses today.
struct NotConfiguredBackupCredentialProvider: BackupCredentialProviding {
    var isConfigured: Bool { false }
    func presign(_ operation: BackupObjectOperation, key: String, ownerTag: String) async throws -> PresignedBackupRequest {
        throw BackupCredentialError.notConfigured
    }
}

/// Fetches a short-lived, single-operation, `ownerTag`-scoped pre-signed URL
/// from an **authenticated Cloudflare Worker**. The app sends its identity
/// token (Sign in with Apple / EvenAI account); the Worker verifies it, then
/// signs an R2 URL limited to `PUT|GET|DELETE|HEAD|LIST` on one key under
/// `<ownerTag>/…`. **The R2 access key never leaves the Worker; the app never
/// holds it.**
///
/// ## The grant scope is server-authoritative
///
/// This provider is constructed bound to the Personal AI user id it is
/// **authenticated as** (`authenticatedOwnerTag`), wired by the DI container
/// from the *same* signed-in session as `identityToken`. On every `presign`:
///
/// 1. The caller-supplied `ownerTag` argument is treated as *intent only* — it
///    is honoured solely when it equals `authenticatedOwnerTag`. The client
///    never signs for an owner on the caller's say-so.
/// 2. The Worker **must** return the `scope` it authoritatively granted
///    (derived server-side from the verified identity, never from our request
///    body). A response with no scope is refused (`scopeMissing`) — the client
///    does not manufacture authority the server did not confer.
/// 3. That server scope's `ownerTag` must be the identity we are authenticated
///    as, or the grant is refused (`scopeMismatch`).
/// 4. The returned `PresignedBackupRequest.scope` is the **server's** scope
///    verbatim — so the downstream `BackupAuthorizationClient.covers(...)`
///    check compares the authoritative grant against caller intent (operation
///    + key), instead of comparing the request to a copy of itself.
///
/// Compiled, **not instantiated by any shipping build** — there is no Worker
/// URL and no identity-token provider configured. Wiring it is a later,
/// separately-approved step (see PHASE2_R2_INDEPENDENT_BACKUP.md →
/// "REQUIRED MANUAL CLOUDFLARE SETUP FOR LATER").
struct WorkerBackupCredentialProvider: BackupCredentialProviding {

    /// The Worker's presign endpoint, e.g. `https://backup.evenai.workers.dev/presign`.
    let endpoint: URL
    /// The salted owner tag of the Personal AI user this provider is
    /// **authenticated as** — derived from `authenticatedUserID` at
    /// construction, never from a per-call argument. Every grant this provider
    /// hands back is bound to this tag.
    let authenticatedOwnerTag: String
    /// Returns a fresh identity token (short-lived) to prove who is asking.
    /// Must resolve to the same authenticated session as `authenticatedUserID`.
    let identityToken: @Sendable () async throws -> String
    let session: URLSession

    init(
        endpoint: URL,
        authenticatedUserID: String,
        identityToken: @escaping @Sendable () async throws -> String,
        session: URLSession = .shared
    ) {
        self.endpoint = endpoint
        self.authenticatedOwnerTag = BackupOwnerTag.tag(authenticatedUserID)
        self.identityToken = identityToken
        self.session = session
    }

    var isConfigured: Bool { true }

    private struct PresignRequestBody: Encodable {
        var operation: String
        var key: String
        var ownerTag: String
        /// A fresh single-use token per request. The Worker's replay dedupe
        /// keys on `(subject, nonce)` for a mutating operation, so a captured
        /// request body cannot be re-sent to mint another grant. Additive —
        /// an older Worker that ignores it falls back to the coarser
        /// `(subject, operation, key)` window dedupe.
        var nonce: String
    }
    private struct PresignResponseBody: Decodable {
        var url: URL
        var headers: [String: String]?
        var expiresInSeconds: Double
        /// Optional — a future Worker returns the scope it *authoritatively*
        /// granted (with the server-derived owner tag). When present it must
        /// still match what we asked for; when absent the client synthesises
        /// the scope from the request as defence-in-depth.
        var grantID: String?
        var scope: GrantScope?
        struct GrantScope: Decodable {
            var ownerTag: String
            var objectKey: String
            var operation: String
        }
    }

    func presign(_ operation: BackupObjectOperation, key: String, ownerTag: String) async throws -> PresignedBackupRequest {
        // 1. The caller-supplied `ownerTag` is *intent*, not authority. Honour
        //    it only when it is the identity we are authenticated as — never
        //    ask the Worker to sign for another owner because a caller said so.
        guard ownerTag == authenticatedOwnerTag else {
            throw BackupCredentialError.scopeMismatch
        }
        // 2. Defence in depth: never ask for a malformed key or one outside our
        //    own namespace.
        guard BackupAuthorizationScope.keyIsInOwnerNamespace(key, ownerTag: authenticatedOwnerTag) else {
            throw BackupCredentialError.keyOutsideOwnerScope
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let token = try await identityToken()
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(
            PresignRequestBody(
                operation: operation.rawValue,
                key: key,
                ownerTag: authenticatedOwnerTag,
                nonce: UUID().uuidString
            )
        )

        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch { throw BackupCredentialError.network }

        guard let http = response as? HTTPURLResponse else { throw BackupCredentialError.network }
        switch http.statusCode {
        case 200: break
        case 401, 403: throw BackupCredentialError.unauthorized
        case 409: throw BackupCredentialError.replayed
        default: throw BackupCredentialError.network
        }

        guard let body = try? JSONDecoder().decode(PresignResponseBody.self, from: data) else {
            throw BackupCredentialError.network
        }

        // 3. The Worker MUST return the scope it authoritatively granted,
        //    derived server-side from the verified identity. No scope → the
        //    grant is unbound → refuse it (never synthesise one from our own
        //    request — that would make the downstream `covers` check a no-op).
        guard let serverScope = body.scope,
              let serverOperation = BackupObjectOperation(rawValue: serverScope.operation) else {
            throw BackupCredentialError.scopeMissing
        }

        // 4. The server-derived owner tag is the authority. It must be the
        //    identity we are authenticated as — a Worker that derived a
        //    different tag means our identity token and our owner identity
        //    disagree, and we must not use the grant.
        guard serverScope.ownerTag == authenticatedOwnerTag else {
            throw BackupCredentialError.scopeMismatch
        }

        // 5. Carry the SERVER's scope through verbatim (operation + key as the
        //    Worker granted them). `BackupAuthorizationClient.covers(operation,
        //    key, ownerTag)` then compares this authoritative grant against
        //    caller intent — a real check, because the two sides now come from
        //    independent sources (the HTTP response vs. the call arguments).
        let scope = BackupAuthorizationScope(
            ownerTag: serverScope.ownerTag,
            objectKey: serverScope.objectKey,
            operation: serverOperation
        )

        return PresignedBackupRequest(
            url: body.url,
            headers: body.headers ?? [:],
            expiresAt: Date().addingTimeInterval(body.expiresInSeconds),
            grantID: body.grantID ?? UUID().uuidString,
            scope: scope
        )
    }
}

// MARK: - App Attest — real (Apple DeviceCheck)

/// Real `AppAttestProviding` — thin wrapper over `DCAppAttestService`.
/// Compiled unconditionally; behaves correctly wherever it runs:
///
/// - **Simulator, or a device/signing setup without the App Attest
///   capability** (this project's current free "Personal Team" signing has
///   no entitlements file and no App ID capability configured — the same
///   external prerequisite already tracked for CloudKit): `isSupported()`
///   returns `false`, and every other call throws `.unsupported` rather than
///   attempting a real Apple-server round trip.
/// - **A real device with the capability configured** (a future, separately
///   approved step — see the Stage-1 audit report): works for real.
///
/// **Not instantiated by `PersonalAIContainer.live` today** — R2 stays fully
/// dormant regardless of this type's presence. Holds no key material; every
/// key this wraps is Secure-Enclave-resident and managed entirely by the OS.
struct DeviceAppAttestProvider: AppAttestProviding {
    #if canImport(DeviceCheck)
    // `DCAppAttestService` is a reference-type Apple singleton, not marked
    // `Sendable` by its SDK annotation even though `.shared` is safe to use
    // concurrently (Apple's own documented usage pattern). `nonisolated(unsafe)`
    // here only asserts that; it stores no app-held mutable state of its own.
    private nonisolated(unsafe) let service: DCAppAttestService
    init(service: DCAppAttestService = .shared) {
        self.service = service
    }

    func isSupported() async -> Bool {
        service.isSupported
    }

    func generateKey() async throws -> AppAttestKeyID {
        guard service.isSupported else { throw AppAttestError.unsupported }
        do {
            let keyID = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                service.generateKey { keyID, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let keyID { continuation.resume(returning: keyID) }
                    else { continuation.resume(throwing: AppAttestError.keyGenerationFailed) }
                }
            }
            return AppAttestKeyID(value: keyID)
        } catch {
            throw AppAttestError.keyGenerationFailed
        }
    }

    func attestKey(_ keyID: AppAttestKeyID, clientDataHash: Data) async throws -> Data {
        guard service.isSupported else { throw AppAttestError.unsupported }
        do {
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                service.attestKey(keyID.value, clientDataHash: clientDataHash) { attestation, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let attestation { continuation.resume(returning: attestation) }
                    else { continuation.resume(throwing: AppAttestError.attestationFailed) }
                }
            }
        } catch {
            throw AppAttestError.attestationFailed
        }
    }

    func generateAssertion(_ keyID: AppAttestKeyID, clientDataHash: Data) async throws -> Data {
        guard service.isSupported else { throw AppAttestError.unsupported }
        do {
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                service.generateAssertion(keyID.value, clientDataHash: clientDataHash) { assertion, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let assertion { continuation.resume(returning: assertion) }
                    else { continuation.resume(throwing: AppAttestError.assertionFailed) }
                }
            }
        } catch {
            throw AppAttestError.assertionFailed
        }
    }
    #else
    // A platform with no DeviceCheck framework at all (should not occur for
    // an iOS target, kept only so this type always compiles everywhere).
    init() {}
    func isSupported() async -> Bool { false }
    func generateKey() async throws -> AppAttestKeyID { throw AppAttestError.unsupported }
    func attestKey(_ keyID: AppAttestKeyID, clientDataHash: Data) async throws -> Data { throw AppAttestError.unsupported }
    func generateAssertion(_ keyID: AppAttestKeyID, clientDataHash: Data) async throws -> Data { throw AppAttestError.unsupported }
    #endif
}

#if DEBUG
/// Test/dev double for `AppAttestProviding` — **no Apple server contact, no
/// Secure Enclave.** Deliberately **asymmetric**, mirroring the actual shape
/// of real App Attest (a per-key certificate the server checks once at
/// `attestKey`, then cheap per-request signature checks at
/// `generateAssertion` — never a value the server could itself forge or that
/// requires the server to hold a matching secret):
///
/// - `generateKey()` mints an in-memory Ed25519 keypair (standing in for a
///   Secure-Enclave key) and an opaque id for it.
/// - `attestKey(_:clientDataHash:)` returns `"FAKE-ATTEST-V1" ‖ publicKey(32) ‖
///   signature(64)` — the "attestation object" a dev-mode Worker verifier
///   parses to learn this key's public key and confirm it really signed
///   `clientDataHash`, exactly the once.
/// - `generateAssertion(_:clientDataHash:)` returns
///   `"FAKE-ASSERT-V1" ‖ signature(64)` — cheap, using the same keypair the
///   server already trusts from the attestation step.
///
/// This lets every authorization rule that depends on App Attest succeeding
/// or failing be exercised in tests with real signature verification on both
/// sides, no shared secret ever crossing the boundary. `#if DEBUG` only,
/// matching `PersonalAIRemoteDevFlag`'s existing dev-only pattern — does not
/// exist in a Release binary.
final class FakeAppAttestProvider: AppAttestProviding, @unchecked Sendable {
    static let attestationTag = Data("FAKE-ATTEST-V1".utf8)
    static let assertionTag = Data("FAKE-ASSERT-V1".utf8)

    private let lock = NSLock()
    private var keys: [AppAttestKeyID: Curve25519.Signing.PrivateKey] = [:]

    var supported = true
    var failGeneration = false
    var failAttestation = false
    var failAssertion = false

    func isSupported() async -> Bool { supported }

    func generateKey() async throws -> AppAttestKeyID {
        guard supported else { throw AppAttestError.unsupported }
        guard !failGeneration else { throw AppAttestError.keyGenerationFailed }
        let id = AppAttestKeyID(value: "fake-\(UUID().uuidString)")
        store(Curve25519.Signing.PrivateKey(), for: id)
        return id
    }

    func attestKey(_ keyID: AppAttestKeyID, clientDataHash: Data) async throws -> Data {
        guard supported else { throw AppAttestError.unsupported }
        guard !failAttestation else { throw AppAttestError.attestationFailed }
        guard let key = storedKey(for: keyID), let signature = try? key.signature(for: clientDataHash) else {
            throw AppAttestError.attestationFailed
        }
        return Self.attestationTag + key.publicKey.rawRepresentation + signature
    }

    func generateAssertion(_ keyID: AppAttestKeyID, clientDataHash: Data) async throws -> Data {
        guard supported else { throw AppAttestError.unsupported }
        guard !failAssertion else { throw AppAttestError.assertionFailed }
        guard let key = storedKey(for: keyID), let signature = try? key.signature(for: clientDataHash) else {
            throw AppAttestError.assertionFailed
        }
        return Self.assertionTag + signature
    }

    private func storedKey(for keyID: AppAttestKeyID) -> Curve25519.Signing.PrivateKey? {
        lock.lock(); defer { lock.unlock() }
        return keys[keyID]
    }

    private func store(_ key: Curve25519.Signing.PrivateKey, for keyID: AppAttestKeyID) {
        lock.lock(); defer { lock.unlock() }
        keys[keyID] = key
    }
}
#endif
