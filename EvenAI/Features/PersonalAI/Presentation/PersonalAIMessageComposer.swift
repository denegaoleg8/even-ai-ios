import SwiftUI
import PhotosUI

/// Personal AI Chat's own composer — deliberately NOT a change to the
/// shared `MessageInputBar` (the legacy Railway-backed chat still
/// constructs that one; extending it would risk unrelated behavior there).
/// Purely presentational, like `MessageInputBar`: the caller owns `text`
/// and the draft attachment, and decides what picking/removing/sending
/// actually do.
///
/// Native `PhotosPicker` (iOS 16+) — the system's own out-of-process photo
/// picker. It hands back only the specific item(s) the user selects and
/// needs no `NSPhotoLibraryUsageDescription`/library-access prompt at all
/// for that flow (see the Photo Phase B audit) — so there is no Info.plist
/// change anywhere in this feature.
struct PersonalAIMessageComposer: View {
    @Binding var text: String
    var isSending: Bool
    /// The one Phase-B draft attachment (already imported/persisted — see
    /// `PersonalAIService.importPhotoAttachment`), or `nil`. First version
    /// supports exactly one image per message.
    var draftAttachment: PersonalAIMessageAttachment?
    var isImportingPhoto: Bool
    var onPickPhoto: (PhotosPickerItem) -> Void
    var onRemoveAttachment: () -> Void
    var onSend: () -> Void

    @State private var photoPickerItem: PhotosPickerItem?

    private var isSendDisabled: Bool {
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return (!hasText && draftAttachment == nil) || isSending || isImportingPhoto
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppMetrics.Spacing.sm) {
            if let draftAttachment {
                draftPreview(draftAttachment)
            } else if isImportingPhoto {
                HStack(spacing: AppMetrics.Spacing.sm) {
                    ProgressView()
                    Text("Adding photo…")
                        .font(.caption)
                        .foregroundStyle(AppColor.textSecondary)
                }
                .padding(.horizontal, AppMetrics.Spacing.sm)
            }

            HStack(alignment: .bottom, spacing: AppMetrics.Spacing.sm) {
                PhotosPicker(selection: $photoPickerItem, matching: .images) {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(AppColor.textSecondary)
                }
                .disabled(isSending || isImportingPhoto)
                .accessibilityLabel("Add Photo")
                .accessibilityIdentifier("personalAI.composer.addPhoto")

                TextField("Message EvenAI…", text: $text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...5)
                    .padding(.horizontal, AppMetrics.Spacing.md)
                    .padding(.vertical, AppMetrics.Spacing.sm)
                    .background(AppColor.secondaryBackground)
                    .clipShape(RoundedRectangle(cornerRadius: AppMetrics.Radius.medium, style: .continuous))
                    .accessibilityIdentifier("personalAI.composer.textField")

                Button(action: onSend) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                }
                .disabled(isSendDisabled)
                .accessibilityIdentifier("personalAI.composer.send")
            }
        }
        .padding(AppMetrics.Spacing.sm)
        .onChange(of: photoPickerItem) { _, newValue in
            guard let newValue else { return }
            onPickPhoto(newValue)
            // Reset so re-picking the SAME photo later still fires onChange.
            photoPickerItem = nil
        }
    }

    private func draftPreview(_ attachment: PersonalAIMessageAttachment) -> some View {
        HStack(spacing: AppMetrics.Spacing.sm) {
            PersonalAIAttachmentImageView(attachment: attachment, contentMode: .fill, maxHeight: 64)
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: AppMetrics.Radius.medium, style: .continuous))

            Spacer()

            Button(action: onRemoveAttachment) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(AppColor.textSecondary)
            }
            .accessibilityLabel("Remove Photo")
            .accessibilityIdentifier("personalAI.composer.removePhoto")
        }
        .padding(.horizontal, AppMetrics.Spacing.sm)
    }
}

private struct PersonalAIMessageComposerPreview: View {
    var body: some View {
        PersonalAIMessageComposer(
            text: .constant(""),
            isSending: false,
            draftAttachment: nil,
            isImportingPhoto: false,
            onPickPhoto: { _ in },
            onRemoveAttachment: {},
            onSend: {}
        )
    }
}

#Preview {
    PersonalAIMessageComposerPreview()
}
