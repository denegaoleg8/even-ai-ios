import Foundation

/// The request every personalization consumer hands to
/// `PersonalAIContextBuilding`. Personal AI Chat and the (future) G2 seam
/// build one of these — the surface field is the only structural difference
/// between them.
struct PersonalAIContextRequest: Hashable, Sendable {
    var surface: PersonalAISurface
    /// The current user message / finalized speaker turn.
    var userMessage: String
    /// Recent conversation, oldest-first, as plain text lines
    /// ("You: …" / "AI: …" or just turn text for G2).
    var recentConversation: [String]
    /// The conversation this belongs to — used to honour "do not remember"
    /// and to avoid retrieving the very conversation you're in as "history".
    var conversationID: UUID?
    var projectHints: [String]
    var personHints: [String]
    /// Approximate token ceiling for the assembled Personal AI context
    /// block. The builder trims to fit, dropping lowest-priority material
    /// first.
    var tokenBudget: Int
    var now: Date
    /// An explicit question to Personal AI (G2 Ask AI): when lexical
    /// retrieval admits nothing, offer the model a few recent notes as
    /// "possibly related, not matched" so a capable model can still answer
    /// a reworded question — see `DefaultPersonalAIContextBuilder`.
    var offersUnmatchedRecentNotes: Bool = false
    /// Forces `.profile` facts past retrieval's topical gate for this request
    /// — the same admission a recognized "what is my …?" question gets. Set by
    /// the G2 conversation assistant when the other person asks for a
    /// self-fact ("Czym się zajmujesz?" has no word in common with "I am a
    /// professor."). Default `false`: every existing request is unchanged.
    var profileLookup: Bool = false
    /// Live Assistant: text to search memory by MEANING (E5) on a surface
    /// that is otherwise lexical-only (`.g2Replies`). The G2 listener
    /// answerer passes the other person's raw question here — without the
    /// concept vocabulary added to `userMessage`. Records found this way are
    /// appended after lexical ones, never about another person (brother,
    /// colleague, friend…) unless the question itself names such a relation.
    /// Default `nil`: every existing request is unchanged.
    var semanticQuery: String? = nil

    init(
        surface: PersonalAISurface,
        userMessage: String,
        recentConversation: [String] = [],
        conversationID: UUID? = nil,
        projectHints: [String] = [],
        personHints: [String] = [],
        tokenBudget: Int = 1200,
        now: Date = .now,
        offersUnmatchedRecentNotes: Bool = false,
        profileLookup: Bool = false,
        semanticQuery: String? = nil
    ) {
        self.surface = surface
        self.userMessage = userMessage
        self.recentConversation = recentConversation
        self.conversationID = conversationID
        self.projectHints = projectHints
        self.personHints = personHints
        self.tokenBudget = tokenBudget
        self.now = now
        self.offersUnmatchedRecentNotes = offersUnmatchedRecentNotes
        self.profileLookup = profileLookup
        self.semanticQuery = semanticQuery
    }
}

/// The assembled, token-budgeted personalization context. `systemPromptText`
/// is what a model provider actually consumes; the structured fields are for
/// tests, the Memory Center, and non-LLM providers that want to reason over
/// the parts directly.
struct PersonalAIContext: Hashable, Sendable {
    /// Imperative instructions, already ordered by `PersonalAIPriority`
    /// (current-message instruction first, then stored rules).
    var activeRules: [Rule]
    /// Facts/preferences/knowledge retrieval judged relevant.
    var relevantMemories: [MemoryRecord]
    /// `projects` records among the relevant set, called out separately so
    /// a consumer can foreground "what are they working on".
    var relevantProjects: [MemoryRecord]
    /// `people` records among the relevant set.
    var relevantPeople: [MemoryRecord]
    /// Excerpts pulled from the conversation archive.
    var historicalExcerpts: [ConversationExcerpt]
    /// Rendered natural-language style guidance ("Reply in Ukrainian. Keep
    /// it short and direct. Never open with 'thanks for sharing'.").
    var styleInstructions: String
    /// The final compact block a model provider is given.
    var systemPromptText: String
    /// Whether memory was globally disabled when this was built — a
    /// consumer can surface "memory is off".
    var memoryDisabled: Bool
    /// Structured, content-free trace of what happened during the build
    /// ("retrieved 3/12 memories", "dropped 2 for budget"). Safe to log.
    var buildTrace: [String]
    /// How many unmatched recent notes were offered to the model (see
    /// `PersonalAIContextRequest.offersUnmatchedRecentNotes`). Deliberately
    /// not in `relevantMemories`: nothing matched, so nothing here counts
    /// as personalization or may be stated as a fact.
    var unmatchedNoteCount: Int = 0
    /// F3: the records semantic retrieval ADDED on top of lexical retrieval
    /// (also included in `relevantMemories`). Kept separately so the prompt
    /// can label them "found by meaning" rather than as matched facts.
    var semanticMatches: [MemoryRecord] = []

    static let empty = PersonalAIContext(
        activeRules: [],
        relevantMemories: [],
        relevantProjects: [],
        relevantPeople: [],
        historicalExcerpts: [],
        styleInstructions: "",
        systemPromptText: "",
        memoryDisabled: false,
        buildTrace: []
    )

    /// True when the builder found *something* worth personalising with —
    /// consumers use this to decide "should I even mention I know things".
    var hasPersonalization: Bool {
        !activeRules.isEmpty || !relevantMemories.isEmpty
            || !historicalExcerpts.isEmpty || !styleInstructions.isEmpty
    }
}
