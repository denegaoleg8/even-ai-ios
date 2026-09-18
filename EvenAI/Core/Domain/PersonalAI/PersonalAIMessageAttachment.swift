import Foundation

/// Metadata for one attachment on a Personal AI Chat message — **never the
/// bytes themselves**. The actual image data lives in local, app-private
/// storage keyed by `id` (see `PersonalAIAttachmentStoring`); this type is
/// the small, stable, `Codable` reference a message, a rendered view, and
/// the attachment store all agree on.
///
/// Deliberately minimal for Phase A (Personal AI Chat photo support): only
/// what an image attachment actually needs. `kind` is an open, additive
/// enum (not a single hard-coded "image" assumption baked into the field
/// set) so a future attachment kind (a document, say) is a new case, never
/// a rewrite of every existing conversation record — but nothing here
/// over-builds toward a generic document platform: there is exactly one
/// case today, and no field that only a hypothetical future kind would need.
///
/// **No provider-specific (OpenAI or otherwise) shape appears here.** A
/// remote transport later maps this + the loaded bytes into whatever wire
/// format a specific vendor wants, entirely in `Infrastructure/…/OpenAI`
/// (see the Phase A audit) — this type stays provider-neutral, exactly like
/// `PersonalAIChatMessage` itself.
struct PersonalAIMessageAttachment: Codable, Hashable, Sendable, Identifiable {
    enum Kind: String, Codable, Hashable, Sendable {
        case image
    }

    /// Stable identifier — also the exact key `PersonalAIAttachmentStoring`
    /// resolves the bytes by. Minted once, at attachment time, and never
    /// regenerated; this is the one reference every layer (message,
    /// rendered view, local store) agrees on, so there is no second
    /// "storage path" field to ever drift out of sync with it.
    let id: UUID
    var kind: Kind
    /// e.g. `"image/jpeg"` — informational, for rendering/validation only.
    var contentType: String
    var byteSize: Int
    /// Pixel dimensions, when known — `nil` rather than `0` for "not
    /// recorded", so a consumer can't mistake "unknown" for "zero-size".
    var pixelWidth: Int?
    var pixelHeight: Int?
    var createdAt: Date

    init(
        id: UUID = UUID(),
        kind: Kind = .image,
        contentType: String,
        byteSize: Int,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        createdAt: Date = .now
    ) {
        self.id = id
        self.kind = kind
        self.contentType = contentType
        self.byteSize = byteSize
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, contentType, byteSize, pixelWidth, pixelHeight, createdAt
    }

    // Explicit, defensive Codable (mirrors `PersonalAIChatMessage`'s own
    // pattern) so a future added field can decode with a fallback exactly
    // like this type itself does for messages written before it existed —
    // see `PersonalAIChatMessage.attachments`'s `decodeIfPresent`.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decodeIfPresent(Kind.self, forKey: .kind) ?? .image
        contentType = try c.decode(String.self, forKey: .contentType)
        byteSize = try c.decode(Int.self, forKey: .byteSize)
        pixelWidth = try c.decodeIfPresent(Int.self, forKey: .pixelWidth)
        pixelHeight = try c.decodeIfPresent(Int.self, forKey: .pixelHeight)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(contentType, forKey: .contentType)
        try c.encode(byteSize, forKey: .byteSize)
        try c.encodeIfPresent(pixelWidth, forKey: .pixelWidth)
        try c.encodeIfPresent(pixelHeight, forKey: .pixelHeight)
        try c.encode(createdAt, forKey: .createdAt)
    }
}
