import SwiftUI

/// Resolves and renders one `PersonalAIMessageAttachment`'s image bytes
/// through `PersonalAIService.attachmentImageData(for:)` — the ONE render
/// path used for both an unsent draft preview and an already-sent
/// message's image, so "just picked a photo" and "reopened an old
/// conversation" behave identically. Handles the missing/corrupt case with
/// a compact placeholder rather than a crash or a blank space — never
/// throws past this view.
struct PersonalAIAttachmentImageView: View {
    @Environment(PersonalAIService.self) private var personalAI
    let attachment: PersonalAIMessageAttachment
    var contentMode: ContentMode = .fit
    var maxHeight: CGFloat = 220

    @State private var image: UIImage?
    @State private var isUnavailable = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .frame(maxHeight: maxHeight)
                    .clipShape(RoundedRectangle(cornerRadius: AppMetrics.Radius.medium, style: .continuous))
            } else if isUnavailable {
                unavailablePlaceholder
            } else {
                ProgressView()
                    .frame(height: min(maxHeight, 120))
                    .frame(maxWidth: .infinity)
            }
        }
        .task(id: attachment.id) {
            await load()
        }
        .accessibilityIdentifier("personalAI.attachmentImage")
    }

    private var unavailablePlaceholder: some View {
        VStack(spacing: AppMetrics.Spacing.xs) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.system(size: 28))
            Text("Photo unavailable")
                .font(.caption)
        }
        .foregroundStyle(AppColor.textSecondary)
        .frame(height: min(maxHeight, 120))
        .frame(maxWidth: .infinity)
        .background(AppColor.secondaryBackground)
        .clipShape(RoundedRectangle(cornerRadius: AppMetrics.Radius.medium, style: .continuous))
        .accessibilityIdentifier("personalAI.attachmentImage.unavailable")
    }

    private func load() async {
        image = nil
        isUnavailable = false
        do {
            guard let data = try await personalAI.attachmentImageData(for: attachment.id),
                  let decoded = UIImage(data: data) else {
                isUnavailable = true
                return
            }
            image = decoded
        } catch {
            // Corrupt/undecryptable file — same compact placeholder as
            // "missing"; never crashes, never corrupts the conversation.
            isUnavailable = true
        }
    }
}
