import Foundation

/// A thread-safe holder for the current signed-in owner id, shared by
/// reference between `PersonalAIService` (which sets it on auth changes) and
/// the sync / backup engines (which read it). Lets the `Sendable` engine
/// closures observe auth without capturing the `@MainActor` service.
final class PersonalOwnerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _ownerID: String?
    var ownerID: String? {
        get { lock.lock(); defer { lock.unlock() }; return _ownerID }
        set { lock.lock(); _ownerID = newValue; lock.unlock() }
    }
    init(ownerID: String? = nil) { _ownerID = ownerID }
}

/// Composition root for the Personal AI stack, Phase 1 + Phase 2. The one
/// place concrete implementations are chosen. Kept separate from
/// `AppContainer` so the proven AI Conversation / Chat / Auth wiring is not
/// touched.
///
/// ## Production is `.notConfigured` — deliberately
///
/// Phase 2 built and verified the cloud/sync/backup architecture against an
/// in-process simulation. **No external provider has been deployed**, so
/// `PersonalAIContainer.live` wires **no `PersonalCloudService` at all**
/// (`cloudService == nil`, `cloudEnvironment == .notConfigured`). In this
/// state:
/// - memory lives only on this device, AES-GCM encrypted;
/// - the sync engine is inert (`.skipped(.noCloudService)`);
/// - the UI says "not set up" and never claims cross-device durability;
/// - **Export** and **local Backup files** are the only ways to keep a copy
///   off-device — and both are real and work.
///
/// The `MockPersonalCloudService` simulation is reachable only via
/// `PersonalAIContainer.simulated()` — used by tests, and by a developer
/// build launched with `-EvenAISimulatedCloud`. It is never the default and
/// never ships as production behaviour.
///
/// Wiring a real backend (CloudKit / hosted API) is a Phase 3 change to
/// `cloudService` + `cloudEnvironment` here only — see
/// `PHASE2_PERSONAL_AI_CLOUD_IMPLEMENTATION.md`.
struct PersonalAIContainer: Sendable {
    let memoryStore: any PersonalMemoryStore
    let conversationStore: any PersonalAIConversationStore
    /// Photo Phase A/B — local image attachment bytes. See
    /// `PersonalAIAttachmentStoring`'s own doc comment.
    let attachmentStore: any PersonalAIAttachmentStoring
    let contextBuilder: any PersonalAIContextBuilding
    let modelProvider: any PersonalAIModelProviding
    let dataStore: LocalPersonalDataStore
    let syncEngine: PersonalAISyncEngine
    let backupCoordinator: PersonalAIBackupCoordinator
    let restoreCoordinator: PersonalAICloudRestoreCoordinator
    let cloudService: (any PersonalCloudService)?
    let cloudEnvironment: PersonalCloudEnvironment
    let keyStore: SymmetricKeyStore
    let ownerBox: PersonalOwnerBox
    /// R2 Durability V1 — resolves the canonical Personal AI owner id
    /// (device-stable Keychain identity for V1; a durable account identity if
    /// one ever exists). Recovery works with NO account and NO backend.
    let identityProvider: any PersonalAIIdentityProviding
    /// R2 Durability V1 — the device's recovery-key cache (convenience only;
    /// the user-held recovery code is the disaster-recovery root).
    let recoveryKeyStore: any RecoveryKeyStore
    /// R2 Durability V1 — owns recovery-key generation / acknowledgement /
    /// rotation. Backups are sealed `"EAPB2"` (recovery-capable) exactly when
    /// `recoveryKeyStore.current()` is non-nil.
    let recoveryKeyManager: RecoveryKeyManager
    /// R2 Durability V1 Stage 1 — App Attest + Recovery-Code-v2 ownership
    /// adoption. **Always constructed, always dormant in production** —
    /// `PersonalAIRemoteBackupComposition.configuredWorkerEndpoint` is `nil`
    /// in V1, so this is `nil` in every shipping build. Registering an
    /// ownership key (when a recovery code is created) is always best-effort
    /// and never blocks or fails local recovery-code creation.
    let ownershipAdopter: (any BackupOwnershipAdopting)?
    /// Stage B — Sign in with Apple (iOS seam). **Always constructed**, with
    /// the REAL `AuthenticationServices`-backed conformer — mirrors
    /// `DeviceAppAttestProvider`'s always-constructed-but-runtime-dormant
    /// pattern: `isAvailable()` reports `false` until the Sign in with Apple
    /// capability is configured (a later, separately-approved step). Local
    /// chat/memory/G2/translation/recovery have ZERO dependency on this —
    /// it is only ever read from the new "Memory & Cloud" Apple-identity
    /// section and `PersonalAIService.linkAppleIdentity()`.
    let appleIdentityAuthenticator: any AppleIdentityAuthenticating
    /// Persists the ONE non-secret fact Stage B needs across relaunches:
    /// which Apple user id (if any) is currently linked. Never the identity
    /// token — see `AppleIdentityStoring`'s own doc comment.
    let appleIdentityStore: any AppleIdentityStoring

    /// Production. No external cloud provider — local-only, honestly labelled.
    /// A developer build launched with `-EvenAISimulatedCloud` gets the
    /// in-process simulation instead (so the flow can be exercised on a
    /// device without ever shipping simulated persistence as real).
    static let live: PersonalAIContainer = {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-EvenAISimulatedCloud") {
            return .simulated()
        }
        #endif
        return make(cloudService: nil, environment: .notConfigured)
    }()

    /// In-process simulation. **Tests and developer builds only** — its
    /// "server" is RAM and does not survive an app relaunch. Never wired by
    /// `.live` in a shipping build.
    static func simulated() -> PersonalAIContainer {
        make(cloudService: MockPersonalCloudService(backend: InMemoryPersonalCloudBackend()),
             environment: .simulated)
    }

    /// - Parameter directory: where the on-disk stores live. `nil` (every
    ///   production call site — `.live`, `.simulated()`) resolves each
    ///   store's own default (Application Support). Exists so a test can
    ///   exercise this EXACT function — the one `.live` calls — over an
    ///   isolated temp directory, while keeping every other production
    ///   dependency real (`KeychainSymmetricKeyStore`, `DefaultPersonalAI
    ///   ContextBuilder`, the real provider tiers): PRODUCTION RUNTIME
    ///   INVESTIGATION found no existing test ever called `.make`/`.live`
    ///   at all — every Personal AI memory test hand-assembled its own
    ///   parallel `LocalPersonalMemoryStore` + `InMemorySymmetricKeyStore`
    ///   double instead, so this composition root itself had zero direct
    ///   coverage. This parameter closes that gap without changing what
    ///   `.live` builds.
    static func make(cloudService: (any PersonalCloudService)?, environment: PersonalCloudEnvironment, directory: URL? = nil) -> PersonalAIContainer {
        // Resolve a canonical owner id up front so backup/recovery always has a
        // working namespace — V1: this device's Keychain-stable identity, no
        // account and no backend required. `updateOwner(_:)` can later upgrade
        // it to a durable account identity, or a Recovery Code v2 restore can
        // replace it with the recovered identity.
        let identityProvider = PersonalAIIdentityProvider()
        let ownerBox = PersonalOwnerBox(ownerID: identityProvider.canonicalOwnerID(accountID: nil))
        let keyStore: SymmetricKeyStore = KeychainSymmetricKeyStore()
        let fileStore = EncryptedDocumentFile(keyStore: keyStore)

        let memoryStore = LocalPersonalMemoryStore(directory: directory, fileStore: fileStore)
        let conversationStore = LocalPersonalAIConversationStore(directory: directory, fileStore: fileStore)
        // Photo Phase A/B — image bytes, encrypted at rest via the same
        // `fileStore`/`keyStore` as memory and conversations. A separate
        // store (not folded into `conversationStore`) so conversation JSON
        // never carries binary payloads — see `PersonalAIAttachmentStoring`'s
        // own doc comment.
        let attachmentStore = LocalPersonalAIAttachmentStore(directory: directory, fileStore: fileStore)

        // Cross-lingual semantic retrieval — SEAM ONLY (Slice 1). The scorer
        // is `NoSemanticScorer` (`modelIdentifier == "none"`), so the builder
        // never embeds anything and retrieval stays exactly lexical. A real
        // on-device multilingual encoder drops in here as a one-line swap in
        // a later slice; the derived index is already wired and encrypted at
        // rest via the same `fileStore` as memory.
        let semanticScorer: any SemanticMemoryScoring = NoSemanticScorer()
        let embeddingIndex = EmbeddingVectorIndex(directory: directory, fileStore: fileStore)
        let dataStore = LocalPersonalDataStore(
            memory: memoryStore,
            conversations: conversationStore,
            ownerID: { ownerBox.ownerID }
        )

        // R2 Durability V1 — recovery key. The Keychain cache is a
        // convenience so day-to-day backups re-wrap without re-prompting; the
        // disaster-recovery root is the code the user saved. `AESGCMBackupEncryption`
        // reads this same store on every `seal`, so backups become `"EAPB2"`
        // (recovery-capable) the moment the user sets a recovery key up.
        let recoveryKeyStore: any RecoveryKeyStore = KeychainRecoveryKeyStore()
        let recoveryKeyManager = RecoveryKeyManager(store: recoveryKeyStore)
        let backupEncryption = AESGCMBackupEncryption(
            keyStore: keyStore,
            ownerID: { ownerBox.ownerID },
            recoveryKey: { (try? recoveryKeyStore.current()) ?? nil }
        )

        let syncEngine = PersonalAISyncEngine(
            dataStore: dataStore,
            cloudService: cloudService,
            ownerID: { ownerBox.ownerID },
            memoryEnabled: { await memoryStore.isMemoryEnabledGlobally() }
        )

        // R2 Durability V1 keeps the same on-device backup store as before
        // (`LocalDirectoryBackupStore`) — no external infra is configured.
        // The ONE change here is `encryption: backupEncryption`, which reads
        // the recovery key so backups are sealed `"EAPB2"` (recovery-capable)
        // once the user sets a recovery code up. The provider-independent R2
        // secondary is composed by `PersonalAIRemoteBackupComposition`
        // (Infrastructure) when a Worker endpoint exists — never, in V1.
        let backupCoordinator = PersonalAIBackupCoordinator(
            dataStore: dataStore,
            backupStore: LocalDirectoryBackupStore(),
            keyStore: keyStore,
            ownerID: { ownerBox.ownerID },
            encryption: backupEncryption
        )

        let restoreCoordinator = PersonalAICloudRestoreCoordinator(
            dataStore: dataStore,
            cloudService: cloudService,
            backupCoordinator: backupCoordinator
        )

        // R2 Durability V1 Stage 1 — the ownership-adoption client. Always
        // constructed (so "Create Recovery Code" can genuinely call
        // `registerOwnershipKey` the moment a real Worker endpoint and
        // identity source exist), always `nil` today: `makeOwnershipAdopter`
        // gates on `configuredWorkerEndpoint`, which is `nil` in V1. Real
        // `DeviceAppAttestProvider` / `KeychainAppAttestKeyStore` — both are
        // themselves dormant/no-ops until App Attest's external prerequisite
        // (a paid Apple Developer Program + the App Attest capability) is in
        // place; neither is touched by this pass.
        let ownershipAdopter = PersonalAIRemoteBackupComposition.makeOwnershipAdopter(
            appAttest: DeviceAppAttestProvider(),
            attestKeyStore: KeychainAppAttestKeyStore()
        )

        // Stage B — Sign in with Apple. Always the real adapter (dormant
        // until the capability exists, exactly like `DeviceAppAttestProvider`
        // above) and the real Keychain-backed link store. Never gated on
        // `configuredWorkerEndpoint` the way `ownershipAdopter` is — the
        // LOCAL authenticator's availability is a device/OS capability
        // question, independent of whether a Worker is deployed.
        let appleIdentityAuthenticator = DeviceAppleIdentityAuthenticator()
        let appleIdentityStore: any AppleIdentityStoring = KeychainAppleIdentityStore()

        return PersonalAIContainer(
            memoryStore: memoryStore,
            conversationStore: conversationStore,
            attachmentStore: attachmentStore,
            contextBuilder: DefaultPersonalAIContextBuilder(
                store: memoryStore,
                semanticScorer: semanticScorer,
                vectorIndex: embeddingIndex
            ),
            // Provider router — shipping behavior is exactly Apple
            // Foundation Models, else heuristic, UNLESS the DEBUG-only
            // `PersonalAIRemoteDevFlag` is explicitly enabled (never true
            // in Release; off by default in DEBUG too — see that type's
            // doc comment), in which case a remote OpenAI tier (via the
            // already-deployed, already end-to-end-tested proxy Worker)
            // is tried between the two. `PersonalAIProviderComposition`
            // owns the actual tier-building logic — this call site never
            // needs to change again for a future capable tier.
            modelProvider: FallbackPersonalAIModelProvider(tiers: PersonalAIProviderComposition.tiers(
                appleProvider: OnDevicePersonalAIModelProvider(),
                remoteEnabled: PersonalAIRemoteDevFlag.isEnabled,
                remoteAuth: PersonalAIRemoteDevFlag.auth,
                remoteTransport: PersonalAIRemoteDevFlag.transport,
                heuristicProvider: HeuristicPersonalAIModelProvider()
            )),
            dataStore: dataStore,
            syncEngine: syncEngine,
            backupCoordinator: backupCoordinator,
            restoreCoordinator: restoreCoordinator,
            cloudService: cloudService,
            cloudEnvironment: environment,
            keyStore: keyStore,
            ownerBox: ownerBox,
            identityProvider: identityProvider,
            recoveryKeyStore: recoveryKeyStore,
            recoveryKeyManager: recoveryKeyManager,
            ownershipAdopter: ownershipAdopter,
            appleIdentityAuthenticator: appleIdentityAuthenticator,
            appleIdentityStore: appleIdentityStore
        )
    }

    @MainActor
    func makeService() -> PersonalAIService {
        PersonalAIService(
            store: memoryStore,
            contextBuilder: contextBuilder,
            modelProvider: modelProvider,
            conversationStore: conversationStore,
            attachmentStore: attachmentStore,
            cloud: PersonalAICloudBundle(
                dataStore: dataStore,
                syncEngine: syncEngine,
                backupCoordinator: backupCoordinator,
                restoreCoordinator: restoreCoordinator,
                cloudService: cloudService,
                environment: cloudEnvironment,
                keyStore: keyStore,
                ownerBox: ownerBox,
                identityProvider: identityProvider,
                recoveryKeyManager: recoveryKeyManager,
                ownershipAdopter: ownershipAdopter,
                appleIdentityAuthenticator: appleIdentityAuthenticator,
                appleIdentityStore: appleIdentityStore
            )
        )
    }
}

/// The Phase 2 cloud dependencies handed to `PersonalAIService` as one
/// group, so its Phase 1 initializer stays unchanged for tests that don't
/// exercise the cloud. `cloudService == nil` ⇒ no external provider; local
/// backup/export/encryption still work.
struct PersonalAICloudBundle: Sendable {
    var dataStore: any PersonalDataStore
    var syncEngine: PersonalAISyncEngine
    var backupCoordinator: PersonalAIBackupCoordinator
    var restoreCoordinator: PersonalAICloudRestoreCoordinator
    var cloudService: (any PersonalCloudService)?
    var environment: PersonalCloudEnvironment
    var keyStore: SymmetricKeyStore
    var ownerBox: PersonalOwnerBox
    /// Resolves / persists the canonical Personal AI owner id (device-stable in
    /// V1). Defaulted so pre-recovery call sites keep compiling unchanged.
    var identityProvider: any PersonalAIIdentityProviding = PersonalAIIdentityProvider()
    var recoveryKeyManager: RecoveryKeyManager
    /// R2 Durability V1 Stage 1 — `nil` when no remote backup endpoint is
    /// configured (V1 default; always `nil` in a shipping build today).
    /// Defaulted so pre-Stage-1 call sites keep compiling unchanged.
    var ownershipAdopter: (any BackupOwnershipAdopting)? = nil
    /// Stage B — Sign in with Apple. Defaulted so pre-Stage-B call sites
    /// (test harnesses that construct `PersonalAICloudBundle` directly)
    /// keep compiling unchanged; `PersonalAIContainer.live`/`.make` always
    /// supply the real values.
    var appleIdentityAuthenticator: any AppleIdentityAuthenticating = DeviceAppleIdentityAuthenticator()
    var appleIdentityStore: any AppleIdentityStoring = InMemoryAppleIdentityStore()

    func cloudDeleteAllData(ownerID: String) async throws {
        try await cloudService?.deleteAllData(ownerID: ownerID)
    }
}
