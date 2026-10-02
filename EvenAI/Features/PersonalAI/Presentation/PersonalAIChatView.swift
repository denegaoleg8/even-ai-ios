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

    var body: some View {
        VStack(spacing: 0) {
            messagesList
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
            // overflow menu alongside settings-like toggles.
            ToolbarItem(placement: .navigation) {
                NavigationLink {
                    PersonalAIConversationHistoryView()
                } label: {
                    Label("History", systemImage: "clock.arrow.circlepath")
                }
                .accessibilityIdentifier("personalAI.chat.historyButton")
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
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
        .task { await personalAI.open() }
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
