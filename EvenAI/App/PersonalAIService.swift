import Foundation
import Observation

/// The app-level Personal AI orchestrator. Same lifecycle pattern as
/// `AgentContextStore` / `AIConversationEngine`: `@MainActor @Observable`,
/// constructed once in `EvenAIApp`, injected via `.environment(_:)`,
/// outlives any screen.
///
/// It hosts the Personal AI Chat UI state and delegates every turn to its
/// one `JarvisTurnPipeline` (`turnPipeline`), which:
///   1. applies memory commands found in this message (`remember` / `from now
///      on` / `forget` / style) — the "explicit current instruction" tier,
///   2. builds personalization context (`PersonalAIContextBuilding`),
///   3. generates a reply (`PersonalAIModelProviding`),
///   4. persists history, then passively extracts + merges durable memory.
///
/// It also exposes `personalContext(for:message:recentTurns:)` — the
/// **optional** seam a future G2 personalization step would call. Nothing in
/// the AI Conversation / G2 pipeline calls it in Phase 1; it exists so the
/// contract is real and tested. A failure anywhere in this type is contained
/// here: it never touches `AIConversationEngine`, translation, or local
/// suggested replies (there is no reference in either direction).
@MainActor
@Observable
final class PersonalAIService {

    enum Status: Equatable, Sendable {
        case idle
        case thinking
        case failed(String)
    }

    private(set) var messages: [PersonalAIChatMessage] = []
    private(set) var status: Status = .idle
    private(set) var memoryEnabled = true
    private(set) var conversationDoNotRemember = false
    /// A short, user-facing note about the last command applied
    /// ("Got it — I'll remember that.") — cleared on the next send.
    private(set) var lastCommandNote: String?
    /// The tier that answered the last turn — surfaced as a small caption.
    private(set) var lastProvider: PersonalAIGenerationResult.Provider?

    // MARK: Phase 2 — cloud sync / backup observable state
    /// Which kind of cloud is actually wired. `.notConfigured` in a shipping
    /// build today — the UI must not imply cross-device durability unless
    /// this is `.connected`.
    private(set) var cloudEnvironment: PersonalCloudEnvironment = .notConfigured
    private(set) var cloudSyncEnabled = false
    private(set) var syncStatus: PersonalCloudOperationStatus = .idle
    private(set) var backupStatus: PersonalCloudOperationStatus = .idle
    private(set) var lastSyncedAt: Date?
    private(set) var lastBackupAt: Date?
    private(set) var pendingSyncCount = 0
    private(set) var isAuthenticated = false

    // MARK: R2 Durability V1 — recovery protection observable state
    /// Whether the device has a recovery key set up and whether the user has
    /// acknowledged saving the code. Drives the "Recovery Protection" UI.
    /// Never carries the code or key material — only a non-reversible
    /// fingerprint and two booleans.
    private(set) var recoveryProtection: PersonalAIRecoveryProtectionStatus = .notSignedIn

    // MARK: Stage B — Sign in with Apple observable state
    /// Drives the optional "Apple ID" row in the "Memory & Cloud" screen.
    /// Never carries the identity token or any Apple-supplied email/name —
    /// only the fact of linkage and, for `.linked`, the non-secret Apple
    /// user id already safe to persist (see `AppleIdentityCredential`).
    private(set) var appleIdentityStatus: PersonalAIAppleIdentityStatus = .unavailable
    /// A short, user-facing reason the last Apple-linking action failed, or
    /// `nil`. Never the token, never a raw `Error` description.
    private(set) var appleIdentityError: String?

    /// True only when memory genuinely survives loss of this device.
    var cloudProvidesDurability: Bool { cloudEnvironment.providesDurability }
    /// Whether a real or simulated cloud service exists to sync against.
    private var hasCloudService: Bool { cloud?.cloudService != nil }

    private let store: any PersonalMemoryStore
    /// Kept only for the nonisolated `personalContext(for:…)` seam below; the
    /// turn pipeline holds this SAME instance for every Personal AI turn.
    private let contextBuilder: any PersonalAIContextBuilding
    private let conversationStore: any PersonalAIConversationStore
    /// Photo Phase A/B — local image bytes, separate from `conversationStore`
    /// (which only ever holds `PersonalAIMessageAttachment` metadata). See
    /// `PersonalAIAttachmentStoring`'s own doc comment for the full scoping/
    /// privacy design; this property exists so the view layer never talks to
    /// the attachment store directly, exactly like it never talks to
    /// `conversationStore` directly.
    private let attachmentStore: any PersonalAIAttachmentStoring
    /// The ONE Personal AI turn path (commands → context → generation →
    /// history → memory). Every surface that talks to Personal AI goes
    /// through this instance: AI Chat via `send`, G2 statements via
    /// `rememberG2Statement`. See `JarvisTurnPipeline`.
    let turnPipeline: JarvisTurnPipeline
    /// Phase 2 cloud dependencies. `nil` for tests / previews that don't
    /// exercise sync — the whole Phase 1 chat + memory path works unchanged
    /// without it.
    private let cloud: PersonalAICloudBundle?
    /// F3: asks the background semantic indexer to catch up with memory
    /// (`nil` when no semantic model is wired — tests, previews).
    private let semanticIndexNudge: (@Sendable () -> Void)?

    private(set) var conversationID: UUID?

    init(
        store: any PersonalMemoryStore,
        contextBuilder: (any PersonalAIContextBuilding)? = nil,
        modelProvider: any PersonalAIModelProviding = FallbackPersonalAIModelProvider(tiers: [
            .init(.onDeviceFoundationModel, OnDevicePersonalAIModelProvider()),
            .init(.heuristic, HeuristicPersonalAIModelProvider())
        ]),
        conversationStore: any PersonalAIConversationStore = InMemoryPersonalAIConversationStore(),
        attachmentStore: any PersonalAIAttachmentStoring = InMemoryPersonalAIAttachmentStore(),
        commandProcessor: MemoryCommandProcessor = MemoryCommandProcessor(),
        extractor: any MemoryExtracting = HeuristicMemoryExtractor(),
        merger: MemoryMerger = MemoryMerger(),
        styleLearner: StyleProfileLearner = StyleProfileLearner(),
        cloud: PersonalAICloudBundle? = nil,
        semanticIndexNudge: (@Sendable () -> Void)? = nil
    ) {
        let resolvedContextBuilder = contextBuilder ?? DefaultPersonalAIContextBuilder(store: store)
        self.store = store
        self.contextBuilder = resolvedContextBuilder
        self.conversationStore = conversationStore
        self.attachmentStore = attachmentStore
        self.turnPipeline = JarvisTurnPipeline(
            store: store,
            contextBuilder: resolvedContextBuilder,
            modelProvider: modelProvider,
            conversationStore: conversationStore,
            commandProcessor: commandProcessor,
            extractor: extractor,
            merger: merger,
            styleLearner: styleLearner
        )
        self.cloud = cloud
        self.semanticIndexNudge = semanticIndexNudge
        self.cloudEnvironment = cloud?.environment ?? .notConfigured
    }

    // MARK: - Lifecycle

    /// Loads (or opens) the persistent Personal AI conversation. Personal AI
    /// Chat "always opens".
    func open() async {
        if let cloud {
            await ensureOwnerIdentity()
            let state = await cloud.dataStore.syncState()
            // With no cloud service wired, sync is impossible — never let a
            // stale persisted `cloudSyncEnabled` flag imply otherwise.
            cloudSyncEnabled = hasCloudService && state.cloudSyncEnabled
            lastSyncedAt = state.lastSyncSucceededAt
            lastBackupAt = state.lastBackupSucceededAt
            pendingSyncCount = state.pendingMutationCount
            isAuthenticated = cloud.ownerBox.ownerID != nil
            await refreshRecoveryProtection()
            await refreshAppleIdentityStatus()
            // A device that authenticated but has no local data yet → pull
            // the whole Personal AI down before showing an empty chat.
            if state.needsCloudRestore, isAuthenticated, cloudSyncEnabled, hasCloudService {
                await restoreFromCloud()
            }
        }
        let id = await conversationStore.currentConversationID()
        conversationID = id
        messages = await conversationStore.loadConversation(id: id)
        memoryEnabled = await store.isMemoryEnabledGlobally()
        conversationDoNotRemember = await store.isConversationExcluded(id)
        triggerBackgroundSync()
    }

    /// Wire a durable, verified **account** identity (or its absence) into the
    /// Personal AI owner. Called from the view layer when account state
    /// changes.
    ///
    /// The canonical owner id is resolved by `identityProvider`: the account id
    /// if one is given, otherwise this device's Keychain-stable identity — so
    /// backup/recovery has a working owner **with no account and no backend**.
    /// The decommissioned legacy session id must NOT be passed here.
    func updateOwner(_ accountID: String?) async {
        guard let cloud else { return }
        let resolved = cloud.identityProvider.canonicalOwnerID(accountID: accountID)
        let previous = cloud.ownerBox.ownerID
        // `isAuthenticated` means "a canonical owner identity is resolved" — in
        // V1 that is always true (device-stable), so cloud-sync affordances no
        // longer require a legacy account. Recovery never gates on it.
        isAuthenticated = resolved != nil
        guard previous != resolved else { return }
        cloud.ownerBox.ownerID = resolved
        await refreshRecoveryProtection()

        guard resolved != nil else { return }
        // Owner identity changed (or first resolved). If there is nothing
        // local, mark for a restore on the next open(); otherwise resume sync.
        let localMemories = await store.allMemories()
        let localMessages = await conversationStore.allMessages()
        let hasLocal = !localMemories.isEmpty || !localMessages.isEmpty
        await cloud.dataStore.updateSyncState { $0.needsCloudRestore = !hasLocal }
        if cloudSyncEnabled {
            if !hasLocal { await restoreFromCloud() }
            triggerBackgroundSync()
        }
    }

    /// Make sure a canonical owner id is resolved (device-stable, no account
    /// needed) so backup/recovery always has a working namespace. A no-op once
    /// one is set — the container resolves it at construction.
    private func ensureOwnerIdentity() async {
        guard let cloud, cloud.ownerBox.ownerID == nil else { return }
        cloud.ownerBox.ownerID = cloud.identityProvider.canonicalOwnerID(accountID: nil)
    }

    func startNewConversation() async {
        let id = await conversationStore.startNewConversation()
        conversationID = id
        messages = []
        conversationDoNotRemember = await store.isConversationExcluded(id)
        lastCommandNote = nil
    }

    /// Switches the active conversation to an **existing** one (selected
    /// from conversation history) — loads its messages and makes it
    /// current, exactly like continuing where you left off. Never touches
    /// Personal AI memory: conversation history and durable memory are
    /// separate concepts (see `PersonalAIConversationSummary`'s doc
    /// comment) — opening an old conversation neither adds to nor removes
    /// from what the Personal AI remembers about the user.
    func openConversation(_ id: UUID) async {
        conversationID = id
        messages = await conversationStore.loadConversation(id: id)
        conversationDoNotRemember = await store.isConversationExcluded(id)
        lastCommandNote = nil
        await conversationStore.setCurrentConversation(id)
    }

    /// Soft-deletes a conversation from history (its messages stay on disk
    /// as tombstones, exactly like a memory deletion, for sync/restore
    /// consistency — see `LocalPersonalAIConversationStore`). If the
    /// deleted conversation was the active one, starts a fresh conversation
    /// so the chat screen never keeps showing a deleted thread.
    func deleteConversation(_ id: UUID) async {
        var all = await conversationStore.allConversations()
        guard let idx = all.firstIndex(where: { $0.id == id }) else { return }
        var conv = all[idx].touched()
        conv.deletedAt = .now
        await conversationStore.upsertConversation(conv)
        if conversationID == id {
            await startNewConversation()
        }
    }

    /// Deterministic, local conversation-history list — every non-deleted
    /// conversation, newest activity first, with a title derived from the
    /// first user message when no explicit title has been set. No model
    /// call, no network: see `PersonalAIConversationHistoryBuilder`.
    func conversationHistory() async -> [PersonalAIConversationSummary] {
        let conversations = await conversationStore.allConversations()
        let messages = await conversationStore.allMessages()
        return PersonalAIConversationHistoryBuilder.summaries(conversations: conversations, messages: messages)
    }

    // MARK: - Photo Phase B: attachment import / rendering

    /// Validates, downsizes, and locally persists a picked photo — see
    /// `PersonalAIImageAttachmentImporter`. Returns ready-to-send metadata;
    /// never touches memory, never leaves the device. The caller (the
    /// composer) holds this as a draft and passes it to `send(_:attachments:)`
    /// once the user actually sends.
    func importPhotoAttachment(_ data: Data) async throws -> PersonalAIMessageAttachment {
        try await PersonalAIImageAttachmentImporter.importAttachment(from: data, attachmentStore: attachmentStore)
    }

    /// Resolves a previously-imported attachment's bytes for display —
    /// `nil` when nothing is stored for `id` (never imported, or already
    /// removed as an abandoned draft); throws for a genuinely corrupt file.
    /// Used by the draft-preview and sent-message renderers alike, so
    /// "reopen a conversation" and "just picked a photo" resolve images the
    /// exact same way. Never touches `MemoryExtracting` or any provider.
    func attachmentImageData(for id: UUID) async throws -> Data? {
        try await attachmentStore.load(id: id)
    }

    /// Deletes a **draft** attachment's bytes — called only when the user
    /// removes a picked photo before sending, so changing your mind never
    /// leaves an orphaned file on disk. Never called for an attachment
    /// already referenced by a sent message: each attachment id is minted
    /// once and used exactly once, so this can never affect anything a
    /// conversation has already persisted.
    func removeDraftAttachment(_ id: UUID) async {
        try? await attachmentStore.delete(id: id)
    }

    // MARK: - Settings toggles

    func setMemoryEnabled(_ enabled: Bool) async {
        memoryEnabled = enabled
        await store.setMemoryEnabledGlobally(enabled)
    }

    func setConversationDoNotRemember(_ value: Bool) async {
        conversationDoNotRemember = value
        guard let conversationID else { return }
        await store.markConversationDoNotRemember(conversationID, value)
        await conversationStore.setDoNotRemember(conversationID, value)
    }

    // MARK: - Phase 2 cloud controls

    func setCloudSyncEnabled(_ enabled: Bool) async {
        // Cannot enable sync with no cloud service wired.
        let effective = enabled && hasCloudService
        cloudSyncEnabled = effective
        guard let cloud else { return }
        await cloud.dataStore.updateSyncState { $0.cloudSyncEnabled = effective }
        if effective { triggerBackgroundSync() }
    }

    @discardableResult
    func syncNow() async -> SyncOutcome {
        guard let cloud else { return .skipped(reason: .noCloudService) }
        syncStatus = .running
        let outcome = await cloud.syncEngine.sync()
        let state = await cloud.dataStore.syncState()
        lastSyncedAt = state.lastSyncSucceededAt
        pendingSyncCount = state.pendingMutationCount
        switch outcome {
        case .completed:
            syncStatus = .succeeded(at: state.lastSyncSucceededAt ?? Date())
        case .skipped:
            syncStatus = .idle
        case .failedRetryable(let code), .failedFatal(let code):
            syncStatus = .failed(code: code)
        }
        return outcome
    }

    @discardableResult
    func restoreFromCloud() async -> PersonalAICloudRestoreCoordinator.Outcome {
        guard let cloud, let ownerID = cloud.ownerBox.ownerID else {
            return .init(source: .none, result: .failed)
        }
        let outcome = await cloud.restoreCoordinator.restore(ownerID: ownerID)
        if outcome.succeeded {
            // Reload the visible chat from the restored store.
            let id = await conversationStore.currentConversationID()
            conversationID = id
            messages = await conversationStore.loadConversation(id: id)
            memoryEnabled = await store.isMemoryEnabledGlobally()
        }
        return outcome
    }

    @discardableResult
    func backupNow() async -> PersonalAIBackupCoordinator.Outcome? {
        guard let cloud else { return nil }
        backupStatus = .running
        let outcome = await cloud.backupCoordinator.backup(tier: .daily)
        let state = await cloud.dataStore.syncState()
        lastBackupAt = state.lastBackupSucceededAt
        backupStatus = outcome.succeeded
            ? .succeeded(at: state.lastBackupSucceededAt ?? Date())
            : .failed(code: outcome.errorCode ?? "backup")
        return outcome
    }

    // MARK: - R2 Durability V1 — recovery protection

    /// Recompute `recoveryProtection` from the resolved owner identity + the
    /// device's recovery-key cache.
    func refreshRecoveryProtection() async {
        guard let cloud else { recoveryProtection = .notSignedIn; return }
        await ensureOwnerIdentity()
        let hasOwnerIdentity = cloud.ownerBox.ownerID?.isEmpty == false
        recoveryProtection = await cloud.recoveryKeyManager.status(hasOwnerIdentity: hasOwnerIdentity)
    }

    /// Generate a **fresh** recovery key on this device and return the v2
    /// recovery code to show the user **exactly once**. Replaces any existing
    /// key (the caller gates this behind a confirmation). No account and no
    /// backend required — the code is keyed to this device's stable identity.
    ///
    /// The code is never persisted by this service, never logged, and must not
    /// be held longer than the "save your code" screen needs it.
    func setUpRecoveryProtection() async -> PersonalAIRecoveryCode? {
        await makeRecoveryKey(rotate: false)
    }

    /// A short, user-facing reason the last recovery‑code action failed, or
    /// `nil`. Never the code or any key material — a plain sentence.
    private(set) var recoveryError: String?

    private func makeRecoveryKey(rotate: Bool) async -> PersonalAIRecoveryCode? {
        recoveryError = nil
        await ensureOwnerIdentity()
        // Privacy-safe: which guard stopped the action + whether a stable owner
        // identity is present — never any key/account material.
        DiagnosticTrace.log("PERSONAL_AI_RECOVERY", "createCode stage=serviceEntry rotate=\(rotate) cloudStack=\(cloud != nil ? "yes" : "no") ownerIDPresent=\(cloud?.ownerBox.ownerID != nil ? "yes" : "no")")
        guard let cloud else {
            recoveryError = "Personal AI Cloud isn't available in this build."
            DiagnosticTrace.log("PERSONAL_AI_RECOVERY", "createCode outcome=failed reason=noCloudStack")
            return nil
        }
        guard let ownerID = cloud.ownerBox.ownerID, !ownerID.isEmpty else {
            recoveryError = "Couldn't establish this device's Personal AI identity. Unlock the device and try again."
            DiagnosticTrace.log("PERSONAL_AI_RECOVERY", "createCode outcome=failed reason=noOwnerIdentity")
            return nil
        }
        do {
            let key = try await (rotate ? cloud.recoveryKeyManager.rotate() : cloud.recoveryKeyManager.generateAndCache())
            await refreshRecoveryProtection()
            // Content-free: outcome only — never the code, never the key id.
            DiagnosticTrace.log("PERSONAL_AI_RECOVERY", "createCode outcome=ok rotate=\(rotate)")
            // Best-effort remote registration — see this method's own doc
            // comment for why a failure here never surfaces to the user or
            // undoes the local code that was just successfully created.
            await registerOwnershipIfConfigured(ownerID: ownerID, recoveryKey: key)
            return PersonalAIRecoveryCode(text: key.recoveryCodeV2(ownerID: ownerID), keyFingerprint: key.keyID)
        } catch {
            recoveryError = "Couldn't save a recovery code to this device's Keychain. Try again."
            DiagnosticTrace.log("PERSONAL_AI_RECOVERY", "createCode outcome=failed reason=keychain errorType=\(type(of: error))")
            await refreshRecoveryProtection()
            return nil
        }
    }

    /// R2 Durability V1 Stage 1 — publish the new recovery key's ownership
    /// public key through the adoption client, so a future new device can
    /// adopt this namespace (see `RecoveryOwnershipKey` / `BackupOwnershipAdopting`).
    ///
    /// **Deliberately best-effort and non-blocking**, by product policy:
    ///
    /// - `cloud.ownershipAdopter` is `nil` in every shipping build today (no
    ///   Worker endpoint is configured — R2 stays fully dormant). This is a
    ///   silent, expected no-op, not a failure: local recovery-code creation
    ///   must work identically whether or not remote backup is ever
    ///   configured, per the explicit physical requirement that "Create
    ///   Recovery Code" keeps working with no R2 bucket, no Worker, and no
    ///   App Attest capability.
    /// - Even when an adopter IS configured (a future build), a failure here
    ///   (network down, Worker unreachable, no real identity provider yet)
    ///   is logged and otherwise swallowed — it NEVER clears `recoveryCode`,
    ///   never rolls back `recoveryKeyManager`'s already-cached local key,
    ///   and never sets `recoveryError`. The already-generated local
    ///   recovery code is fully valid and fully usable (same-device restore,
    ///   local encrypted backups) with zero dependency on remote
    ///   registration ever succeeding — remote durability is additive
    ///   insurance on top of a complete local mechanism, never a
    ///   precondition for it. This mirrors `CompositeBackupStore`'s existing
    ///   "a secondary failure is never fatal" policy for backups themselves.
    private func registerOwnershipIfConfigured(ownerID: String, recoveryKey: PersonalAIRecoveryKey) async {
        guard let adopter = cloud?.ownershipAdopter else {
            DiagnosticTrace.log("PERSONAL_AI_RECOVERY", "registerOwnership outcome=skipped reason=notConfigured")
            return
        }
        do {
            try await adopter.registerOwnershipKey(ownerTag: BackupOwnerTag.tag(ownerID), recoveryKey: recoveryKey)
            DiagnosticTrace.log("PERSONAL_AI_RECOVERY", "registerOwnership outcome=ok")
        } catch {
            DiagnosticTrace.log("PERSONAL_AI_RECOVERY", "registerOwnership outcome=failed errorType=\(type(of: error))")
        }
    }

    /// The recovery code currently set up on this device, for the "show my code
    /// again" affordance — the key is already in this device's Keychain, so
    /// surfacing it in-app is not a new exposure. `nil` when none is set up.
    func currentRecoveryKeyForDisplay() async -> PersonalAIRecoveryCode? {
        guard let cloud, let ownerID = cloud.ownerBox.ownerID, !ownerID.isEmpty else { return nil }
        guard let key = await cloud.recoveryKeyManager.currentKey() else { return nil }
        return PersonalAIRecoveryCode(text: key.recoveryCodeV2(ownerID: ownerID), keyFingerprint: key.keyID)
    }

    /// Same as `setUpRecoveryProtection` but named for the rotate action.
    func rotateRecoveryKey() async -> PersonalAIRecoveryCode? {
        await makeRecoveryKey(rotate: true)
    }

    /// The user confirmed they saved the recovery code somewhere safe.
    func acknowledgeRecoveryCodeSaved() async {
        guard let cloud else { return }
        await cloud.recoveryKeyManager.markCurrentAcknowledged()
        await refreshRecoveryProtection()
    }

    /// **The reinstall / new-iPhone / total-loss restore.**
    ///
    /// - A **v2 code** (`EARK2-…`) carries the canonical owner id: this device
    ///   needs no prior identity — it adopts the code's owner, locates that
    ///   namespace's newest backup, decrypts locally, validates, imports with
    ///   `.replaceAll`, and keeps that identity for future backups.
    /// - A **v1 code** (`EARK1-…`) carries only key material, so it can only
    ///   restore into the identity this device *already* has (a reinstall on
    ///   the same device — the Keychain device id survives). It cannot
    ///   reconstruct a new-device identity; the user must generate a v2 code.
    ///
    /// A wrong / tampered code, a foreign namespace, or corruption changes
    /// nothing locally and does not leave the device in a foreign namespace.
    func restoreUsingRecoveryCode(_ code: String) async -> PersonalAIRecoveryRestoreOutcome {
        if RecoveryCodeV2.looksLikeV2(code) {
            return await restoreUsingV2 {
                try PersonalAIRecoveryIdentity.fromRecoveryCodeV2(code)
            }
        }
        return await restoreUsingRecovery { ownerID in
            try PersonalAIRecoveryIdentity.fromRecoveryCode(code, ownerID: ownerID)
        }
    }

    /// As above, from a picked recovery file (`serialized()` form). A recovery
    /// file carries only key material (like a v1 code), so it restores into the
    /// identity this device already has.
    func restoreUsingRecoveryFile(_ data: Data) async -> PersonalAIRecoveryRestoreOutcome {
        await restoreUsingRecovery { ownerID in
            try PersonalAIRecoveryIdentity.fromRecoveryFile(data, ownerID: ownerID)
        }
    }

    /// v2 path — the code is self-describing (owner id + key). Adopt the owner
    /// so the backup lookup + owner check target the right namespace; roll it
    /// back on failure so a bad code never strands this device.
    private func restoreUsingV2(
        _ makeIdentity: () throws -> PersonalAIRecoveryIdentity
    ) async -> PersonalAIRecoveryRestoreOutcome {
        guard let cloud else { return .notSignedIn }
        let identity: PersonalAIRecoveryIdentity
        do {
            identity = try makeIdentity()
        } catch {
            DiagnosticTrace.log("PERSONAL_AI_RECOVERY", "v2Restore outcome=failed reason=invalidCode")
            return .invalidCode
        }
        let previousOwner = cloud.ownerBox.ownerID
        cloud.ownerBox.ownerID = identity.ownerID
        let outcome = await cloud.restoreCoordinator.restoreFromBackup(recovery: identity)
        if outcome.succeeded {
            // This device now *is* the recovered identity — persist it so
            // future backups keep landing in the same namespace across relaunch.
            cloud.identityProvider.adoptRecoveredOwnerID(identity.ownerID)
            try? await cloud.recoveryKeyManager.adopt(identity.recoveryKey)
            await refreshAfterRestore()
            DiagnosticTrace.log("PERSONAL_AI_RECOVERY", "v2Restore outcome=ok")
        } else {
            cloud.ownerBox.ownerID = previousOwner
            await refreshRecoveryProtection()
            DiagnosticTrace.log("PERSONAL_AI_RECOVERY", "v2Restore outcome=failed reason=\(outcome)")
        }
        return outcome
    }

    private func restoreUsingRecovery(
        _ makeIdentity: (String) throws -> PersonalAIRecoveryIdentity
    ) async -> PersonalAIRecoveryRestoreOutcome {
        await ensureOwnerIdentity()
        guard let cloud, let ownerID = cloud.ownerBox.ownerID else { return .notSignedIn }
        let identity: PersonalAIRecoveryIdentity
        do {
            identity = try makeIdentity(ownerID)
        } catch {
            return .invalidCode
        }
        let outcome = await cloud.restoreCoordinator.restoreFromBackup(recovery: identity)
        if outcome.succeeded {
            // The user demonstrably holds this key — cache it so future
            // backups on this device re-wrap for it without re-prompting.
            try? await cloud.recoveryKeyManager.adopt(identity.recoveryKey)
            await refreshAfterRestore()
        }
        return outcome
    }

    private func refreshAfterRestore() async {
        let id = await conversationStore.currentConversationID()
        conversationID = id
        messages = await conversationStore.loadConversation(id: id)
        memoryEnabled = await store.isMemoryEnabledGlobally()
        await refreshRecoveryProtection()
    }

    // MARK: - Stage B — Sign in with Apple (OPTIONAL identity-linking convenience)
    //
    // Every method here is additive and never on the hot path of Chat,
    // memory, G2, Live Translation, or Recovery Code v2 — none of those call
    // anything in this section, and nothing here is called except from an
    // explicit user action in the "Memory & Cloud" screen (see
    // `refreshAppleIdentityStatus`'s one exception: called from `open()`,
    // background/best-effort, never blocking).

    /// Recompute `appleIdentityStatus` from the device's link store + a live
    /// credential-state check. Safe to call on every `open()` — never blocks
    /// app usability while it resolves (mirrors `refreshRecoveryProtection`'s
    /// posture exactly).
    func refreshAppleIdentityStatus() async {
        guard let cloud else { appleIdentityStatus = .unavailable; return }
        guard await cloud.appleIdentityAuthenticator.isAvailable() else {
            appleIdentityStatus = .unavailable
            return
        }
        guard let linkedID = cloud.appleIdentityStore.linkedAppleUserID() else {
            appleIdentityStatus = .notLinked
            return
        }
        switch await cloud.appleIdentityAuthenticator.credentialState(forUserID: linkedID) {
        case .authorized:
            appleIdentityStatus = .linked(appleUserID: linkedID)
        case .revoked, .notFound, .transferred:
            appleIdentityStatus = .credentialRevoked
        }
    }

    /// **Link this device's Apple ID to its existing owner identity.**
    /// Explicit user action only — never automatic, never on launch.
    ///
    /// LINKS to the existing `cloud.ownerBox.ownerID`; never replaces it.
    /// The Worker independently derives which `ownerTag` the verified Apple
    /// identity maps to (see `identityMapping.ts`) and rejects the request
    /// (`identityConflict`) if that does not match this device's own
    /// `ownerTag` — this method never silently adopts a different owner
    /// identity, and never touches Recovery Code v2 in any way.
    @discardableResult
    func linkAppleIdentity() async -> Bool {
        appleIdentityError = nil
        guard let cloud else {
            appleIdentityError = "Personal AI Cloud isn't available in this build."
            return false
        }
        guard await cloud.appleIdentityAuthenticator.isAvailable() else {
            appleIdentityError = "Sign in with Apple isn't available on this device yet."
            DiagnosticTrace.log("PERSONAL_AI_APPLE_ID", "link outcome=failed reason=notConfigured")
            return false
        }
        guard let linkingClient = cloud.ownershipAdopter else {
            appleIdentityError = "Remote backup isn't set up yet."
            DiagnosticTrace.log("PERSONAL_AI_APPLE_ID", "link outcome=failed reason=remoteUnavailable")
            return false
        }
        guard let ownerID = cloud.ownerBox.ownerID, !ownerID.isEmpty else {
            appleIdentityError = "Couldn't establish this device's Personal AI identity. Unlock the device and try again."
            return false
        }
        let ownerTag = BackupOwnerTag.tag(ownerID)

        do {
            // Step 1: a fresh, single-use challenge — used as BOTH the
            // Sign-in-with-Apple nonce and (unmodified) the value later
            // sent back to the Worker, so the resulting identity token is
            // bound to THIS exact attempt (see `beginAppleIdentityAdoption`'s
            // own doc comment).
            let challenge = try await linkingClient.beginAppleIdentityAdoption(ownerTag: ownerTag)

            // Step 2: the interactive Apple sheet. `credential.identityToken`
            // lives only in this local `let` for the remainder of this
            // function — never logged, never assigned to a stored property.
            let credential = try await cloud.appleIdentityAuthenticator.requestSignIn(nonce: challenge)

            // Step 3: complete adoption. A mismatch here means the verified
            // Apple identity maps to a DIFFERENT ownerTag than this device's
            // own — an explicit conflict, never auto-resolved (see this
            // method's own doc comment).
            _ = try await linkingClient.adoptWithAppleIdentity(ownerTag: ownerTag, challenge: challenge, identityToken: credential.identityToken)

            cloud.appleIdentityStore.setLinkedAppleUserID(credential.appleUserID)
            DiagnosticTrace.log("PERSONAL_AI_APPLE_ID", "link outcome=ok")
            await refreshAppleIdentityStatus()
            return true
        } catch let error as AppleIdentityError {
            appleIdentityError = Self.userFacingMessage(for: error)
            DiagnosticTrace.log("PERSONAL_AI_APPLE_ID", "link outcome=failed reason=\(error)")
            return false
        } catch let error as BackupOwnershipError {
            let mapped = Self.mapWorkerError(error)
            appleIdentityError = Self.userFacingMessage(for: mapped)
            DiagnosticTrace.log("PERSONAL_AI_APPLE_ID", "link outcome=failed reason=\(mapped)")
            return false
        } catch {
            appleIdentityError = "Couldn't link your Apple ID right now. Try again later."
            DiagnosticTrace.log("PERSONAL_AI_APPLE_ID", "link outcome=failed reason=unknown errorType=\(type(of: error))")
            return false
        }
    }

    /// Forgets the local Apple link. Never touches Recovery Code v2, the
    /// recovery key cache, `cloud.ownerBox.ownerID`, or any local Personal
    /// AI data — unlinking Apple changes nothing about which namespace this
    /// device's data belongs to.
    func unlinkAppleIdentity() async {
        guard let cloud else { return }
        cloud.appleIdentityStore.clear()
        await refreshAppleIdentityStatus()
    }

    private static func mapWorkerError(_ error: BackupOwnershipError) -> AppleIdentityError {
        switch error {
        case .attestationUnsupported: return .appAttestUnavailable
        case .attestationFailed, .assertionFailed: return .appAttestUnavailable
        case .ownerMismatch: return .identityConflict
        case .proofInvalid, .challengeExpired, .challengeReplayed: return .workerRejectedIdentity
        case .notConfigured: return .remoteUnavailable
        case .network: return .workerRejectedIdentity
        }
    }

    private static func userFacingMessage(for error: AppleIdentityError) -> String {
        switch error {
        case .userCancelled: return "" // no message — treated as a silent no-op by the caller UI
        case .credentialRevoked: return "Your Apple ID link needs to be renewed."
        case .authorizationFailed: return "Couldn't sign in with Apple right now. Try again."
        case .missingIdentityToken, .malformedCredential: return "Couldn't sign in with Apple right now. Try again."
        case .workerRejectedIdentity: return "Couldn't verify with Apple right now. Try again later."
        case .identityConflict: return "This Apple ID is linked to a different Personal AI than the one on this device."
        case .remoteUnavailable: return "Remote backup isn't set up yet."
        case .appAttestUnavailable: return "This device can't be verified yet. Try again later."
        case .notConfigured: return "Sign in with Apple isn't available on this device yet."
        }
    }

    /// **Delete cloud backup.** Removes every off-device backup for the
    /// signed-in account. **Does NOT delete local Personal AI data** — the
    /// live memory on this device is untouched. Returns `false` only when
    /// there is no authenticated owner.
    @discardableResult
    func deleteCloudBackup() async -> Bool {
        guard let cloud else { return false }
        let ok = await cloud.backupCoordinator.deleteAllBackups()
        if ok {
            let state = await cloud.dataStore.syncState()
            lastBackupAt = state.lastBackupSucceededAt
            backupStatus = .idle
        }
        return ok
    }

    /// Write a portable export to a temp file and return its URL (for the
    /// share sheet). `nil` when the cloud stack isn't wired.
    func exportData(_ selection: ExportSelection) async -> URL? {
        guard let cloud else { return nil }
        let state = await cloud.dataStore.syncState()
        let bundle = await cloud.dataStore.exportBundle(selection: selection, bundleVersion: state.lastBackupVersion + 1)
        let name = "EvenAI-PersonalAI-\(selection.rawValue)-\(Int(Date().timeIntervalSince1970)).json"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try PersonalDataExporter.write(bundle, to: url)
            return url
        } catch {
            DiagnosticTrace.log("PERSONAL_AI_EXPORT", "write failed: \(type(of: error))")
            return nil
        }
    }

    func importBackup(from url: URL, strategy: ImportStrategy = .merge) async -> Result<ImportResult, ImportError> {
        guard let cloud else { return .failure(.unreadable) }
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return .failure(.unreadable) }
        switch PersonalDataImporter.validate(data) {
        case .failure(let error):
            DiagnosticTrace.log("PERSONAL_AI_IMPORT", "rejected code=\(error.code)")
            return .failure(error)
        case .success(let bundle):
            let result = await cloud.dataStore.importBundle(bundle, strategy: strategy)
            if result.succeeded {
                let id = await conversationStore.currentConversationID()
                conversationID = id
                messages = await conversationStore.loadConversation(id: id)
                memoryEnabled = await store.isMemoryEnabledGlobally()
                triggerBackgroundSync()
            }
            return .success(result)
        }
    }

    /// §26 — remove server-side data, keep local (a distinct action from
    /// deleting the whole Personal AI account). No-op when no cloud service
    /// is wired (there is nothing server-side to delete).
    func deleteCloudData() async {
        guard hasCloudService, let cloud, let ownerID = cloud.ownerBox.ownerID else { return }
        try? await cloud.cloudDeleteAllData(ownerID: ownerID)
        await cloud.dataStore.updateSyncState {
            $0.cursor = nil
            $0.pendingMutationCount = 0
            $0.lastSyncSucceededAt = nil
        }
        cloudSyncEnabled = false
        await cloud.dataStore.updateSyncState { $0.cloudSyncEnabled = false }
    }

    /// §26 — true account deletion: server data (if any), local cache,
    /// conversations, style, and the local encryption key. Wipes local data
    /// **unconditionally** — even with no cloud wired.
    func deletePersonalAIAccount() async {
        if let cloud, let ownerID = cloud.ownerBox.ownerID {
            try? await cloud.cloudDeleteAllData(ownerID: ownerID)
        }
        await store.replaceAll(with: .empty)
        await conversationStore.wipe()
        try? cloud?.keyStore.destroy()
        await cloud?.recoveryKeyManager.clear()
        // Drop any owner id adopted from a past recovery; the device falls back
        // to its own stable identity for a fresh start.
        cloud?.identityProvider.forgetRecoveredOwnerID()
        cloud?.ownerBox.ownerID = cloud?.identityProvider.canonicalOwnerID(accountID: nil)
        await refreshRecoveryProtection()
        messages = []
        conversationID = nil
        cloudSyncEnabled = false
        lastSyncedAt = nil
        lastBackupAt = nil
        pendingSyncCount = 0
    }

    // MARK: - Background sync trigger

    /// Runs after every memory-changing path (send, G2, open, restore,
    /// import). Also keeps the F3 semantic index current — independent of
    /// cloud sync being on.
    private func triggerBackgroundSync() {
        semanticIndexNudge?()
        guard let cloud, cloudSyncEnabled, cloud.ownerBox.ownerID != nil else { return }
        Task { [weak self] in
            guard let self else { return }
            _ = await self.syncNow()
            _ = await self.cloud?.backupCoordinator.runIfDue()
            await self.refreshCloudStatus()
        }
    }

    private func refreshCloudStatus() async {
        guard let cloud else { return }
        let state = await cloud.dataStore.syncState()
        lastSyncedAt = state.lastSyncSucceededAt
        lastBackupAt = state.lastBackupSucceededAt
        pendingSyncCount = state.pendingMutationCount
    }

    // MARK: - Send a turn

    /// A user turn may be text-only, text + photo, or (Phase B) photo with
    /// no caption at all — the guard below accepts any of the three, never
    /// requiring text merely because attachments exist. `attachments` is
    /// threaded into the user message and nowhere else in the *normal*
    /// (steps 2–3) path: `context`/`PersonalAIExchange` construction there
    /// still read only `text`, so an attachment can never reach
    /// `MemoryExtracting` or `modelProvider` through it — see
    /// `PersonalAIChatMessage.attachments`'s own doc comment for why that's
    /// structural, not just how this function happens to be written today.
    ///
    /// **Phase B provider limitation**: no provider in this app understands
    /// images yet (Phase C wires a real multimodal remote tier). Rather than
    /// silently answering the caption alone as if no photo were attached —
    /// or, worse, running an empty caption through the heuristic tier's
    /// empty-message guard and getting a generic "what would you like to
    /// talk about?" for a photo-only turn — a message with attachments
    /// short-circuits straight to an honest, localized notice
    /// (`HeuristicPersonalAIModelProvider.photoReceivedNotice`) and never
    /// calls `modelProvider.generate` at all this turn. Explicit memory-
    /// command processing (step 1, text-only) and passive extraction/style-
    /// learning (step 4) still run exactly as normal — the image itself
    /// never reaches either, but existing text-memory semantics for
    /// whatever caption came with it are unaffected.
    func send(_ rawText: String, attachments: [PersonalAIMessageAttachment] = []) async {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty, status != .thinking else { return }
        if conversationID == nil { await open() }
        guard let conversationID else { return }

        lastCommandNote = nil
        status = .thinking

        // One Personal AI turn — commands, context, generation, history and
        // memory all run inside `turnPipeline`. This service only mirrors
        // the turn's observable state for the UI, at the same points it
        // always did (user message shown before generation; reply shown
        // and `.idle` before passive extraction).
        // Cross-surface dialogue (JARVIS 3A.1): this conversation's own full
        // history, plus what was said on G2 within the shared recent window
        // — merged for the generator only. Nothing is copied between
        // conversations and `messages` (the visible transcript) is untouched.
        let history = await chatHistoryWithRecentG2(own: messages, conversationID: conversationID, now: Date())
        let result = await turnPipeline.respond(
            to: JarvisTurnInput(
                text: text,
                attachments: attachments,
                surface: .personalChat,
                conversationID: conversationID,
                history: history,
                eligibleForMemory: memoryEnabled && !conversationDoNotRemember,
                // A question about the user that lexical retrieval can't
                // connect to a stored fact ("Скільки я зростом?" ↔ "Мій зріст
                // 170 см") gets the same bounded fallback G2 questions have:
                // the most recent notes, labelled unmatched, for the model to
                // judge. General questions keep their memory-free prompt.
                offersUnmatchedRecentNotes: PersonalQuestionShape.asksAboutOneself(text)
            ),
            isMemoryEnabled: { [unowned self] in self.memoryEnabled },
            onEvent: { [unowned self] event in
                switch event {
                case .userMessageRecorded(let message):
                    self.messages.append(message)
                case .commandNote(let note):
                    self.lastCommandNote = note
                case .assistantMessageRecorded(let message):
                    self.messages.append(message)
                case .replyCompleted(let provider):
                    if let provider { self.lastProvider = provider }
                    self.status = .idle
                case .generationFailed(let userFacingMessage):
                    self.status = .failed(userFacingMessage)
                }
            }
        )
        if result.requestsBackgroundSync { triggerBackgroundSync() }
    }

    /// Provenance conversation for statements the wearer made to Personal AI
    /// on G2 — stable, so every G2-sourced record shares one source id and a
    /// user could exclude/forget it as a unit like any AI Chat conversation.
    static let g2ConversationID = UUID(uuidString: "6A2E0C1D-5E7B-4C2A-9F00-0000000000A2")!

    /// **G2 → AI Chat.** A statement the wearer told Personal AI on G2 goes
    /// through exactly the same memory pipeline as an AI Chat message —
    /// commands first ("Запам'ятай: …"), then passive extraction + merge
    /// (corrections supersede) — into the one shared store. Not added to the
    /// visible chat transcript; it becomes retrievable memory. Never runs
    /// with memory disabled.
    func rememberG2Statement(_ rawText: String) async {
        let processed = await turnPipeline.ingestStatement(
            rawText,
            conversationID: Self.g2ConversationID,
            isMemoryEnabled: { [unowned self] in self.memoryEnabled }
        )
        if processed { triggerBackgroundSync() }
    }

    // MARK: - G2 Personal AI (JARVIS shared pipeline)

    /// The shared recent-dialogue window across Personal AI surfaces: the
    /// last 15 minutes, at most 8 messages. It bounds the G2 question's
    /// whole history (G2 + AI Chat), and what AI Chat sees from G2 — so a
    /// follow-up on either surface has its context, while a question asked
    /// hours later doesn't carry stale turns.
    static let g2HistoryWindow: TimeInterval = 15 * 60
    static let g2HistoryLimit = 8
    /// The title the G2 conversation shows under in AI Chat's history.
    static let g2ConversationTitle = "Even G2"

    /// The last `g2HistoryLimit` messages from within `g2HistoryWindow` of
    /// `now`, oldest first.
    static func g2History(_ messages: [PersonalAIChatMessage], now: Date) -> [PersonalAIChatMessage] {
        let cutoff = now.addingTimeInterval(-g2HistoryWindow)
        return Array(messages.filter { $0.timestamp >= cutoff }.suffix(g2HistoryLimit))
    }

    /// Two conversations' messages as one dialogue for a generator: ordered
    /// by timestamp (ties keep `primary` first, each side keeping its own
    /// order), each message id at most once. A read-only view — neither
    /// conversation is changed.
    static func mergedDialogue(_ primary: [PersonalAIChatMessage], _ secondary: [PersonalAIChatMessage]) -> [PersonalAIChatMessage] {
        var seen = Set<UUID>()
        let ordered = (primary.enumerated().map { (0, $0.offset, $0.element) }
            + secondary.enumerated().map { (1, $0.offset, $0.element) })
            .sorted { lhs, rhs in
                if lhs.2.timestamp != rhs.2.timestamp { return lhs.2.timestamp < rhs.2.timestamp }
                if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
                return lhs.1 < rhs.1
            }
        return ordered.map(\.2).filter { seen.insert($0.id).inserted }
    }

    /// AI Chat's generator history: the conversation's own full history
    /// (unchanged), plus the "Even G2" messages from the shared recent
    /// window. When the open conversation IS "Even G2", it is just its own.
    func chatHistoryWithRecentG2(own: [PersonalAIChatMessage], conversationID: UUID, now: Date) async -> [PersonalAIChatMessage] {
        guard conversationID != Self.g2ConversationID else { return own }
        let recentG2 = Self.g2History(await conversationStore.loadConversation(id: Self.g2ConversationID), now: now)
        guard !recentG2.isEmpty else { return own }
        return Self.mergedDialogue(own, recentG2)
    }

    /// A G2 question's history: "Even G2" plus the AI Chat conversation
    /// currently open, merged, then bounded by the shared recent window.
    /// AI Chat's side is only read when a chat conversation is already open
    /// — never created or selected here.
    func g2HistoryWithRecentChat(now: Date) async -> [PersonalAIChatMessage] {
        let g2Messages = await conversationStore.loadConversation(id: Self.g2ConversationID)
        var chatMessages: [PersonalAIChatMessage] = []
        if let chatID = conversationID, chatID != Self.g2ConversationID {
            chatMessages = await conversationStore.loadConversation(id: chatID)
        }
        return Self.g2History(Self.mergedDialogue(g2Messages, chatMessages), now: now)
    }
}

extension PersonalAIService: PersonalAIQuestionAnswering {
    /// **G2 → JARVIS.** A Personal AI question asked on G2 runs through the
    /// SAME `turnPipeline` as AI Chat — same commands, context building,
    /// generator + fallback, history and memory extraction — in its own
    /// "Even G2" conversation (`g2ConversationID`), which is written WITHOUT
    /// becoming AI Chat's current conversation. A statement told on G2 is
    /// remembered by that turn's own extraction (no separate ingest).
    func answerG2Question(_ rawText: String) async -> PersonalAIQuestionAnswer? {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let conversationID = Self.g2ConversationID
        let history = await g2HistoryWithRecentChat(now: Date())
        let excluded = await store.isConversationExcluded(conversationID)

        let result = await turnPipeline.respond(
            to: JarvisTurnInput(
                text: text,
                surface: .personalChat,
                conversationID: conversationID,
                history: history,
                eligibleForMemory: memoryEnabled && !excluded,
                offersUnmatchedRecentNotes: true,
                makesConversationCurrent: false,
                source: .g2
            ),
            isMemoryEnabled: { [unowned self] in self.memoryEnabled }
        )

        await titleG2ConversationIfNeeded()
        // AI Chat may have the "Even G2" conversation open — keep it in step.
        if self.conversationID == conversationID {
            messages = await conversationStore.loadConversation(id: conversationID)
        }
        if result.requestsBackgroundSync { triggerBackgroundSync() }

        guard let assistant = result.assistantMessage, let provider = result.provider else { return nil }
        let answer = assistant.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty else { return nil }
        return PersonalAIQuestionAnswer(text: answer, provider: provider)
    }

    private func titleG2ConversationIfNeeded() async {
        let all = await conversationStore.allConversations()
        guard var record = all.first(where: { $0.id == Self.g2ConversationID }),
              (record.title ?? "").isEmpty
        else { return }
        record.title = Self.g2ConversationTitle
        await conversationStore.upsertConversation(record.touched())
    }
}

extension PersonalAIService {

    // MARK: - Memory Center passthroughs
    //
    // The Memory Center reads/mutates memory through the app-level service
    // rather than reaching for the store directly — same reason views take
    // `ChatServicing` via DI, not `AppContainer`.

    func loadMemories(includeArchived: Bool = true) async -> [MemoryRecord] {
        let statuses: Set<MemoryStatus>? = includeArchived ? [.active, .archived, .superseded] : [.active]
        return await store.memories(matching: MemoryQuery(statuses: statuses, includeDisabled: true))
    }

    func loadRules() async -> [Rule] { await store.allRules() }

    func loadStyleProfile() async -> PersonalAIStyleProfile { await store.styleProfile() }

    func setMemoryEnabled(id: UUID, enabled: Bool) async { await store.setMemoryEnabled(id: id, enabled: enabled) }

    func setMemoryConfirmed(id: UUID, confirmed: Bool, pinned: Bool) async {
        await store.setMemoryConfirmed(id: id, confirmed: confirmed, pinned: pinned)
    }

    func deleteMemory(id: UUID) async { await store.deleteMemory(id: id) }

    func updateMemoryContent(id: UUID, content: String, category: MemoryCategory) async -> Bool {
        guard !SecretDetector.containsSecret(content) else { return false }
        let all = await store.allMemories()
        guard var record = all.first(where: { $0.id == id }) else { return false }
        record = record.touched()
        record.canonicalContent = content
        record.category = category
        record.userConfirmed = true
        record.entities = HeuristicMemoryExtractor.entities(in: content)
        await store.upsert([record])
        return true
    }

    /// Manual add from the Memory Center. Returns false if it looked like a
    /// secret (and was not stored).
    @discardableResult
    func addManualMemory(content: String, category: MemoryCategory, scope: MemoryScope = .global) async -> Bool {
        guard !SecretDetector.containsSecret(content) else { return false }
        let record = MemoryRecord(
            category: category, scope: scope,
            canonicalContent: content,
            entities: HeuristicMemoryExtractor.entities(in: content),
            confidence: 0.95, importance: 0.6, userConfirmed: true
        )
        await store.upsert([record])
        return true
    }

    @discardableResult
    func addManualRule(text: String, scope: MemoryScope = .global) async -> Bool {
        guard !SecretDetector.containsSecret(text) else { return false }
        await store.upsertRule(Rule(text: text, priority: .activeRule, scope: scope, source: .manualEntry))
        return true
    }

    func setRuleEnabled(id: UUID, enabled: Bool) async { await store.setRuleEnabled(id: id, enabled: enabled) }
    func deleteRule(id: UUID) async { await store.deleteRule(id: id) }

    /// Version history for one memory (§7).
    func revisions(recordID: UUID) async -> [RecordRevision] { await store.revisions(recordID: recordID) }

    /// Restore a memory to a prior revision (§7 user-facing undo).
    @discardableResult
    func restoreMemoryRevision(_ revisionID: UUID) async -> Bool {
        guard let cloud else {
            // No cloud stack (tests) — do a direct restore from the store's log.
            let all = await store.allRevisions()
            guard let rev = all.first(where: { $0.id == revisionID }),
                  rev.recordKind == .memory,
                  let data = rev.previousPayloadJSON.data(using: .utf8),
                  var record = try? JSONDecoder.personalAI.decode(MemoryRecord.self, from: data)
            else { return false }
            record = record.touched()
            await store.upsert([record])
            return true
        }
        return await cloud.dataStore.restoreRevision(revisionID)
    }

    func exportDocument() async -> PersonalMemoryDocument { await store.export() }

    // MARK: - G2 personalization seam (optional, unused by the live pipeline in Phase 1)

    /// Builds Personal AI context for a non-chat surface using the **exact
    /// same** `PersonalAIContextBuilding` contract Personal AI Chat uses.
    /// Provided so a future G2 personalization step (final speaker turn →
    /// translation immediately → local reply fallback immediately → this →
    /// improved replies if still relevant) has a real interface. It cannot
    /// delay translation, cannot stop listening, cannot end a session — it
    /// is a pure, cancellable read.
    nonisolated func personalContext(
        for surface: PersonalAISurface,
        message: String,
        recentTurns: [String],
        projectHints: [String] = [],
        now: Date = .now
    ) async -> PersonalAIContext {
        await contextBuilder.buildContext(PersonalAIContextRequest(
            surface: surface,
            userMessage: message,
            recentConversation: recentTurns,
            projectHints: projectHints,
            now: now
        ))
    }

}

// MARK: - JarvisTurnPipeline

/// One Personal AI turn as the pipeline receives it — the same shape for
/// every surface (AI Chat today; iPhone Voice and G2 questions next).
struct JarvisTurnInput {
    var text: String
    var attachments: [PersonalAIMessageAttachment] = []
    /// Passed to `PersonalAIContextRequest.surface` unchanged.
    var surface: PersonalAISurface
    var conversationID: UUID
    /// The conversation before this turn, oldest first. The generator gets
    /// all of it; context building gets the last 8 lines including this turn.
    var history: [PersonalAIChatMessage]
    /// Memory on and this conversation not marked "do not remember" — fixed
    /// at the start of the turn, exactly as the user message records it.
    var eligibleForMemory: Bool
    /// Passed to `PersonalAIContextRequest.offersUnmatchedRecentNotes`. AI
    /// Chat: `false` (unchanged). G2: `true`, as its Ask AI path always had.
    var offersUnmatchedRecentNotes: Bool = false
    /// Whether this turn's conversation becomes the one AI Chat reopens.
    /// G2 writes into its own "Even G2" conversation with `false`.
    var makesConversationCurrent: Bool = true
    /// Which surface asked — diagnostics only.
    var source: JarvisTurnSource = .chat
}

/// The surface a turn came from. Diagnostics only — it never changes how a
/// turn is processed (that is what the other `JarvisTurnInput` fields are for).
enum JarvisTurnSource: String, Sendable {
    case chat
    case g2
}

/// Observable moments of a turn, in the order they happen, so a surface can
/// update its UI at the same points (user message visible before
/// generation; reply visible and idle before passive extraction).
enum JarvisTurnEvent {
    case userMessageRecorded(PersonalAIChatMessage)
    case commandNote(String)
    case assistantMessageRecorded(PersonalAIChatMessage)
    /// The reply is persisted; `provider` is `nil` when no model was asked
    /// (a photo turn).
    case replyCompleted(provider: PersonalAIGenerationResult.Provider?)
    case generationFailed(userFacingMessage: String)
}

struct JarvisTurnResult {
    var userMessage: PersonalAIChatMessage
    /// `nil` when generation failed.
    var assistantMessage: PersonalAIChatMessage?
    var provider: PersonalAIGenerationResult.Provider?
    /// Whether memory/history work happened that cloud sync should pick up.
    var requestsBackgroundSync: Bool
}

/// **The one Personal AI turn path.** Explicit memory commands → context
/// (`PersonalAIContextBuilding`) → generation (`PersonalAIModelProviding`,
/// with its own fallback tiers) → conversation history → passive memory
/// extraction + merge + style learning. AI Chat (`PersonalAIService.send`)
/// and G2 statements (`PersonalAIService.rememberG2Statement`) both run
/// through the single instance `PersonalAIService` owns, so there is exactly
/// one implementation of each stage — and one write of each message and
/// fact per turn.
///
/// Phase 1 of the JARVIS shared core: moved verbatim out of
/// `PersonalAIService`, behaviour unchanged. iPhone Voice and G2 questions
/// are expected to call `respond(to:…)` with their own `surface`.
@MainActor
final class JarvisTurnPipeline {
    private let store: any PersonalMemoryStore
    private let contextBuilder: any PersonalAIContextBuilding
    private let modelProvider: any PersonalAIModelProviding
    private let conversationStore: any PersonalAIConversationStore
    private let commandProcessor: MemoryCommandProcessor
    private let extractor: any MemoryExtracting
    private let merger: MemoryMerger
    private let styleLearner: StyleProfileLearner

    init(
        store: any PersonalMemoryStore,
        contextBuilder: any PersonalAIContextBuilding,
        modelProvider: any PersonalAIModelProviding,
        conversationStore: any PersonalAIConversationStore,
        commandProcessor: MemoryCommandProcessor,
        extractor: any MemoryExtracting,
        merger: MemoryMerger,
        styleLearner: StyleProfileLearner
    ) {
        self.store = store
        self.contextBuilder = contextBuilder
        self.modelProvider = modelProvider
        self.conversationStore = conversationStore
        self.commandProcessor = commandProcessor
        self.extractor = extractor
        self.merger = merger
        self.styleLearner = styleLearner
    }

    /// Runs one turn end to end. `isMemoryEnabled` is read at each point
    /// the memory switch matters (commands, extraction), so a toggle during
    /// generation is honoured exactly as before.
    @discardableResult
    func respond(
        to input: JarvisTurnInput,
        isMemoryEnabled: () -> Bool,
        onEvent: (JarvisTurnEvent) -> Void = { _ in }
    ) async -> JarvisTurnResult {
        let text = input.text
        let conversationID = input.conversationID

        let userMessage = PersonalAIChatMessage(
            role: .user,
            text: text,
            eligibleForMemory: input.eligibleForMemory,
            attachments: input.attachments
        )
        onEvent(.userMessageRecorded(userMessage))
        await conversationStore.append(userMessage, conversationID: conversationID, makeCurrent: input.makesConversationCurrent)

        // 1. Apply memory commands in this message (explicit current-instruction tier).
        //    With memory globally disabled, nothing new is stored — a
        //    command is acknowledged as ignored rather than silently saved.
        //    Safe to run unconditionally even with empty text (a photo-only
        //    turn) — every consumer here already treats "" as "no command".
        if isMemoryEnabled() {
            let outcomes = await commandProcessor.process(
                message: text,
                conversationID: conversationID,
                messageID: userMessage.id,
                store: store
            )
            if let note = outcomes.last?.summary { onEvent(.commandNote(note)) }
        } else if !CommandInterpreter().interpret(text).isEmpty {
            onEvent(.commandNote("Memory is off — nothing was saved."))
        }

        // Phase B: an attached image is not understood by any provider yet.
        // Text-based command processing above already ran; passive
        // extraction/style-learning below still runs on whatever caption
        // text came with the photo.
        if !input.attachments.isEmpty {
            let notice = HeuristicPersonalAIModelProvider.photoReceivedNotice(forMessageLanguage: text)
            let assistantMessage = PersonalAIChatMessage(role: .assistant, text: notice)
            onEvent(.assistantMessageRecorded(assistantMessage))
            await conversationStore.append(assistantMessage, conversationID: conversationID, makeCurrent: input.makesConversationCurrent)
            onEvent(.replyCompleted(provider: nil))
            if userMessage.eligibleForMemory {
                await extractAndMerge(userMessage: userMessage, assistantMessage: assistantMessage, conversationID: conversationID, memoryEnabled: isMemoryEnabled())
                await learnStyle(from: text)
            }
            return JarvisTurnResult(userMessage: userMessage, assistantMessage: assistantMessage, provider: nil, requestsBackgroundSync: true)
        }

        // 2. Build personalization context.
        let context = await contextBuilder.buildContext(PersonalAIContextRequest(
            surface: input.surface,
            userMessage: text,
            recentConversation: Self.recentConversationLines(input.history + [userMessage]),
            conversationID: conversationID,
            offersUnmatchedRecentNotes: input.offersUnmatchedRecentNotes
        ))

        // 3. Generate. A personal fact stated in this message ("Я 170 см
        //    ростом") is named to the generator so it acknowledges it — the
        //    fact itself is still written once, by step 4, after the reply.
        //    Only when step 4 will run with memory on: never "remembered"
        //    for a conversation marked "do not remember" or memory off.
        //    AI Chat only: G2 turns keep their own answer behaviour.
        let statedPersonalFacts: [String]
        if input.source == .chat, userMessage.eligibleForMemory, isMemoryEnabled(),
           !(await store.excludedConversationIDs()).contains(conversationID),
           let fact = HeuristicMemoryExtractor.statedPersonalFact(in: text) {
            statedPersonalFacts = [fact]
        } else {
            statedPersonalFacts = []
        }
        do {
            let result = try await modelProvider.generate(PersonalAIGenerationRequest(
                personalContext: context,
                messages: input.history,
                userMessage: text,
                statedPersonalFacts: statedPersonalFacts
            ))
            let assistantMessage = PersonalAIChatMessage(role: .assistant, text: result.text)
            onEvent(.assistantMessageRecorded(assistantMessage))
            await conversationStore.append(assistantMessage, conversationID: conversationID, makeCurrent: input.makesConversationCurrent)
            onEvent(.replyCompleted(provider: result.provider))

            // Success-path diagnostic — content-free: which provider actually
            // answered, whether memory was on, and the builder's own
            // content-free trace (already just section names / counts, e.g.
            // "retrieved=1/5", "knownProfile=1") — never user text, memory
            // content, or the assembled system prompt. Lets a physical-device
            // failure be distinguished as "nothing retrieved" vs "retrieved
            // but the provider still didn't use it" without reading personal
            // data.
            DiagnosticTrace.log(
                Self.logTag(input.source),
                "success messageID=\(userMessage.id) turnHash=\(DiagnosticTrace.safeHash(text)) turnLen=\(text.count) "
                    + "provider=\(result.provider.rawValue) respHash=\(DiagnosticTrace.safeHash(result.text)) respLen=\(result.text.count) "
                    + "ctxHash=\(DiagnosticTrace.safeHash(context.systemPromptText)) ctxLen=\(context.systemPromptText.count) "
                    + "historyCount=\(input.history.count) memoryEnabled=\(isMemoryEnabled() ? "yes" : "no") "
                    + "statedPersonalFacts=\(statedPersonalFacts.count) "
                    + "factsToGenerator=\(context.relevantMemories.count) "
                    + "\(context.buildTrace.joined(separator: " "))"
            )

            // 4. Passive extraction — only for eligible turns. This runs
            //    after the response is already visible (Phase 1 ordering),
            //    and cloud sync fires only after extraction, so neither ever
            //    delays the chat (§22/§24).
            if userMessage.eligibleForMemory {
                await extractAndMerge(userMessage: userMessage, assistantMessage: assistantMessage, conversationID: conversationID, memoryEnabled: isMemoryEnabled())
                await learnStyle(from: text)
            }
            return JarvisTurnResult(userMessage: userMessage, assistantMessage: assistantMessage, provider: result.provider, requestsBackgroundSync: true)
        } catch let error as PersonalAIError {
            onEvent(.generationFailed(userFacingMessage: error.userFacingMessage))
            DiagnosticTrace.log(Self.logTag(input.source), "generationFailed turnHash=\(DiagnosticTrace.safeHash(text)) errorType=\(type(of: error))")
        } catch {
            onEvent(.generationFailed(userFacingMessage: PersonalAIError.generationFailed("\(type(of: error))").userFacingMessage))
            DiagnosticTrace.log(Self.logTag(input.source), "generationFailed turnHash=\(DiagnosticTrace.safeHash(text)) errorType=\(type(of: error))")
        }

        // The user's message is already saved; what it says is still worth
        // remembering when no reply could be generated for it.
        guard userMessage.eligibleForMemory else {
            return JarvisTurnResult(userMessage: userMessage, assistantMessage: nil, provider: nil, requestsBackgroundSync: false)
        }
        await extractAndMerge(userMessage: userMessage, assistantMessage: nil, conversationID: conversationID, memoryEnabled: isMemoryEnabled())
        return JarvisTurnResult(userMessage: userMessage, assistantMessage: nil, provider: nil, requestsBackgroundSync: true)
    }

    /// A statement told to Personal AI outside a chat transcript (G2): the
    /// same command + passive extraction + merge stages as a chat turn, into
    /// the same store, under `conversationID` as provenance. No reply is
    /// generated and nothing is added to conversation history. Skipped
    /// entirely while memory is globally disabled. Returns whether the
    /// statement was processed.
    @discardableResult
    func ingestStatement(_ rawText: String, conversationID: UUID, isMemoryEnabled: () -> Bool) async -> Bool {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        guard await store.isMemoryEnabledGlobally() else {
            AppLogger.personalAI.notice("G2_MEMORY_INGEST outcome=skipped reason=memoryDisabled")
            return false
        }
        let message = PersonalAIChatMessage(conversationID: conversationID, role: .user, text: text, eligibleForMemory: true)
        let before = await store.allMemories().count
        _ = await commandProcessor.process(message: text, conversationID: conversationID, messageID: message.id, store: store)
        await extractAndMerge(userMessage: message, assistantMessage: nil, conversationID: conversationID, memoryEnabled: isMemoryEnabled())
        let after = await store.allMemories().count
        DiagnosticTrace.log("G2_MEMORY_INGEST", "outcome=processed inputLen=\(text.count) recordsBefore=\(before) recordsAfter=\(after)")
        AppLogger.personalAI.notice("G2_MEMORY_INGEST outcome=processed recordsBefore=\(before, privacy: .public) recordsAfter=\(after, privacy: .public)")
        return true
    }

    // MARK: - Internals

    /// AI Chat keeps its existing `PERSONAL_AI_CHAT` trace tag.
    static func logTag(_ source: JarvisTurnSource) -> String {
        switch source {
        case .chat: return "PERSONAL_AI_CHAT"
        case .g2: return "PERSONAL_AI_G2"
        }
    }

    static func recentConversationLines(_ messages: [PersonalAIChatMessage]) -> [String] {
        messages.suffix(8).map { "\($0.role == .user ? "You" : "AI"): \($0.text)" }
    }

    private func extractAndMerge(userMessage: PersonalAIChatMessage, assistantMessage: PersonalAIChatMessage?, conversationID: UUID, memoryEnabled: Bool) async {
        let exchange = PersonalAIExchange(
            conversationID: conversationID,
            surface: .personalChat,
            userText: userMessage.text,
            assistantText: assistantMessage?.text,
            userMessageID: userMessage.id,
            assistantMessageID: assistantMessage?.id
        )
        let existing = await store.allMemories()
        let excluded = await store.excludedConversationIDs()
        var candidates = await extractor.extract(
            from: exchange,
            existing: existing,
            excludedConversationIDs: excluded,
            memoryEnabled: memoryEnabled
        )
        // Nothing fact-shaped: keep the statement itself as searchable
        // conversation context (see `HeuristicMemoryExtractor.archiveCandidate`)
        // under the same memory-enabled / excluded-conversation rules.
        if candidates.isEmpty, memoryEnabled, !excluded.contains(conversationID),
           let archived = HeuristicMemoryExtractor.archiveCandidate(for: exchange) {
            candidates.append(archived)
        }
        #if DEBUG
        var mergeOutcomes: [String] = []
        var storeWrites = 0
        var writtenIDs: [UUID] = []
        #endif
        for candidate in candidates {
            let current = await store.allMemories()
            let decision = merger.reconcile(candidate: candidate, against: current)
            #if DEBUG
            switch decision {
            case .create: mergeOutcomes.append("create"); storeWrites += 1
            case .duplicate: mergeOutcomes.append("duplicate"); storeWrites += 1
            case .mergeInto: mergeOutcomes.append("mergeInto"); storeWrites += 1
            case .supersede: mergeOutcomes.append("supersede"); storeWrites += 1
            case .reject: mergeOutcomes.append("reject")
            }
            switch decision {
            case .create(let record): writtenIDs.append(record.id)
            case .duplicate(_, let refreshed): writtenIDs.append(refreshed.id)
            case .mergeInto(_, let merged): writtenIDs.append(merged.id)
            case .supersede(_, let newRecord): writtenIDs.append(newRecord.id)
            case .reject: break
            }
            #endif
            switch decision {
            case .create(let record):
                await store.upsert([record])
            case .duplicate(_, let refreshed):
                await store.upsert([refreshed])
            case .mergeInto(_, let merged):
                await store.upsert([merged])
            case .supersede(let supersededID, let newRecord):
                await store.upsert([newRecord])
                if let old = current.first(where: { $0.id == supersededID }) {
                    var updated = old.touched()
                    updated.status = .superseded
                    updated.supersededByID = newRecord.id
                    await store.upsert([updated])
                }
            case .reject(let reason):
                DiagnosticTrace.log("PERSONAL_AI_MEMORY", "candidate rejected: \(reason)")
            }
        }
        // All builds, content-free: proves a Chat (or G2) statement produced a
        // stored record — the first hop of "Chat fact → G2 answer".
        AppLogger.personalAI.notice("PERSONAL_AI_MEMORY_EXTRACT source=\(conversationID == PersonalAIService.g2ConversationID ? "g2" : "chat", privacy: .public) candidates=\(candidates.count, privacy: .public) categories=\(candidates.map { $0.record.category.rawValue }.joined(separator: ","), privacy: .public)")
        #if DEBUG
        // PRODUCTION RUNTIME INVESTIGATION (diagnostic question 1: "Does the
        // persisted memory store contain an active memory record after the
        // first chat?"). Content-free: counts only, taken right after this
        // exchange's extraction/merge has fully applied to `store`, so the
        // NEXT physical run answers directly whether a record actually
        // landed in the store this turn — independent of whether a LATER
        // session can load it back (that's `PERSONAL_AI_MEMORY_LOAD`, in
        // `LocalPersonalMemoryStore.ensureLoaded()`).
        let afterMemories = await store.allMemories()
        DiagnosticTrace.log(
            "PERSONAL_AI_MEMORY_EXTRACT",
            "invoked=yes source=userTurn inputLen=\(userMessage.text.count) "
                + "candidatesExtracted=\(candidates.count) categories=\(candidates.map { $0.record.category.rawValue }) merge=[\(mergeOutcomes.joined(separator: ","))] "
                + "storeWriteAttempted=\(storeWrites > 0 ? "yes" : "no") storeWrites=\(storeWrites) "
                + "totalMemoriesBefore=\(existing.count) totalMemoriesAfter=\(afterMemories.count) "
                + "activeAfter=\(afterMemories.filter { $0.status == .active }.count) "
                + "recordIDs=\(writtenIDs.map(\.uuidString)) "
                + "inStoreAfterWrite=\(writtenIDs.allSatisfy { id in afterMemories.contains { $0.id == id } } ? "yes" : "no") "
                + "storeID=\(ObjectIdentifier(store as AnyObject))"
        )
        #endif
    }

    private func learnStyle(from text: String) async {
        let profile = await store.styleProfile()
        let updated = styleLearner.observing(userMessage: text, in: profile)
        if updated != profile {
            await store.updateStyleProfile(updated)
        }
    }
}
