import SwiftUI
import PhotosUI

/// The dedicated Personal AI chat. Always opens, retains history, drives
/// `PersonalAIService` (which uses `PersonalAIContextBuilding` +
/// `PersonalAIModelProviding` under the hood). Text + a single photo
/// attachment per turn as of Photo Phase B — see `PersonalAIMessageComposer`
/// and `PersonalAIService.importPhotoAttachment`/`send(_:attachments:)`.
struct PersonalAIChatView: View {
    @Environment(PersonalAIService.self) private var personalAI
    @State private var draft = ""
    @State private var draftAttachment: PersonalAIMessageAttachment?
    @State private var isImportingPhoto = false
    @State private var photoImportErrorMessage: String?
    /// AI Chat navigation-trap fix. Phase B introduced `PhotosPicker` into
    /// the composer alongside the already-active `TextField`; on a
    /// physical device that combination has been observed to leave the
    /// toolbar's "History" tap target unreliable once the keyboard is up,
    /// with no way out short of restarting the app. Explicitly resigning
    /// focus before navigating — rather than relying on whatever the
    /// responder chain happens to be doing when the toolbar item is
    /// tapped — removes that dependency entirely.
    @FocusState private var isComposerFocused: Bool
    /// Drives `.navigationDestination(isPresented:)` below. A `Button`
    /// setting this explicitly (rather than a `NavigationLink` reacting to
    /// the current responder-chain state) makes "dismiss keyboard, then
    /// push History" a deterministic, code-driven sequence.
    @State private var isHistoryPresented = false

    var body: some View {
        VStack(spacing: 0) {
            messagesList
                // Standard iOS affordance: dragging the message list down
                // dismisses the keyboard interactively, exactly like
                // Messages/Mail — does not depend on any button's touch
                // handling, so it keeps working even in the scenario the
                // physical-retest forensic investigation is chasing (the
                // in-hierarchy toolbar's own tap routing being suspect).
                .scrollDismissesKeyboard(.interactively)
                // A plain tap anywhere on the message list also resigns
                // focus — the other standard "tap outside to dismiss"
                // affordance. `.contentShape` first so an empty area (not
                // just a message bubble) is tappable.
                .contentShape(Rectangle())
                .onTapGesture { isComposerFocused = false }
            Divider()
            footer
            if let photoImportErrorMessage {
                banner(text: photoImportErrorMessage, systemImage: "exclamationmark.triangle", tint: .orange)
            }
            PersonalAIMessageComposer(
                text: $draft,
                isSending: personalAI.status == .thinking,
                draftAttachment: draftAttachment,
                isImportingPhoto: isImportingPhoto,
                isFocused: $isComposerFocused,
                onPickPhoto: { item in Task { await handlePhotoPick(item) } },
                onRemoveAttachment: { Task { await removeDraftAttachment() } },
                onSend: {
                    let text = draft
                    let attachments = draftAttachment.map { [$0] } ?? []
                    draft = ""
                    draftAttachment = nil
                    Task { await personalAI.send(text, attachments: attachments) }
                }
            )
        }
        .navigationTitle("Personal AI")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // History gets its own, always-visible entry point — "clear
            // access to chat history" — rather than being buried in the
            // overflow menu alongside settings-like toggles. A `Button`
            // (not `NavigationLink`) that explicitly resigns composer focus
            // before pushing — see `isComposerFocused`'s doc comment.
            ToolbarItem(placement: .navigation) {
                Button {
                    #if DEBUG
                    DiagnosticTrace.log("AI_CHAT", "backAction source=historyButton focusBefore=\(isComposerFocused)")
                    #endif
                    isComposerFocused = false
                    isHistoryPresented = true
                } label: {
                    Label("History", systemImage: "clock.arrow.circlepath")
                }
                .accessibilityIdentifier("personalAI.chat.historyButton")
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        #if DEBUG
                        DiagnosticTrace.log("AI_CHAT", "backAction source=newChat focusBefore=\(isComposerFocused)")
                        #endif
                        isComposerFocused = false
                        Task { await personalAI.startNewConversation() }
                    } label: {
                        Label("New Chat", systemImage: "square.and.pencil")
                    }
                    Toggle(isOn: Binding(
                        get: { personalAI.conversationDoNotRemember },
                        set: { v in Task { await personalAI.setConversationDoNotRemember(v) } }
                    )) {
                        Label("Do Not Remember This Conversation", systemImage: "eye.slash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .navigationDestination(isPresented: $isHistoryPresented) {
            PersonalAIConversationHistoryView()
        }
        .task { await personalAI.open() }
        // Physical-retest forensic diagnostic (DEBUG-only via
        // `DiagnosticTrace`) — proves, on the next physical run, whether
        // `isComposerFocused` ever actually flips to `false` at all (a
        // keyboard-accessory "Done" tap, a scroll-to-dismiss, or a
        // tap-outside should all produce a `false` entry here even if the
        // in-hierarchy toolbar button's own tap handling is the part that's
        // broken). No user content — a boolean only.
        .onChange(of: isComposerFocused) { _, focused in
            #if DEBUG
            DiagnosticTrace.log("AI_CHAT", "focus=\(focused)")
            #endif
        }
    }

    @ViewBuilder
    private var messagesList: some View {
        if personalAI.messages.isEmpty {
            EmptyStateView(
                systemImage: "brain.head.profile",
                title: "Your Personal AI",
                subtitle: "Tell it what you're working on, ask for help, or say things like \"remember that…\" or \"from now on…\". It connects new questions to what it already knows."
            )
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: AppMetrics.Spacing.md) {
                        ForEach(personalAI.messages) { message in
                            PersonalAIMessageRow(message: message)
                                .id(message.id)
                        }
                        if personalAI.status == .thinking {
                            TypingIndicatorView()
                                .padding(.leading, AppMetrics.Spacing.sm)
                        }
                    }
                    .padding(AppMetrics.Spacing.md)
                }
                .onChange(of: personalAI.messages.count) {
                    if let last = personalAI.messages.last {
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        if case let .failed(message) = personalAI.status {
            banner(text: message, systemImage: "exclamationmark.triangle", tint: .orange)
        } else if let note = personalAI.lastCommandNote {
            banner(text: note, systemImage: "checkmark.circle", tint: AppColor.accent)
        } else if personalAI.conversationDoNotRemember {
            banner(text: "This conversation won't be remembered.", systemImage: "eye.slash", tint: AppColor.textSecondary)
        } else if !personalAI.memoryEnabled {
            banner(text: "Memory is off — answering from this conversation only.", systemImage: "tray", tint: AppColor.textSecondary)
        }
    }

    private func banner(text: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: AppMetrics.Spacing.sm) {
            Image(systemName: systemImage)
            Text(text).font(.footnote)
            Spacer()
        }
        .foregroundStyle(tint)
        .padding(.horizontal, AppMetrics.Spacing.md)
        .padding(.vertical, AppMetrics.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppColor.secondaryBackground)
    }

    /// Loads the picked item's bytes, imports it via `PersonalAIService`
    /// (validate → downsize → persist locally — see
    /// `PersonalAIImageAttachmentImporter`), and replaces any prior draft.
    /// First version supports exactly one image per message, so picking a
    /// second photo cleanly deletes the first draft's now-abandoned file
    /// rather than accumulating orphans.
    private func handlePhotoPick(_ item: PhotosPickerItem) async {
        photoImportErrorMessage = nil
        isImportingPhoto = true
        defer { isImportingPhoto = false }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                photoImportErrorMessage = "Couldn't load that photo. Try again."
                return
            }
            let attachment = try await personalAI.importPhotoAttachment(data)
            if let previous = draftAttachment {
                await personalAI.removeDraftAttachment(previous.id)
            }
            draftAttachment = attachment
        } catch {
            photoImportErrorMessage = "Couldn't use that photo. Try a different one."
        }
    }

    /// The user changed their mind before sending — clears the draft AND
    /// deletes its already-imported file, so nothing orphaned is left
    /// behind. Never touches an attachment belonging to an already-sent
    /// message (this only ever runs on the current, unsent draft).
    private func removeDraftAttachment() async {
        guard let attachment = draftAttachment else { return }
        draftAttachment = nil
        await personalAI.removeDraftAttachment(attachment.id)
    }
}

private struct PersonalAIMessageRow: View {
    let message: PersonalAIChatMessage

    var body: some View {
        HStack {
            if message.role == .user { Spacer(minLength: 40) }
            VStack(alignment: message.role == .user ? .trailing : .leading, spacing: AppMetrics.Spacing.xs) {
                // Image first, its own rounded rect — not squeezed into the
                // text bubble's shape. Reopening a conversation resolves
                // this the exact same way a just-sent message does (both
                // go through `PersonalAIAttachmentImageView`), and a
                // missing/corrupt file shows its own compact placeholder
                // instead of breaking the row.
                ForEach(message.attachments) { attachment in
                    PersonalAIAttachmentImageView(attachment: attachment)
                        .frame(maxWidth: 240)
                }
                if !message.text.isEmpty {
                    Text(message.text)
                        .padding(.horizontal, AppMetrics.Spacing.md)
                        .padding(.vertical, AppMetrics.Spacing.sm)
                        .background(message.role == .user ? AppColor.accent.opacity(0.15) : AppColor.secondaryBackground)
                        .clipShape(RoundedRectangle(cornerRadius: AppMetrics.Radius.bubble, style: .continuous))
                }
            }
            .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
            if message.role == .assistant { Spacer(minLength: 40) }
        }
    }
}
