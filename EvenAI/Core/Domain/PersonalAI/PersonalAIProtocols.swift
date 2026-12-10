import Foundation

/// Decides whether a finished exchange contains anything worth remembering
/// long-term, and proposes `MemoryCandidate`s for it. Testable in isolation:
/// given an exchange and the current memory, it returns proposals — it never
/// writes anything itself.
///
/// Phase 1 ships `HeuristicMemoryExtractor` (deterministic: explicit
/// commands + a small set of durable-fact patterns + hard secret/filler
/// rejection). A future LLM-backed extractor is a drop-in replacement.
protocol MemoryExtracting: Sendable {
    func extract(
        from exchange: PersonalAIExchange,
        existing: [MemoryRecord],
        excludedConversationIDs: Set<UUID>,
        memoryEnabled: Bool
    ) async -> [MemoryCandidate]
}

/// **The single personalization contract.** Personal AI Chat uses it; the
/// future G2 personalization seam uses the *same* protocol with the *same*
/// request/response types, differing only in `PersonalAIContextRequest
/// .surface`. There is deliberately no second builder.
protocol PersonalAIContextBuilding: Sendable {
    func buildContext(_ request: PersonalAIContextRequest) async -> PersonalAIContext
}

/// Persistence for Personal AI Chat's own conversation history — separate
/// from Glasses Chat (`LocalGlassesChatStore`) and AI Chat (`ChatServicing`),
/// because Personal AI Chat is its own surface with its own retention and
/// "do not remember" semantics.
protocol PersonalAIConversationStore: Sendable {
    func loadConversation(id: UUID) async -> [PersonalAIChatMessage]
    /// Appends `message` to `conversationID`. `makeCurrent: true` (what the
    /// two-argument overload below does) also makes it the conversation AI
    /// Chat reopens; a surface writing into its OWN conversation (G2's
    /// "Even G2") passes `false` so it never takes over AI Chat.
    func append(_ message: PersonalAIChatMessage, conversationID: UUID, makeCurrent: Bool) async
    func replaceConversation(id: UUID, messages: [PersonalAIChatMessage]) async
    /// The most recent conversation id, or a freshly created one — Personal
    /// AI Chat "always opens".
    func currentConversationID() async -> UUID
    func startNewConversation() async -> UUID
    /// Makes an **existing** conversation the current one (selected from
    /// history) — distinct from `startNewConversation()`, which creates a
    /// new id. Persisted so relaunching the app resumes here, exactly like
    /// `append`/`startNewConversation` already persist their own choice of
    /// current conversation.
    func setCurrentConversation(_ id: UUID) async

    // MARK: Phase 2 — sync / backup / restore awareness

    /// All conversation-level records (metadata + `doNotRemember` flag).
    func allConversations() async -> [PersonalAIConversation]
    /// All messages across all conversations, including tombstones.
    func allMessages() async -> [PersonalAIChatMessage]
    /// Insert or replace a conversation record (from sync / restore).
    func upsertConversation(_ conversation: PersonalAIConversation) async
    /// Insert or replace messages by `id` (from sync / restore) — never
    /// duplicates, honours `deletedAt`.
    func upsertMessages(_ messages: [PersonalAIChatMessage]) async
    /// Mark a conversation "do not remember"; also flags its messages
    /// ineligible and excludes them from upload/export.
    func setDoNotRemember(_ conversationID: UUID, _ value: Bool) async
    /// Replace the entire conversation dataset (restore `.replaceAll`).
    func replaceAllConversations(_ conversations: [PersonalAIConversation], messages: [PersonalAIChatMessage]) async
    /// Remove every conversation and message (account deletion).
    func wipe() async
}

extension PersonalAIConversationStore {
    /// AI Chat's append: the conversation written to becomes the current one.
    func append(_ message: PersonalAIChatMessage, conversationID: UUID) async {
        await append(message, conversationID: conversationID, makeCurrent: true)
    }
}

/// A Personal AI answer produced for a surface outside AI Chat.
struct PersonalAIQuestionAnswer: Sendable, Equatable {
    var text: String
    var provider: PersonalAIGenerationResult.Provider
}

/// How a non-chat surface (G2 today) asks Personal AI a question. Lets
/// `AIConversationEngine` route a G2 Personal AI question to the shared
/// JARVIS turn pipeline without ever referencing `PersonalAIService`.
/// `nil` means no answer could be produced.
@MainActor
protocol PersonalAIQuestionAnswering: AnyObject {
    func answerG2Question(_ text: String) async -> PersonalAIQuestionAnswer?
}
