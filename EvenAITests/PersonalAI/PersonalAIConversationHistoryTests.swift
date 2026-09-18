import Testing
import Foundation
@testable import EvenAI

/// Regression coverage for the local conversation-history foundation.
///
/// **Conversation history != Personal AI memory** — every test here that
/// touches memory explicitly proves the two stay independent: starting or
/// switching conversations never adds to or removes from `PersonalMemoryStore`,
/// and durable memory composed for a reply is available identically
/// regardless of which conversation is active.
@MainActor
@Suite("Personal AI: local conversation history")
struct PersonalAIConversationHistoryTests {

    private func makeService(
        store: InMemoryPersonalMemoryStore = InMemoryPersonalMemoryStore(),
        conversationStore: InMemoryPersonalAIConversationStore = InMemoryPersonalAIConversationStore(),
        model: any PersonalAIModelProviding = FakePersonalAIModelProvider(reply: "A substantive reply.")
    ) -> PersonalAIService {
        PersonalAIService(
            store: store,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            modelProvider: model,
            conversationStore: conversationStore
        )
    }

    @Test("New Chat creates a distinct conversation id and starts with an empty transcript")
    func newChatCreatesDistinctConversation() async throws {
        let service = makeService()
        await service.open()
        await service.send("First conversation, first message")
        let firstID = service.conversationID
        #expect(service.messages.count == 2) // user + assistant

        await service.startNewConversation()
        let secondID = service.conversationID
        #expect(secondID != firstID)
        #expect(service.messages.isEmpty)
    }

    @Test("the old conversation remains in history after New Chat, not deleted")
    func oldConversationRemainsAfterNewChat() async throws {
        let service = makeService()
        await service.open()
        await service.send("Remember this conversation")
        let firstID = try #require(service.conversationID)

        await service.startNewConversation()

        let history = await service.conversationHistory()
        #expect(history.contains { $0.id == firstID })
    }

    @Test("an old conversation can be reopened and its messages continue from where they left off")
    func oldConversationCanBeReopenedAndContinued() async throws {
        let service = makeService()
        await service.open()
        await service.send("Hello from conversation A")
        let firstID = try #require(service.conversationID)
        let firstMessageCount = service.messages.count

        await service.startNewConversation()
        await service.send("Hello from conversation B")
        #expect(service.conversationID != firstID)

        await service.openConversation(firstID)
        #expect(service.conversationID == firstID)
        #expect(service.messages.count == firstMessageCount)
        #expect(service.messages.contains { $0.text == "Hello from conversation A" })
        #expect(!service.messages.contains { $0.text == "Hello from conversation B" })

        // Continuing it appends to the SAME conversation, not a new one.
        await service.send("Following up in conversation A")
        #expect(service.conversationID == firstID)
        #expect(service.messages.count == firstMessageCount + 2)
    }

    @Test("messages stay scoped to their own conversation — sending in one never appears in another")
    func messagesRemainScopedToTheirConversation() async throws {
        let service = makeService()
        await service.open()
        await service.send("Only in A")
        let idA = try #require(service.conversationID)

        await service.startNewConversation()
        await service.send("Only in B")
        let idB = try #require(service.conversationID)
        #expect(idA != idB)

        await service.openConversation(idA)
        #expect(service.messages.contains { $0.text == "Only in A" })
        #expect(!service.messages.contains { $0.text == "Only in B" })

        await service.openConversation(idB)
        #expect(service.messages.contains { $0.text == "Only in B" })
        #expect(!service.messages.contains { $0.text == "Only in A" })
    }

    @Test("Personal AI memory extracted in one conversation is available when composing a reply in a different conversation")
    func memoryIsSharedAcrossConversations() async throws {
        let memoryStore = InMemoryPersonalMemoryStore()
        let service = makeService(store: memoryStore, model: FakePersonalAIModelProvider(reply: "Noted."))
        await service.open()
        await service.send("Remember that my favorite color is teal.")
        #expect(!(await memoryStore.allMemories()).isEmpty)

        await service.startNewConversation()
        let contextInNewConversation = await service.personalContext(for: .personalChat, message: "What's my favorite color?", recentTurns: [])
        #expect(contextInNewConversation.relevantMemories.contains { $0.canonicalContent.localizedCaseInsensitiveContains("teal") })
    }

    @Test("New Chat does not clear or disable Personal AI memory")
    func newChatDoesNotClearMemory() async throws {
        let memoryStore = InMemoryPersonalMemoryStore()
        let service = makeService(store: memoryStore)
        await service.open()
        await service.send("Remember that I prefer tea over coffee.")
        let countBefore = (await memoryStore.allMemories()).count
        #expect(countBefore > 0)

        await service.startNewConversation()

        let countAfter = (await memoryStore.allMemories()).count
        #expect(countAfter == countBefore)
        #expect(service.memoryEnabled) // global memory switch untouched
    }

    @Test("deleting a conversation removes it from history and never touches Personal AI memory")
    func deletingConversationDoesNotTouchMemory() async throws {
        let memoryStore = InMemoryPersonalMemoryStore()
        let service = makeService(store: memoryStore)
        await service.open()
        await service.send("Remember that I work at Acme.")
        let idToDelete = try #require(service.conversationID)
        let memoryCountBefore = (await memoryStore.allMemories()).count

        await service.startNewConversation()
        await service.deleteConversation(idToDelete)

        let history = await service.conversationHistory()
        #expect(!history.contains { $0.id == idToDelete })
        #expect((await memoryStore.allMemories()).count == memoryCountBefore)
    }

    @Test("conversation history derives a deterministic local title from the first user message — no model call")
    func historyDerivesDeterministicTitle() async throws {
        let service = makeService()
        await service.open()
        await service.send("What's the best way to structure a SwiftUI navigation shell?")

        let history = await service.conversationHistory()
        let entry = try #require(history.first)
        #expect(entry.title.hasPrefix("What's the best way to structure"))
    }

    @Test("PersonalAIConversationHistoryBuilder never surfaces a soft-deleted conversation")
    func builderExcludesDeletedConversations() {
        let live = PersonalAIConversation(id: UUID(), title: "Live", lastMessageAt: .now, messageCount: 1)
        var deleted = PersonalAIConversation(id: UUID(), title: "Deleted", lastMessageAt: .now, messageCount: 1)
        deleted.deletedAt = .now
        let summaries = PersonalAIConversationHistoryBuilder.summaries(conversations: [live, deleted], messages: [])
        #expect(summaries.map(\.id) == [live.id])
    }
}
