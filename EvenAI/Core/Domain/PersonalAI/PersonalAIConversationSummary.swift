import Foundation

/// One row of Personal AI Chat's conversation history. **Conversation
/// history is not Personal AI memory** — this summarizes a chat *thread*
/// (its own messages, scoped to that thread), never the durable
/// knowledge/preferences/rules the Personal AI remembers about the user
/// across every thread (see `MemoryRecord`, `PersonalAIContext`). Deleting
/// or starting conversations never touches memory; memory retrieval never
/// looks inside a specific conversation's transcript beyond the current one
/// and recent-turn context (see `PersonalAIContextRequest.conversationID`'s
/// own doc comment).
struct PersonalAIConversationSummary: Identifiable, Hashable, Sendable {
    var id: UUID
    /// Explicit title if the conversation has one, else a deterministic
    /// title derived from its first user message (see
    /// `PersonalAIConversationHistoryBuilder.derivedTitle`) — never an LLM
    /// call, so listing history costs nothing and works fully offline.
    var title: String
    var lastActivityAt: Date
    var messageCount: Int
    var doNotRemember: Bool
}

/// Builds `PersonalAIConversationSummary` rows from the raw store contents.
/// Pure and synchronous — no I/O, no model calls, independently testable
/// from `LocalPersonalAIConversationStore`/`PersonalAIService`.
enum PersonalAIConversationHistoryBuilder {
    /// `conversations`/`messages` are the full store contents (including
    /// tombstones) — this is the one place that filters both down to what
    /// a history list should actually show: non-deleted conversations,
    /// newest activity first, non-deleted messages only when deriving a
    /// title/preview.
    static func summaries(
        conversations: [PersonalAIConversation],
        messages: [PersonalAIChatMessage]
    ) -> [PersonalAIConversationSummary] {
        let live = conversations.filter { $0.deletedAt == nil }
        let messagesByConversation = Dictionary(grouping: messages.filter { $0.deletedAt == nil }, by: \.conversationID)

        return live.map { conversation in
            let ownMessages = (messagesByConversation[conversation.id] ?? []).sorted { $0.timestamp < $1.timestamp }
            let title = conversation.title.flatMap { $0.isEmpty ? nil : $0 }
                ?? ownMessages.first(where: { $0.role == .user }).map { derivedTitle(from: $0.text) }
                ?? "New chat"
            return PersonalAIConversationSummary(
                id: conversation.id,
                title: title,
                lastActivityAt: conversation.lastMessageAt ?? conversation.updatedAt,
                messageCount: ownMessages.count,
                doNotRemember: conversation.doNotRemember
            )
        }
        .sorted { $0.lastActivityAt > $1.lastActivityAt }
    }

    /// A short, deterministic title from a message's own text — no model
    /// call. Single-line, trimmed, capped so a long first message can't
    /// blow out a list row.
    static func derivedTitle(from text: String, maxLength: Int = 48) -> String {
        let singleLine = text
            .components(separatedBy: .newlines)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
        let trimmed = singleLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "New chat" }
        guard trimmed.count > maxLength else { return trimmed }
        let cut = trimmed.index(trimmed.startIndex, offsetBy: maxLength)
        return String(trimmed[..<cut]).trimmingCharacters(in: .whitespaces) + "…"
    }
}
