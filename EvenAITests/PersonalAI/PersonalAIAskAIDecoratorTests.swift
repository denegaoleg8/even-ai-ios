import Testing
import Foundation
@testable import EvenAI

/// **Single-tap "Ask Personal AI" — decorator-level.** Proves the NEW
/// `turn.isAskPersonalAIQuery` gate in `PersonalAIContextEnrichingSuggestedReplyGenerator`
/// answers ARBITRARY questions (not just the narrow `ProfileQuestionDetector`
/// set) via the same production `PersonalAIModelProviding` router AI Chat
/// uses, without ever falling through to ordinary suggested-reply drafting.
/// All facts are synthetic fixture identities — never the real user's data.
@Suite("Single-tap Ask Personal AI — decorator")
struct PersonalAIAskAIDecoratorTests {

    /// `detectedLanguage` deliberately the same sentinel
    /// `AIConversationEngine` actually uses for an armed turn — the
    /// decorator itself never inspects this field, only `isAskPersonalAIQuery`.
    private func turn(_ text: String, isAskAI: Bool = true) -> ConversationTurn {
        ConversationTurn.liveConversationTurn(
            originalText: text, detectedLanguage: "askPersonalAI", ukrainianTranslation: nil,
            isAskPersonalAIQuery: isAskAI
        )
    }

    private let ordinaryReplies = [SuggestedReply(originalLanguageText: "Sure.", ukrainianText: "Звісно.", ordering: 0)]

    // MARK: D — arbitrary non-profile question routes to Ask AI while armed

    @Test("an armed arbitrary non-profile question routes to the Ask AI answer path, never ordinary suggested replies")
    func armedArbitraryQuestionRoutesToAskAI() async throws {
        let fakeBase = FakeSuggestedReplyGenerator(defaultReplies: ordinaryReplies)
        let provider = FakePersonalAIModelProvider(reply: "Автономна робота.", provider: .heuristic)
        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: fakeBase,
            contextBuilder: ScriptedContextBuilder(result: .empty),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation },
            askPersonalAIProvider: provider
        )

        let out = try await sut.generateReplies(for: turn("Що я казав про Aurora?"), context: SuggestedReplyContext())

        #expect(out.count == 1)
        #expect(out.first?.isDirectAnswer == true)
        #expect(await fakeBase.calls.isEmpty)
    }

    // MARK: E / G — a project-memory question retrieves REAL stored memory

    @Test("an armed project-memory question retrieves real stored memory (production composition) and answers from it")
    func armedProjectMemoryQuestionUsesRealMemory() async throws {
        let store = InMemoryPersonalMemoryStore()
        _ = await MemoryCommandProcessor().process(
            message: "Запам'ятай: у проєкті Aurora мій пріоритет — автономна робота.",
            conversationID: UUID(), messageID: UUID(), store: store
        )
        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: FakeSuggestedReplyGenerator(defaultReplies: ordinaryReplies),
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation },
            askPersonalAIProvider: HeuristicPersonalAIModelProvider()
        )

        let out = try await sut.generateReplies(for: turn("Який мій пріоритет у проєкті Aurora?"), context: SuggestedReplyContext())

        #expect(out.count == 1)
        #expect(out.first?.isDirectAnswer == true)
        #expect(out.first?.originalLanguageText.localizedCaseInsensitiveContains("автономна") == true)
    }

    // MARK: F — direct answer, not two conversational suggestions

    @Test("Ask AI never produces ordinary suggested replies alongside the direct answer")
    func askAIProducesOnlyOneDirectAnswer() async throws {
        let provider = FakePersonalAIModelProvider(reply: "Одна відповідь.", provider: .heuristic)
        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: FakeSuggestedReplyGenerator(defaultReplies: ordinaryReplies),
            contextBuilder: ScriptedContextBuilder(result: .empty),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation },
            askPersonalAIProvider: provider
        )

        let out = try await sut.generateReplies(for: turn("Над яким проєктом я працюю?"), context: SuggestedReplyContext())

        #expect(out.count == 1)
        #expect(out.allSatisfy { $0.isDirectAnswer })
    }

    // MARK: M — provider failure fails safely

    @Test("Ask AI provider failure fails gracefully — no fallback to ordinary suggested replies, no crash")
    func providerFailureFailsGracefully() async throws {
        let fakeBase = FakeSuggestedReplyGenerator(defaultReplies: ordinaryReplies)
        let failingProvider = FakePersonalAIModelProvider(error: FakePersonalAIError(message: "boom"))
        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: fakeBase,
            contextBuilder: ScriptedContextBuilder(result: .empty),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation },
            askPersonalAIProvider: failingProvider
        )

        let out = try await sut.generateReplies(for: turn("Що я раніше вирішив щодо цієї функції?"), context: SuggestedReplyContext())

        #expect(out.isEmpty)
        #expect(await fakeBase.calls.isEmpty)
    }

    @Test("no askPersonalAIProvider configured fails gracefully, never crashes")
    func noProviderConfiguredFailsGracefully() async throws {
        let fakeBase = FakeSuggestedReplyGenerator(defaultReplies: ordinaryReplies)
        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: fakeBase,
            contextBuilder: ScriptedContextBuilder(result: .empty),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation }
            // askPersonalAIProvider omitted — defaults to nil.
        )

        let out = try await sut.generateReplies(for: turn("Що ти про мене пам'ятаєш?"), context: SuggestedReplyContext())

        #expect(out.isEmpty)
        #expect(await fakeBase.calls.isEmpty)
    }

    // MARK: N — "Як мене звати?" also works via the general Ask AI route

    @Test("'Як мене звати?' also works via the explicit Ask AI route, through the general provider path — not ProfileQuestionDetector")
    func nameQuestionAlsoWorksViaAskAIRoute() async throws {
        let store = InMemoryPersonalMemoryStore()
        _ = await MemoryCommandProcessor().process(
            message: "Remember my name is Zoe Fixture.",
            conversationID: UUID(), messageID: UUID(), store: store
        )
        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: FakeSuggestedReplyGenerator(defaultReplies: ordinaryReplies),
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation },
            askPersonalAIProvider: HeuristicPersonalAIModelProvider()
        )

        let out = try await sut.generateReplies(for: turn("Як мене звати?"), context: SuggestedReplyContext())

        #expect(out.first?.isDirectAnswer == true)
        #expect(out.first?.originalLanguageText.localizedCaseInsensitiveContains("Zoe Fixture") == true)
    }

    // MARK: not-armed turns are completely unaffected

    @Test("a NOT-armed turn never reaches the Ask AI path, even with an askPersonalAIProvider configured")
    func unarmedTurnNeverReachesAskAIPath() async throws {
        let provider = FakePersonalAIModelProvider(reply: "should never be used")
        let fakeBase = FakeSuggestedReplyGenerator(defaultReplies: ordinaryReplies)
        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: fakeBase,
            contextBuilder: ScriptedContextBuilder(result: .empty),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation },
            askPersonalAIProvider: provider
        )

        let out = try await sut.generateReplies(for: turn("Hello, how are you?", isAskAI: false), context: SuggestedReplyContext())

        #expect(out == ordinaryReplies)
        #expect(await fakeBase.calls.count == 1)
        #expect(await provider.requests.isEmpty)
    }
}
