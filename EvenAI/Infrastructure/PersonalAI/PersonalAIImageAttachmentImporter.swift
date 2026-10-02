import Foundation
import UIKit

/// Errors surfaced while importing a picked photo into a `PersonalAIMessageAttachment`.
enum PersonalAIImageAttachmentImportError: Error, Equatable, Sendable {
    /// `data` didn't decode as an image at all — a corrupt file, an
    /// unsupported format, or a picker returning something unexpected.
    /// Never silently produces a placeholder attachment for this.
    case invalidImageData
    /// The image decoded but couldn't be re-encoded as JPEG (extremely
    /// rare — e.g. a zero-size image).
    case encodingFailed
}

/// Validates, downsizes, and re-encodes a picked photo, then persists it
/// through the Phase A attachment store — the one place Personal AI Chat's
/// photo picker's raw `Data` turns into a `PersonalAIMessageAttachment`.
///
/// First-version limits (see the Photo Phase A/B audits): resize so the
/// longest edge is at most `maxDimension` (a model-input-friendly ceiling,
/// not a display size), re-encode as JPEG at `jpegQuality`. Images already
/// smaller than the ceiling are re-encoded but not upscaled.
///
/// `@MainActor` because `UIImage`/`UIGraphicsImageRenderer` decoding and
/// rendering happen here — `PersonalAIService`, the only caller, is itself
/// `@MainActor`, so this never crosses an actor boundary with a non-
/// `Sendable` `UIImage` in flight. Only the final `Data` (fully `Sendable`)
/// crosses into `PersonalAIAttachmentStoring`'s actor.
@MainActor
enum PersonalAIImageAttachmentImporter {
    static let maxDimension: CGFloat = 1568
    static let jpegQuality: CGFloat = 0.7

    static func importAttachment(
        from data: Data,
        attachmentStore: any PersonalAIAttachmentStoring
    ) async throws -> PersonalAIMessageAttachment {
        guard let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 else {
            throw PersonalAIImageAttachmentImportError.invalidImageData
        }
        let normalized = resized(image, maxDimension: maxDimension)
        guard let jpeg = normalized.jpegData(compressionQuality: jpegQuality) else {
            throw PersonalAIImageAttachmentImportError.encodingFailed
        }

        let id = UUID()
        try await attachmentStore.save(jpeg, id: id)

        return PersonalAIMessageAttachment(
            id: id,
            contentType: "image/jpeg",
            byteSize: jpeg.count,
            pixelWidth: Int(normalized.size.width.rounded()),
            pixelHeight: Int(normalized.size.height.rounded())
        )
    }

    /// Downscales to fit within `maxDimension` on the longest edge,
    /// preserving aspect ratio; never upscales. Renders at 1x scale so the
    /// returned image's `.size` is exactly its pixel dimensions — no
    /// screen-scale ambiguity in the saved metadata.
    private static func resized(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longestSide = max(size.width, size.height)
        guard longestSide > maxDimension else { return image }

        let scale = maxDimension / longestSide
        let newSize = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}
