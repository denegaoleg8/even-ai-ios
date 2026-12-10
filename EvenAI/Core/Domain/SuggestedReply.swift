import Foundation

/// One candidate reply attached to a `ConversationTurn` — the speaker's
/// own language plus a short Ukrainian gloss, matching the product spec
/// (each G2 suggested reply shows both). `ordering` is the authoritative
/// display order among a turn's replies (0-based), kept explicit rather
/// than relying on array index — a future ranking/filtering step can
/// reorder or drop replies without silently changing what each one's
/// stated position means.
struct SuggestedReply: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var originalLanguageText: String
    var ukrainianText: String
    var ordering: Int
    /// True when this is Personal AI answering a direct question the
    /// wearer addressed to it ("Як мене звати?", "What's my name?") from
    /// their own stored memory/context — never a thing to say out loud to
    /// the other person, unlike every other `SuggestedReply`. Presentation
    /// must show this distinctly (see `GlassesPresentationLayer`), never
    /// mixed in as one of the two conversational suggestions. Defaults to
    /// `false` and decodes as `false` when absent, so every existing
    /// persisted "Glasses Chat" reply — written before this field existed —
    /// still loads unchanged.
    var isDirectAnswer: Bool

    init(
        id: UUID = UUID(),
        originalLanguageText: String,
        ukrainianText: String,
        ordering: Int,
        isDirectAnswer: Bool = false
    ) {
        self.id = id
        self.originalLanguageText = originalLanguageText
        self.ukrainianText = ukrainianText
        self.ordering = ordering
        self.isDirectAnswer = isDirectAnswer
    }

    private enum CodingKeys: String, CodingKey {
        case id, originalLanguageText, ukrainianText, ordering, isDirectAnswer
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        originalLanguageText = try c.decode(String.self, forKey: .originalLanguageText)
        ukrainianText = try c.decode(String.self, forKey: .ukrainianText)
        ordering = try c.decode(Int.self, forKey: .ordering)
        isDirectAnswer = try c.decodeIfPresent(Bool.self, forKey: .isDirectAnswer) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(originalLanguageText, forKey: .originalLanguageText)
        try c.encode(ukrainianText, forKey: .ukrainianText)
        try c.encode(ordering, forKey: .ordering)
        // Only written when true — a normal suggested reply re-serializes
        // to exactly the JSON shape it always has, byte for byte.
        if isDirectAnswer { try c.encode(isDirectAnswer, forKey: .isDirectAnswer) }
    }
}
