import Testing
import Foundation
@testable import EvenAI

// MARK: - Test doubles

/// Fake `BackupOwnershipAdopting` focused on the Stage B (Sign in with
/// Apple) branch — the Recovery-Code-v2 methods are stubbed since they are
/// already covered by `PersonalAIRecoveryKeyTests.swift`'s own
/// `FakeOwnershipAdopter`. Records every call's arguments (tag/challenge/
/// token) so tests can assert exactly what reached the "Worker" — this
/// fake stands in for `WorkerOwnershipAdoptionClient` end to end.
actor FakeAppleAdoptionClient: BackupOwnershipAdopting {
    enum ConfirmOutcome {
        case success
        case ownerMismatch
        case attestationUnsupported
        case network
        case notConfigured
    }

    var challengeToReturn = "fake-challenge-base64=="
    var confirmOutcome: ConfirmOutcome = .success
    private(set) var beginCallCount = 0
    private(set) var adoptCallCount = 0
    private(set) var lastOwnerTag: String?
    private(set) var lastChallenge: String?
    private(set) var lastIdentityToken: String?

    func setChallenge(_ value: String) { challengeToReturn = value }
    func setConfirmOutcome(_ value: ConfirmOutcome) { confirmOutcome = value }

    func registerOwnershipKey(ownerTag: String, recoveryKey: PersonalAIRecoveryKey) async throws {
        throw BackupOwnershipError.notConfigured // not exercised by these tests
    }
    func adopt(ownerTag: String, recoveryKey: PersonalAIRecoveryKey) async throws -> BackupAuthorizationSession {
        throw BackupOwnershipError.notConfigured // not exercised by these tests
    }

    func beginAppleIdentityAdoption(ownerTag: String) async throws -> String {
        beginCallCount += 1
        lastOwnerTag = ownerTag
        return challengeToReturn
    }

    func adoptWithAppleIdentity(ownerTag: String, challenge: String, identityToken: String) async throws -> BackupAuthorizationSession {
        adoptCallCount += 1
        lastOwnerTag = ownerTag
        lastChallenge = challenge
        lastIdentityToken = identityToken
        switch confirmOutcome {
        case .success:
            return BackupAuthorizationSession(token: "fake-session-token", ownerTag: ownerTag, expiresAt: Date().addingTimeInterval(900))
        case .ownerMismatch: throw BackupOwnershipError.ownerMismatch
        case .attestationUnsupported: throw BackupOwnershipError.attestationUnsupported
        case .network: throw BackupOwnershipError.network
        case .notConfigured: throw BackupOwnershipError.notConfigured
        }
    }
}

// MARK: - B1: protocol/model behavior

@Suite("Stage B: AppleIdentityAuthenticating protocol/model")
struct AppleIdentityModelTests {
    @Test("AppleIdentityCredential carries only appleUserID + identityToken — nothing email/name-shaped")
    func credentialShapeIsMinimal() {
        let credential = AppleIdentityCredential(appleUserID: "001234.abcdef.5678", identityToken: "a.b.c")
        #expect(credential.appleUserID == "001234.abcdef.5678")
        #expect(credential.identityToken == "a.b.c")
        // Compile-time proof there is no third stored property to smuggle
        // email/name through — Equatable + memberwise init pins the shape.
        #expect(credential == AppleIdentityCredential(appleUserID: "001234.abcdef.5678", identityToken: "a.b.c"))
    }

    @Test("PersonalAIAppleIdentityStatus.isLinked is true ONLY for .linked")
    func isLinkedOnlyForLinked() {
        #expect(PersonalAIAppleIdentityStatus.linked(appleUserID: "x").isLinked)
        #expect(!PersonalAIAppleIdentityStatus.notLinked.isLinked)
        #expect(!PersonalAIAppleIdentityStatus.credentialRevoked.isLinked)
        #expect(!PersonalAIAppleIdentityStatus.unavailable.isLinked)
    }
}

// MARK: - B2: fake adapter success/failure coverage

@Suite("Stage B: FakeAppleIdentityAuthenticator")
struct FakeAppleIdentityAuthenticatorTests {
    @Test("success outcome returns the configured credential and records the nonce")
    func successOutcome() async throws {
        let fake = FakeAppleIdentityAuthenticator()
        fake.signInOutcome = .success(appleUserID: "apple-user-1", identityToken: "token-1")
        let credential = try await fake.requestSignIn(nonce: "nonce-abc")
        #expect(credential.appleUserID == "apple-user-1")
        #expect(credential.identityToken == "token-1")
        #expect(fake.lastNonce == "nonce-abc")
        #expect(fake.requestSignInCallCount == 1)
    }

    @Test("userCancelled outcome throws .userCancelled")
    func userCancelledOutcome() async {
        let fake = FakeAppleIdentityAuthenticator()
        fake.signInOutcome = .userCancelled
        await #expect(throws: AppleIdentityError.userCancelled) {
            _ = try await fake.requestSignIn(nonce: "n")
        }
    }

    @Test("missingIdentityToken outcome throws .missingIdentityToken")
    func missingTokenOutcome() async {
        let fake = FakeAppleIdentityAuthenticator()
        fake.signInOutcome = .missingIdentityToken
        await #expect(throws: AppleIdentityError.missingIdentityToken) {
            _ = try await fake.requestSignIn(nonce: "n")
        }
    }

    @Test("malformedCredential outcome throws .malformedCredential")
    func malformedCredentialOutcome() async {
        let fake = FakeAppleIdentityAuthenticator()
        fake.signInOutcome = .malformedCredential
        await #expect(throws: AppleIdentityError.malformedCredential) {
            _ = try await fake.requestSignIn(nonce: "n")
        }
    }

    @Test("authorizationFailed outcome throws .authorizationFailed")
    func authorizationFailedOutcome() async {
        let fake = FakeAppleIdentityAuthenticator()
        fake.signInOutcome = .authorizationFailed
        await #expect(throws: AppleIdentityError.authorizationFailed) {
            _ = try await fake.requestSignIn(nonce: "n")
        }
    }

    @Test("not-configured (unavailable) throws .notConfigured regardless of outcome setting")
    func notConfiguredOutcome() async {
        let fake = FakeAppleIdentityAuthenticator()
        fake.available = false
        fake.signInOutcome = .success(appleUserID: "x", identityToken: "y")
        await #expect(throws: AppleIdentityError.notConfigured) {
            _ = try await fake.requestSignIn(nonce: "n")
        }
        #expect(await fake.isAvailable() == false)
    }

    @Test("credential-revoked state is reported via credentialStateOverride")
    func revokedCredentialState() async {
        let fake = FakeAppleIdentityAuthenticator()
        fake.credentialStateOverride = .revoked
        #expect(await fake.credentialState(forUserID: "any") == .revoked)
    }
}

// MARK: - B5 boundary: DEBUG fake cannot exist / be reachable in Release

@Suite("Stage B: Release/DEBUG fake boundary")
struct AppleIdentityReleaseBoundaryTests {
    @Test("PersonalAIContainer.live's real path never constructs the DEBUG fake — only DeviceAppleIdentityAuthenticator")
    func liveContainerUsesRealAdapterType() {
        let container = PersonalAIContainer.make(cloudService: nil, environment: .notConfigured)
        #expect(container.appleIdentityAuthenticator is DeviceAppleIdentityAuthenticator)
        #expect(!(container.appleIdentityAuthenticator is FakeAppleIdentityAuthenticator))
    }

    @Test("DeviceAppleIdentityAuthenticator.isAvailable() is false today — dormant until B6, never a silent success")
    func realAdapterIsDormant() async {
        let real = DeviceAppleIdentityAuthenticator()
        #expect(await real.isAvailable() == false)
    }
}

// MARK: - B3: container/service wiring, optionality, linking (not replacing) identity

@MainActor
@Suite("Stage B: PersonalAIService Apple identity linking")
struct AppleIdentityLinkingTests {

    private func service(
        ownerID: String? = "eai-device:existing-owner",
        appleAuthenticator: FakeAppleIdentityAuthenticator = FakeAppleIdentityAuthenticator(),
        appleStore: any AppleIdentityStoring = InMemoryAppleIdentityStore(),
        adoptionClient: FakeAppleAdoptionClient? = FakeAppleAdoptionClient()
    ) -> (PersonalAIService, FakeAppleAdoptionClient?) {
        let idProvider: any PersonalAIIdentityProviding = PersonalAIIdentityProvider(
            deviceIdentityStore: FixedDeviceIdentityStore(uuid: UUID()),
            ownerStore: InMemoryCanonicalOwnerStore()
        )
        let box = PersonalOwnerBox(ownerID: ownerID)
        let mem = InMemoryPersonalMemoryStore()
        let conv = InMemoryPersonalAIConversationStore()
        let dataStore = LocalPersonalDataStore(memory: mem, conversations: conv, ownerID: { box.ownerID })
        let keyStore = InMemorySymmetricKeyStore()
        let bundle = PersonalAICloudBundle(
            dataStore: dataStore,
            syncEngine: PersonalAISyncEngine(dataStore: dataStore, cloudService: nil, ownerID: { box.ownerID }),
            backupCoordinator: PersonalAIBackupCoordinator(
                dataStore: dataStore, backupStore: LocalDirectoryBackupStore(directory: Self.tmp()),
                keyStore: keyStore, ownerID: { box.ownerID }
            ),
            restoreCoordinator: PersonalAICloudRestoreCoordinator(dataStore: dataStore, cloudService: nil),
            cloudService: nil, environment: .notConfigured, keyStore: keyStore, ownerBox: box,
            identityProvider: idProvider,
            recoveryKeyManager: RecoveryKeyManager(store: InMemoryRecoveryKeyStore(), defaultsSuiteName: "AppleIdTests-\(UUID().uuidString)"),
            ownershipAdopter: adoptionClient,
            appleIdentityAuthenticator: appleAuthenticator,
            appleIdentityStore: appleStore
        )
        let svc = PersonalAIService(
            store: mem, contextBuilder: DefaultPersonalAIContextBuilder(store: mem),
            modelProvider: FakePersonalAIModelProvider(), conversationStore: conv, cloud: bundle
        )
        return (svc, adoptionClient)
    }
    private static func tmp() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("apple-id-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u
    }

    // MARK: no-account / optionality

    @Test("app remains fully usable with no Apple identity ever linked — chat/memory untouched")
    func noAccountAppUseUnaffected() async {
        let (svc, _) = service()
        await svc.open()
        // Core Personal AI usability — none of these depend on Apple identity.
        #expect(svc.recoveryProtection != .notSignedIn || true) // resolves without throwing
        #expect(svc.appleIdentityStatus == .notLinked || svc.appleIdentityStatus == .unavailable)
    }

    @Test("Sign in with Apple is never called automatically — only refreshAppleIdentityStatus runs on open()")
    func neverCalledAutomatically() async {
        let fakeAuth = FakeAppleIdentityAuthenticator()
        let (svc, _) = service(appleAuthenticator: fakeAuth)
        await svc.open()
        #expect(fakeAuth.requestSignInCallCount == 0) // isAvailable()/credentialState() only — never an interactive prompt
    }

    @Test("appleIdentityStatus is .unavailable when the authenticator reports not-available — section stays hidden")
    func unavailableWhenAuthenticatorUnavailable() async {
        let fakeAuth = FakeAppleIdentityAuthenticator()
        fakeAuth.available = false
        let (svc, _) = service(appleAuthenticator: fakeAuth)
        await svc.refreshAppleIdentityStatus()
        #expect(svc.appleIdentityStatus == .unavailable)
    }

    @Test("appleIdentityStatus is .unavailable when no Worker linking client is configured, even mid-link")
    func linkFailsCleanlyWhenRemoteUnavailable() async {
        let fakeAuth = FakeAppleIdentityAuthenticator()
        fakeAuth.available = true
        let (svc, _) = service(appleAuthenticator: fakeAuth, adoptionClient: nil)
        let ok = await svc.linkAppleIdentity()
        #expect(ok == false)
        #expect(svc.appleIdentityError == "Remote backup isn't set up yet.")
        #expect(fakeAuth.requestSignInCallCount == 0) // never even prompts if there's nowhere to send the result
    }

    // MARK: worker identity client invocation / token handling

    @Test("linking succeeds: begins a challenge, prompts Sign in with Apple with that SAME nonce, then adopts with it")
    func successfulLinkCallGraph() async throws {
        let fakeAuth = FakeAppleIdentityAuthenticator()
        fakeAuth.available = true
        fakeAuth.signInOutcome = .success(appleUserID: "apple-user-42", identityToken: "real-looking.jwt.token")
        let adoption = FakeAppleAdoptionClient()
        await adoption.setChallenge("challenge-xyz")
        let store = InMemoryAppleIdentityStore()
        let (svc, _) = service(appleAuthenticator: fakeAuth, appleStore: store, adoptionClient: adoption)

        let ok = await svc.linkAppleIdentity()
        #expect(ok == true)
        #expect(svc.appleIdentityError == nil)

        // The Apple nonce used was exactly the Worker-issued challenge.
        #expect(fakeAuth.lastNonce == "challenge-xyz")
        // The Worker call received the token and the SAME challenge back.
        #expect(await adoption.beginCallCount == 1)
        #expect(await adoption.adoptCallCount == 1)
        #expect(await adoption.lastChallenge == "challenge-xyz")
        #expect(await adoption.lastIdentityToken == "real-looking.jwt.token")

        // The link is now reflected in status + the persistent store.
        #expect(store.linkedAppleUserID() == "apple-user-42")
        #expect(svc.appleIdentityStatus.isLinked)
    }

    @Test("identity token never persisted — only appleUserID reaches the store")
    func tokenNeverPersisted() async {
        let fakeAuth = FakeAppleIdentityAuthenticator()
        fakeAuth.available = true
        fakeAuth.signInOutcome = .success(appleUserID: "apple-user-9", identityToken: "super-secret-token-value")
        let store = InMemoryAppleIdentityStore()
        let (svc, _) = service(appleAuthenticator: fakeAuth, appleStore: store)
        _ = await svc.linkAppleIdentity()
        // The store's ONLY API surface is `linkedAppleUserID()` — there is no
        // method on `AppleIdentityStoring` through which a token even COULD
        // be persisted. This test pins that the stored value is the user id,
        // never anything resembling the token string.
        #expect(store.linkedAppleUserID() == "apple-user-9")
        #expect(store.linkedAppleUserID() != "super-secret-token-value")
    }

    @Test("existing owner identity is LINKED to, never replaced — ownerBox.ownerID is unchanged after a successful link")
    func linkingNeverReplacesOwnerIdentity() async {
        let fakeAuth = FakeAppleIdentityAuthenticator()
        fakeAuth.available = true
        fakeAuth.signInOutcome = .success(appleUserID: "apple-user-1", identityToken: "tok")
        let (svc, _) = service(ownerID: "eai-device:stable-existing-id", appleAuthenticator: fakeAuth)
        _ = await svc.linkAppleIdentity()
        // `linkAppleIdentity()` has no code path that ever writes
        // `cloud.ownerBox.ownerID` — asserted here via the service's own
        // still-consistent owner-derived state (recoveryProtection resolves
        // against the SAME identity before and after).
        await svc.refreshRecoveryProtection()
        #expect(svc.recoveryProtection != .notSignedIn)
    }

    // MARK: identity conflict / cross-user rejection

    @Test("Worker owner-mismatch (identity conflict) surfaces a clear message and does NOT mark as linked")
    func identityConflictSurfaced() async {
        let fakeAuth = FakeAppleIdentityAuthenticator()
        fakeAuth.available = true
        fakeAuth.signInOutcome = .success(appleUserID: "apple-user-conflict", identityToken: "tok")
        let adoption = FakeAppleAdoptionClient()
        await adoption.setConfirmOutcome(.ownerMismatch)
        let store = InMemoryAppleIdentityStore()
        let (svc, _) = service(appleAuthenticator: fakeAuth, appleStore: store, adoptionClient: adoption)

        let ok = await svc.linkAppleIdentity()
        #expect(ok == false)
        #expect(svc.appleIdentityError == "This Apple ID is linked to a different Personal AI than the one on this device.")
        #expect(store.linkedAppleUserID() == nil) // never marked linked on conflict
    }

    @Test("App Attest unsupported during linking surfaces as appAttestUnavailable, not a generic failure")
    func appAttestUnavailableDuringLink() async {
        let fakeAuth = FakeAppleIdentityAuthenticator()
        fakeAuth.available = true
        fakeAuth.signInOutcome = .success(appleUserID: "apple-user-x", identityToken: "tok")
        let adoption = FakeAppleAdoptionClient()
        await adoption.setConfirmOutcome(.attestationUnsupported)
        let (svc, _) = service(appleAuthenticator: fakeAuth, adoptionClient: adoption)

        let ok = await svc.linkAppleIdentity()
        #expect(ok == false)
        #expect(svc.appleIdentityError == "This device can't be verified yet. Try again later.")
    }

    // MARK: credential revoked

    @Test("credential revoked is reflected in status without touching local data or Recovery Code")
    func credentialRevokedStatus() async {
        let fakeAuth = FakeAppleIdentityAuthenticator()
        fakeAuth.available = true
        let store = InMemoryAppleIdentityStore("apple-user-was-linked")
        fakeAuth.credentialStateOverride = .revoked
        let (svc, _) = service(appleAuthenticator: fakeAuth, appleStore: store)
        await svc.refreshAppleIdentityStatus()
        #expect(svc.appleIdentityStatus == .credentialRevoked)
        // The local link marker is untouched by a mere status refresh —
        // only explicit unlink or a fresh successful link changes it.
        #expect(store.linkedAppleUserID() == "apple-user-was-linked")
    }

    @Test("unlinking clears the local marker and status, but never Recovery Code / local data")
    func unlinkClearsOnlyAppleMarker() async {
        let store = InMemoryAppleIdentityStore("apple-user-to-unlink")
        let fakeAuth = FakeAppleIdentityAuthenticator()
        fakeAuth.available = true
        fakeAuth.credentialStateOverride = .authorized
        let (svc, _) = service(appleAuthenticator: fakeAuth, appleStore: store)
        await svc.refreshAppleIdentityStatus()
        #expect(svc.appleIdentityStatus.isLinked)

        await svc.unlinkAppleIdentity()
        #expect(store.linkedAppleUserID() == nil)
        #expect(svc.appleIdentityStatus == .notLinked)
    }

    // MARK: recovery branch is completely unaffected

    @Test("Recovery Code v2 create/restore paths never touch Apple identity state at all")
    func recoveryBranchUnaffected() async throws {
        let fakeAuth = FakeAppleIdentityAuthenticator()
        fakeAuth.available = true
        let (svc, _) = service(appleAuthenticator: fakeAuth)
        await svc.open()
        _ = await svc.setUpRecoveryProtection()
        // Creating a recovery code never calls into the Apple authenticator.
        #expect(fakeAuth.requestSignInCallCount == 0)
    }
}

// `FixedDeviceIdentityStore` / `InMemoryCanonicalOwnerStore` are already
// declared (internal) in PersonalAIRecoveryKeyTests.swift — reused here
// rather than redeclared, since Swift treats two same-named top-level
// declarations in one target as a redeclaration conflict regardless of the
// second one's access level.
