import Foundation

/// The exact scenarios §12 / §13 demand: a new iPhone, or a reinstall, with
/// **no local database** — authentication plus the cloud snapshot must be
/// enough to reconstruct the whole Personal AI.
///
/// `restoreFromCloud` pulls a full snapshot, validates it, applies it with
/// `.replaceAll`, and sets the sync cursor so the next incremental sync
/// continues cleanly. If the snapshot is unavailable or invalid, local data
/// is left exactly as it was.
struct PersonalAICloudRestoreCoordinator: Sendable {

    private let dataStore: any PersonalDataStore
    private let cloudService: (any PersonalCloudService)?
    private let backupCoordinator: PersonalAIBackupCoordinator?

    init(
        dataStore: any PersonalDataStore,
        cloudService: (any PersonalCloudService)?,
        backupCoordinator: PersonalAIBackupCoordinator? = nil
    ) {
        self.dataStore = dataStore
        self.cloudService = cloudService
        self.backupCoordinator = backupCoordinator
    }

    enum Source: String, Sendable { case cloud, backup, none }

    struct Outcome: Equatable, Sendable {
        var source: Source
        var result: ImportResult
        var succeeded: Bool { result.succeeded }
    }

    /// Try cloud first, then the newest independent backup as a fallback.
    func restore(ownerID: String) async -> Outcome {
        DiagnosticTrace.log("PERSONAL_AI_RESTORE", "RESTORE_START hasCloud=\(cloudService != nil)")

        if let cloudService {
            do {
                let bundle = try await cloudService.snapshot(ownerID: ownerID)
                switch PersonalDataImporter.validate(bundle) {
                case .success(let valid):
                    let result = await dataStore.importBundle(valid, strategy: .replaceAll)
                    await syncCursor(to: valid)
                    if result.succeeded {
                        await dataStore.updateSyncState { $0.needsCloudRestore = false }
                        DiagnosticTrace.log("PERSONAL_AI_RESTORE", "RESTORE_SUCCESS source=cloud counts=\(valid.manifest.counts)")
                        return Outcome(source: .cloud, result: result)
                    }
                case .failure(let error):
                    DiagnosticTrace.log("PERSONAL_AI_RESTORE", "RESTORE_FAILURE source=cloud code=\(error.code)")
                }
            } catch {
                DiagnosticTrace.log("PERSONAL_AI_RESTORE", "RESTORE_FAILURE source=cloud code=\(PersonalAISyncEngine.code(for: error))")
            }
        }

        if let backupCoordinator {
            switch await backupCoordinator.loadLatestBackupBundle() {
            case .success(let bundle):
                let result = await dataStore.importBundle(bundle, strategy: .replaceAll)
                if result.succeeded {
                    DiagnosticTrace.log("PERSONAL_AI_RESTORE", "RESTORE_SUCCESS source=backup counts=\(bundle.manifest.counts)")
                    return Outcome(source: .backup, result: result)
                }
            case .failure(let error):
                DiagnosticTrace.log("PERSONAL_AI_RESTORE", "RESTORE_FAILURE source=backup code=\(error.code)")
            }
        }

        return Outcome(source: .none, result: .failed)
    }

    /// **R2 Durability V1 — recovery-code restore.** The exact new-iPhone /
    /// reinstall path: identity is established (the account is signed in),
    /// the user supplies their recovery code, and the newest off-device
    /// backup is fetched, decrypted **locally** with the recovery key,
    /// validated (integrity / owner / schema), and imported with
    /// `.replaceAll`. Nothing local is touched until validation passes, so a
    /// wrong code / wrong account / corruption is inert.
    ///
    /// Distinct from `restore(ownerID:)` (which tries a `PersonalCloudService`
    /// snapshot first): this is *only* the independent-backup path, with a
    /// recovery key, for a device that has no `SymmetricKeyStore` key for
    /// these backups.
    func restoreFromBackup(recovery: PersonalAIRecoveryIdentity) async -> PersonalAIRecoveryRestoreOutcome {
        guard let backupCoordinator else { return .backupUnreadable }
        DiagnosticTrace.log("PERSONAL_AI_RESTORE", "RECOVERY_RESTORE_START")

        switch await backupCoordinator.loadLatestBackupBundle(using: recovery.recoveryKey) {
        case .success(let bundle):
            guard Self.bundleOwnerMatches(bundle, ownerID: recovery.ownerID) else {
                DiagnosticTrace.log("PERSONAL_AI_RESTORE", "RECOVERY_RESTORE_FAILURE code=ownerMismatch")
                return .ownerMismatch
            }
            let result = await dataStore.importBundle(bundle, strategy: .replaceAll)
            guard result.succeeded else {
                DiagnosticTrace.log("PERSONAL_AI_RESTORE", "RECOVERY_RESTORE_FAILURE code=importFailed")
                return .backupUnreadable
            }
            await syncCursor(to: bundle)
            await dataStore.updateSyncState { $0.needsCloudRestore = false }
            DiagnosticTrace.log("PERSONAL_AI_RESTORE", "RECOVERY_RESTORE_SUCCESS counts=\(bundle.manifest.counts)")
            return .restored(memories: result.memoriesImported, messages: result.messagesImported)

        case .failure(let error):
            DiagnosticTrace.log("PERSONAL_AI_RESTORE", "RECOVERY_RESTORE_FAILURE code=\(error.code)")
            switch error {
            case .notAFile: return .noBackupFound
            case .ownerMismatch: return .ownerMismatch
            case .corrupt: return .codeDoesNotMatchBackup   // the newest object would not open with this key
            default: return .backupUnreadable
            }
        }
    }

    private static func bundleOwnerMatches(_ bundle: PersonalDataBundle, ownerID: String) -> Bool {
        guard let bundleOwner = bundle.manifest.ownerID, !bundleOwner.isEmpty else { return true }
        return bundleOwner == ownerID
    }

    private func syncCursor(to bundle: PersonalDataBundle) async {
        // The snapshot's records already carry server revisions; set the
        // cursor to the highest so the first incremental pull only fetches
        // newer changes.
        let maxRevision = max(
            bundle.memory.records.map(\.revision).max() ?? 0,
            bundle.memory.rules.map(\.revision).max() ?? 0,
            bundle.conversations.map(\.revision).max() ?? 0,
            bundle.messages.map(\.revision).max() ?? 0
        )
        await dataStore.updateSyncState { $0.cursor = String(maxRevision) }
    }
}
