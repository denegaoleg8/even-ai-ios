import Testing
import Foundation
@testable import EvenAI

/// **Live Assistant: a first-person profile question heard in a Live
/// Translation session is the OTHER person asking about THEMSELVES.** The
/// old "direct Personal AI intent" route answered "What's my name?" heard
/// from the other person with the wearer's own stored name. The wearer asks
/// Personal AI with a G2 tap (the JARVIS pipeline); in a conversation such a
/// phrase is ordinary conversation and gets ordinary reply drafting — never
/// the wearer's facts as a direct answer. All facts are synthetic fixtures.
@Suite("Live Assistant: the other person's questions about themselves")
struct PersonalAIG2DirectAnswerTests {

    private func turn(_ text: String, lang: String? = "en-US") -> ConversationTurn {
        ConversationTurn.liveConversationTurn(
            originalText: text, detectedLanguage: lang, ukrainianTranslation: "переклад"
        )
    }

    private func makeDecorator(
        base: any SuggestedReplyGenerating,
        builder: any PersonalAIContextBuilding,
        owner: @escaping @Sendable () -> String? = { "owner-A" },
        config: PersonalAIReplyEnrichmentConfig = .default
    ) -> PersonalAIContextEnrichingSuggestedReplyGenerator {
        PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: base, contextBuilder: builder, ownerID: owner,
            conversationProfile: { .conversation }, config: config
        )
    }

    /// A synthetic fixture identity — never the real user's name — matching
    /// the "no hard-coded profile facts in G2 logic/tests" requirement.
    private static let fixtureNameFact = MemoryRecord(
        category: .profile,
        canonicalContent: "my name is Zoe Fixture"
    )

    private static func contextWithProfileFact(_ fact: MemoryRecord = fixtureNameFact) -> PersonalAIContext {
        PersonalAIContext(
            activeRules: [], relevantMemories: [fact], relevantProjects: [], relevantPeople: [],
            historicalExcerpts: [], styleInstructions: "",
            systemPromptText: "known fact", memoryDisabled: false, buildTrace: ["scripted"]
        )
    }

    private let ordinaryReplies = [SuggestedReply(originalLanguageText: "Sure.", ukrainianText: "Звісно.", ordering: 0)]

    // MARK: - never the wearer's facts for the other person's self-question

    @Test("the other person's 'What's my name?' / 'Where do I live?' / 'Who am I?' is ordinary conversation — never the wearer's facts", arguments: [
        ("What's my name?", "en-US"),
        ("Do you remember my name?", "en-US"),
        ("Where do I live?", "en-US"),
        ("Who am I?", "en-US"),
        ("Wie heiße ich?", "de-DE"),
        ("Jak mam na imię?", "pl-PL"),
    ])
    func othersSelfQuestionIsOrdinaryConversation(question: String, lang: String) async throws {
        let fakeBase = FakeSuggestedReplyGenerator(defaultReplies: ordinaryReplies)
        let builder = ScriptedContextBuilder(result: Self.contextWithProfileFact())
        let sut = makeDecorator(base: fakeBase, builder: builder)

        let out = try await sut.generateReplies(for: turn(question, lang: lang), context: SuggestedReplyContext())

        #expect(out == ordinaryReplies, "ordinary reply drafting")
        #expect(out.allSatisfy { !$0.isDirectAnswer })
        #expect(!out.contains { $0.originalLanguageText.contains("Zoe Fixture") })
        #expect(await fakeBase.calls.count == 1)
        #expect(await fakeBase.calls.first?.context.personalAIContext == nil, "no personal memory handed to drafting")
    }

    // MARK: - ordinary conversation assistance is unaffected

    @Test("'Як справи?' remains normal conversation assistance — unchanged, single base call")
    func howAreYouUkrainianStaysNormal() async throws {
        let fakeBase = FakeSuggestedReplyGenerator(defaultReplies: ordinaryReplies)
        let builder = ScriptedContextBuilder(result: Self.contextWithProfileFact())
        let sut = makeDecorator(base: fakeBase, builder: builder)

        let out = try await sut.generateReplies(for: turn("Як справи?", lang: "uk"), context: SuggestedReplyContext())

        #expect(out == ordinaryReplies)
        #expect(await fakeBase.calls.count == 1)
    }

    @Test("'Hello, how are you?' remains normal conversation assistance — unchanged, single base call")
    func helloHowAreYouStaysNormal() async throws {
        let fakeBase = FakeSuggestedReplyGenerator(defaultReplies: ordinaryReplies)
        let builder = ScriptedContextBuilder(result: Self.contextWithProfileFact())
        let sut = makeDecorator(base: fakeBase, builder: builder)

        let out = try await sut.generateReplies(for: turn("Hello, how are you?"), context: SuggestedReplyContext())

        #expect(out == ordinaryReplies)
        #expect(await fakeBase.calls.count == 1)
    }

    @Test("ordinary conversation is not broadly intercepted — second-person and small talk all fall through")
    func ordinaryConversationNotBroadlyIntercepted() async throws {
        let fakeBase = FakeSuggestedReplyGenerator(defaultReplies: ordinaryReplies)
        let builder = ScriptedContextBuilder(result: Self.contextWithProfileFact())
        let sut = makeDecorator(base: fakeBase, builder: builder)

        let ordinaryPhrases = [
            "Привіт",
            "What's your name?",              // second-person — about the OTHER person, not the wearer
            "Nice weather today.",
            "Can we meet at five?",
            "Дуже дякую за допомогу.",
        ]
        for phrase in ordinaryPhrases {
            let out = try await sut.generateReplies(for: turn(phrase), context: SuggestedReplyContext())
            #expect(out == ordinaryReplies, "expected ordinary conversation-assistance path for: \(phrase)")
        }
        #expect(await fakeBase.calls.count == ordinaryPhrases.count)
    }
}
