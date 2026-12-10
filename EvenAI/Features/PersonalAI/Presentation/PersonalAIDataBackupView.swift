import SwiftUI

/// Settings → Personal AI → Data & Backup (§25).
///
/// **Honesty first (§16):** the UI's wording is driven by
/// `PersonalAIService.cloudEnvironment`. Today a shipping build is
/// `.notConfigured` — no external provider — so this screen says exactly
/// that and offers only what is genuinely available: on-device encrypted
/// storage plus Export / local Backup files. It never says "synced" or
/// "backed up to the cloud" unless a real provider is `.connected`.
struct PersonalAIDataBackupView: View {
    @Environment(PersonalAIService.self) private var personalAI
    @State private var isImporting = false
    @State private var importMessage: String?
    @State private var showDeleteCloudConfirm = false
    @State private var showDeleteAccountConfirm = false
    @State private var showDeleteCloudBackupConfirm = false
    @State private var busy = false

    // R2 Durability V1 — recovery protection
    @State private var showReplaceRecoveryConfirm = false
    @State private var showRecoveryRestorePrompt = false
    @State private var recoveryCodeInput = ""
    @State private var recoveryMessage: String?

    // Stage B — Sign in with Apple
    @State private var appleIdentityMessage: String?

    /// SwiftUI reliably presents only ONE `.sheet` per view. The recovery-code
    /// sheet and the export-share sheet are therefore driven by this single
    /// enum + one `.sheet(item:)` — two separate `.sheet` modifiers on the
    /// same `List` is exactly why "Create Recovery Code" appeared to do
    /// nothing on device (the state flipped, no sheet showed).
    private enum ActiveSheet: Identifiable {
        case recoveryCode(PersonalAIRecoveryCode)
        case exportReady(URL)
        var id: String {
            switch self {
            case .recoveryCode(let code): return "recovery-\(code.keyFingerprint)"
            case .exportReady(let url): return "export-\(url.lastPathComponent)"
            }
        }
    }
    @State private var activeSheet: ActiveSheet?

    private var env: PersonalCloudEnvironment { personalAI.cloudEnvironment }

    var body: some View {
        List {
            environmentSection
            if env != .notConfigured { syncSection }
            if env != .notConfigured { statusSection }
            recoveryProtectionSection
            if personalAI.appleIdentityStatus != .unavailable { appleIdentitySection }
            exportSection
            backupSection
            dangerSection
        }
        .navigationTitle("Memory & Cloud")
        .navigationBarTitleDisplayMode(.inline)
        .task { await personalAI.open() }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .recoveryCode(let code):
                RecoveryCodeSheet(code: code) {
                    Task { await personalAI.acknowledgeRecoveryCodeSaved() }
                }
            case .exportReady(let url):
                VStack(spacing: 16) {
                    Text("Export ready").font(.headline)
                    Text(url.lastPathComponent).font(.footnote).foregroundStyle(.secondary)
                    ShareLink(item: url)
                    Button("Done") { activeSheet = nil }
                }
                .padding()
                .presentationDetents([.medium])
            }
        }
        .alert("Replace recovery code?", isPresented: $showReplaceRecoveryConfirm) {
            Button("Replace", role: .destructive) {
                Task {
                    busy = true
                    if let code = await personalAI.rotateRecoveryKey() { activeSheet = .recoveryCode(code) }
                    else { recoveryMessage = personalAI.recoveryError ?? "Couldn't create a recovery code. Try again." }
                    busy = false
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your old recovery code will stop protecting new backups. Make sure you save the new one.")
        }
        .alert("Restore using recovery code", isPresented: $showRecoveryRestorePrompt) {
            TextField("EARK2-XXXX-XXXX-…", text: $recoveryCodeInput)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
            Button("Restore") {
                Task {
                    busy = true
                    let outcome = await personalAI.restoreUsingRecoveryCode(recoveryCodeInput)
                    recoveryCodeInput = ""
                    recoveryMessage = Self.message(for: outcome)
                    busy = false
                }
            }
            Button("Cancel", role: .cancel) { recoveryCodeInput = "" }
        } message: {
            Text("Enter the recovery code you saved. This replaces the Personal AI memory currently on this device with the backup.")
        }
        .alert("Recovery", isPresented: Binding(get: { recoveryMessage != nil }, set: { if !$0 { recoveryMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(recoveryMessage ?? "") }
        .alert("Apple ID", isPresented: Binding(get: { appleIdentityMessage != nil }, set: { if !$0 { appleIdentityMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(appleIdentityMessage ?? "") }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { return }
            Task {
                busy = true
                switch await personalAI.importBackup(from: url) {
                case .success(let r): importMessage = "Restored \(r.memoriesImported) memories, \(r.messagesImported) messages."
                case .failure(let e): importMessage = e.userFacingMessage
                }
                busy = false
            }
        }
        .alert("Import", isPresented: Binding(get: { importMessage != nil }, set: { if !$0 { importMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(importMessage ?? "") }
    }

    // MARK: Sections

    @ViewBuilder private var environmentSection: some View {
        Section {
            LabeledContent("Personal AI Cloud", value: env.displayName)
        } footer: {
            switch env {
            case .notConfigured:
                Text("Personal AI Cloud isn't set up. Your memory is stored **only on this device**, encrypted. It will **not** survive losing or erasing this iPhone. To keep a copy elsewhere, use Export or create a Backup file below.")
            case .simulated:
                Text("⚠️ Simulated cloud — development build only. The \"server\" is in memory: data here does **not** survive an app relaunch, a reinstall, or device loss. This is for testing the sync flow, not real durability.")
            case .connected:
                Text("Your Personal AI memory is synced to the cloud and restored automatically on a new device after you sign in.")
            }
        }
    }

    @ViewBuilder private var syncSection: some View {
        Section {
            Toggle("Cloud Sync", isOn: Binding(
                get: { personalAI.cloudSyncEnabled },
                set: { v in Task { await personalAI.setCloudSyncEnabled(v) } }
            ))
            .disabled(!personalAI.isAuthenticated)
            Button {
                Task { busy = true; _ = await personalAI.syncNow(); busy = false }
            } label: {
                Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(!personalAI.cloudSyncEnabled || busy)
            Button {
                Task { busy = true; _ = await personalAI.restoreFromCloud(); busy = false }
            } label: {
                Label("Restore from Cloud", systemImage: "icloud.and.arrow.down")
            }
            .disabled(!personalAI.isAuthenticated || busy)
        } footer: {
            if !personalAI.isAuthenticated {
                Text("Sign in to enable cloud sync.")
            }
        }
    }

    @ViewBuilder private var statusSection: some View {
        Section("Status") {
            statusRow("Last synced", value: relative(personalAI.lastSyncedAt), status: personalAI.syncStatus)
            LabeledContent("Pending changes", value: "\(personalAI.pendingSyncCount)")
            statusRow("Last backup", value: relative(personalAI.lastBackupAt), status: personalAI.backupStatus)
        }
    }

    // MARK: R2 Durability V1 — Recovery Protection

    @ViewBuilder private var recoveryProtectionSection: some View {
        Section {
            switch personalAI.recoveryProtection {
            case .notSignedIn:
                // V1: effectively unreachable — the device's own Keychain
                // identity keys recovery, no account needed. Kept as a
                // defensive branch (e.g. Keychain unavailable); the button
                // still explains itself rather than silently no-op'ing.
                LabeledContent("Recovery code", value: "Unavailable")
                createRecoveryCodeButton
            case .notSetUp:
                LabeledContent("Recovery code", value: "Not set up")
                createRecoveryCodeButton
                // Available even with no local key — a fresh install / a
                // post-wipe device recovering from a saved code.
                restoreUsingRecoveryButton
            case .active(_, let acknowledged):
                LabeledContent("Recovery code") {
                    Label(acknowledged ? "Active" : "Save your code",
                          systemImage: acknowledged ? "checkmark.shield" : "exclamationmark.triangle.fill")
                        .foregroundStyle(acknowledged ? .green : .orange)
                        .labelStyle(.titleAndIcon)
                }
                if !acknowledged {
                    Button {
                        Task {
                            busy = true
                            if let code = await personalAI.currentRecoveryKeyForDisplay() { activeSheet = .recoveryCode(code) }
                            else { recoveryMessage = "No recovery code is stored on this device." }
                            busy = false
                        }
                    } label: {
                        Label("Show Recovery Code", systemImage: "key.horizontal")
                    }.disabled(busy)
                    .accessibilityIdentifier("recovery.showCode")
                    Button { Task { await personalAI.acknowledgeRecoveryCodeSaved() } } label: {
                        Label("I've Saved My Recovery Code", systemImage: "checkmark.circle")
                    }
                }
                Button { showReplaceRecoveryConfirm = true } label: {
                    Label("Replace Recovery Code", systemImage: "arrow.triangle.2.circlepath")
                }.disabled(busy)
                restoreUsingRecoveryButton
            }
        } header: {
            Text("Recovery Protection")
        } footer: {
            Text("Your recovery code is the **only** way to restore your Personal AI memory on a new phone or after deleting the app. EvenAI cannot recover it for you. Save it somewhere safe — a password manager, or written down.")
        }
    }

    @ViewBuilder private var createRecoveryCodeButton: some View {
        Button {
            DiagnosticTrace.log("PERSONAL_AI_RECOVERY", "createCode stage=buttonTapped")
            Task {
                busy = true
                if let code = await personalAI.setUpRecoveryProtection() {
                    activeSheet = .recoveryCode(code)
                } else {
                    recoveryMessage = personalAI.recoveryError ?? "Couldn't create a recovery code. Try again."
                }
                busy = false
            }
        } label: {
            Label("Create Recovery Code", systemImage: "key.horizontal")
        }
        .disabled(busy)
        .accessibilityIdentifier("recovery.createCode")
    }

    @ViewBuilder private var restoreUsingRecoveryButton: some View {
        Button {
            recoveryCodeInput = ""
            showRecoveryRestorePrompt = true
        } label: {
            Label("Restore Using Recovery Code", systemImage: "arrow.uturn.backward.circle")
        }.disabled(busy)
    }

    private static func message(for outcome: PersonalAIRecoveryRestoreOutcome) -> String {
        switch outcome {
        case .restored(let m, let msgs): return "Restored \(m) memories and \(msgs) messages."
        case .invalidCode: return "That recovery code isn't valid. Check it and try again."
        case .codeDoesNotMatchBackup: return "That recovery code doesn't match your latest backup."
        case .noBackupFound: return "No backup was found for this recovery code."
        case .ownerMismatch: return "That backup belongs to a different recovery code."
        case .backupUnreadable: return "The backup could not be read. It may be incomplete or damaged."
        case .notSignedIn: return "Personal AI isn't ready yet. Try again in a moment."
        }
    }

    // MARK: Stage B — Sign in with Apple (optional identity-linking convenience)
    //
    // Hidden entirely (never shown greyed-out, never an error) whenever
    // `personalAI.appleIdentityStatus == .unavailable` — see this file's
    // `body`. Never implies Apple sign-in is required: the wording always
    // frames it as an optional convenience layered on top of Recovery Code,
    // never a replacement for it. Never resurrects "Create Account"/"Sign
    // In" — this is a materially different action (linking an already-usable
    // app's backup identity), with no shared copy or identifiers with the
    // removed legacy auth screens.

    @ViewBuilder private var appleIdentitySection: some View {
        Section {
            switch personalAI.appleIdentityStatus {
            case .unavailable:
                EmptyView() // never reached — the section itself is hidden
            case .notLinked:
                LabeledContent("Apple ID", value: "Not linked")
                linkAppleIDButton
            case .linked:
                LabeledContent("Apple ID") {
                    Label("Linked", systemImage: "checkmark.circle")
                        .foregroundStyle(.green)
                        .labelStyle(.titleAndIcon)
                }
                Button(role: .destructive) {
                    Task { await personalAI.unlinkAppleIdentity() }
                } label: {
                    Label("Unlink Apple ID", systemImage: "xmark.circle")
                }
                .disabled(busy)
                .accessibilityIdentifier("appleIdentity.unlink")
            case .credentialRevoked:
                LabeledContent("Apple ID") {
                    Label("Needs renewing", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .labelStyle(.titleAndIcon)
                }
                linkAppleIDButton
            }
        } header: {
            Text("Apple ID")
        } footer: {
            Text("Linking your Apple ID makes it easier to reconnect on a new iPhone. Your recovery code still works on its own and is required if you ever lose access to your Apple ID.")
        }
    }

    @ViewBuilder private var linkAppleIDButton: some View {
        Button {
            Task {
                busy = true
                _ = await personalAI.linkAppleIdentity()
                if let error = personalAI.appleIdentityError, !error.isEmpty { appleIdentityMessage = error }
                busy = false
            }
        } label: {
            Label("Link Apple ID", systemImage: "apple.logo")
        }
        .disabled(busy)
        .accessibilityIdentifier("appleIdentity.link")
    }

    @ViewBuilder private var exportSection: some View {
        Section {
            exportButton("Export All Personal AI Data", .everything)
            exportButton("Export Memories & Rules", .memoriesOnly)
            exportButton("Export Conversations", .conversationsOnly)
        } header: {
            Text("Export")
        } footer: {
            Text("A portable JSON file you can read without EvenAI and re-import on any device. Contains your memories, rules, style, and conversations — never passwords or tokens.")
        }
    }

    @ViewBuilder private var backupSection: some View {
        Section {
            Button {
                Task { busy = true; _ = await personalAI.backupNow(); busy = false }
            } label: {
                Label("Create Backup File", systemImage: "externaldrive.badge.plus")
            }.disabled(busy)
            Button {
                isImporting = true
            } label: {
                Label("Restore from Backup File", systemImage: "arrow.uturn.backward.circle")
            }.disabled(busy)
        } header: {
            Text("Backup")
        } footer: {
            Text("Backup files are AES-256 encrypted on this device before they are written. \(env == .connected ? "They are also uploaded to independent storage." : "They are stored in this app's container — move a copy somewhere safe (iCloud Drive, a computer) for real protection against device loss.")")
        }
    }

    @ViewBuilder private var dangerSection: some View {
        Section {
            if personalAI.cloudProvidesDurability || env == .simulated {
                Button(role: .destructive) { showDeleteCloudConfirm = true } label: {
                    Label("Delete Cloud Data", systemImage: "trash")
                }
            }
            if personalAI.recoveryProtection.isActive {
                Button(role: .destructive) { showDeleteCloudBackupConfirm = true } label: {
                    Label("Delete Cloud Backup", systemImage: "trash.slash")
                }.disabled(busy)
            }
            Button(role: .destructive) { showDeleteAccountConfirm = true } label: {
                Label("Delete Personal AI Data", systemImage: "person.crop.circle.badge.xmark")
            }
        } header: {
            Text("Danger Zone")
        } footer: {
            Text(env == .connected
                 ? "Deleting cloud data removes the server copy but keeps this device's data. Deleting all Personal AI data removes memories, rules, conversations, style, and the local encryption key everywhere. Independent backups already made may be retained for up to 30 days per the retention policy."
                 : "Deleting all Personal AI data erases every memory, rule, conversation, style setting, and the local encryption key on this device. Any Export or Backup files you already saved are not touched.")
        }
        .confirmationDialog("Delete all Personal AI data from the cloud?", isPresented: $showDeleteCloudConfirm, titleVisibility: .visible) {
            Button("Delete Cloud Data", role: .destructive) { Task { await personalAI.deleteCloudData() } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Permanently delete all Personal AI data?", isPresented: $showDeleteAccountConfirm, titleVisibility: .visible) {
            Button("Delete Everything", role: .destructive) { Task { await personalAI.deletePersonalAIAccount() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This erases every memory, rule, conversation, and the local encryption key. It cannot be undone.")
        }
        .confirmationDialog("Delete your cloud backup?", isPresented: $showDeleteCloudBackupConfirm, titleVisibility: .visible) {
            Button("Delete Cloud Backup", role: .destructive) { Task { busy = true; _ = await personalAI.deleteCloudBackup(); busy = false } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes every off-device backup for this account. The Personal AI memory on this device is NOT affected.")
        }
    }

    // MARK: Helpers

    private func exportButton(_ title: String, _ selection: ExportSelection) -> some View {
        Button {
            Task {
                busy = true
                if let url = await personalAI.exportData(selection) { activeSheet = .exportReady(url) }
                busy = false
            }
        } label: {
            Label(title, systemImage: "square.and.arrow.up")
        }.disabled(busy)
    }

    private func statusRow(_ label: String, value: String, status: PersonalCloudOperationStatus) -> some View {
        LabeledContent(label) {
            HStack(spacing: 6) {
                switch status {
                case .running: ProgressView().controlSize(.mini)
                case .failed(let code): Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange); Text(code).font(.caption)
                case .succeeded, .idle: EmptyView()
                }
                Text(value).foregroundStyle(.secondary)
            }
        }
    }

    private func relative(_ date: Date?) -> String {
        guard let date else { return "Never" }
        return date.formatted(.relative(presentation: .named))
    }
}

/// Shows a freshly-generated recovery code **once** so the user can save it.
/// The code is key material: it is held only in this view's lifetime, shown
/// as `.privacySensitive()` text, copied only on an explicit tap, and never
/// logged or persisted by this view. Dismissing without confirming leaves the
/// "Save your code" warning up in the parent.
private struct RecoveryCodeSheet: View {
    let code: PersonalAIRecoveryCode
    let onAcknowledged: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "key.horizontal.fill")
                .font(.largeTitle)
                .foregroundStyle(.tint)
            Text("Your Recovery Code")
                .font(.title2.bold())
            Text("This is the **only** way to restore your Personal AI memory if you lose this phone or delete the app. EvenAI can't recover it for you. Save it now.")
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)

            Text(code.text)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .privacySensitive()
                .padding()
                .frame(maxWidth: .infinity)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))

            Button {
                UIPasteboard.general.string = code.text
                copied = true
            } label: {
                Label(copied ? "Copied" : "Copy Recovery Code", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.bordered)

            Spacer()

            Button {
                onAcknowledged()
                dismiss()
            } label: {
                Text("I've Saved My Recovery Code")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(false)
    }
}
