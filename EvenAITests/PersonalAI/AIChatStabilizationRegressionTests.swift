import Testing
import Foundation
@testable import EvenAI

/// Regression coverage for the physical AI Chat stabilization pass:
/// - B: "Given that <memory>" leaking into user-visible replies as raw,
///   first-person-attributed scaffolding.
/// - C: a user's own profile fact ("my name is Oleg") being echoed back as
///   if it were the ASSISTANT's own claim.
/// - D: a Ukrainian (or German/Polish) message receiving a hard-coded
///   English reply.
///
/// All three shared one root cause (see `HeuristicPersonalAIModelProvider`'s
/// type doc comment) — these tests exercise the fixed composition layer
/// directly, at both the full-pipeline level (retrieval → context → reply)
/// and the isolated-composition level (a hand-built `PersonalAIContext`),
/// so a regression in either the admission gate or the rendering layer is
/// caught independently.
@MainActor
@Suite("AI Chat stabilization: Given-that leak / identity / response language")
struct AIChatStabilizationRegressionTests {

    private let heuristic = HeuristicPersonalAIModelProvider()

    private func store(_ facts: (String, MemoryCategory)...) async -> InMemoryPersonalMemoryStore {
        let s = InMemoryPersonalMemoryStore()
        await s.upsert(facts.map { MemoryRecord(category: $0.1, canonicalContent: $0.0, importance: 0.65, userConfirmed: false) })
        return s
    }

    private func lexicalBuilder(_ s: any PersonalMemoryStore) -> DefaultPersonalAIContextBuilder {
        DefaultPersonalAIContextBuilder(store: s)
    }

    private func context(_ b: DefaultPersonalAIContextBuilder, _ q: String) async -> PersonalAIContext {
        await b.buildContext(PersonalAIContextRequest(surface: .personalChat, userMessage: q))
    }

    private func reply(_ c: PersonalAIContext, _ q: String) async throws -> String {
        try await heuristic.generate(PersonalAIGenerationRequest(personalContext: c, messages: [], userMessage: q)).text
    }

    private func reply(_ c: PersonalAIContext, rawMessage q: String) async throws -> String {
        try await heuristic.generate(PersonalAIGenerationRequest(personalContext: c, messages: [], userMessage: q)).text
    }

    private func bareContext(relevantMemories: [MemoryRecord] = [], historicalExcerpts: [ConversationExcerpt] = [], styleInstructions: String = "") -> PersonalAIContext {
        PersonalAIContext(
            activeRules: [], relevantMemories: relevantMemories, relevantProjects: [], relevantPeople: [],
            historicalExcerpts: historicalExcerpts, styleInstructions: styleInstructions, systemPromptText: "",
            memoryDisabled: false, buildTrace: []
        )
    }

    // MARK: - B: "Given that ..." leak

    @Test("Ukrainian greeting with an unrelated profile fact on file gets a natural greeting, never memory scaffolding")
    func ukrainianGreetingDoesNotLeakMemory() async throws {
        let s = await store(("Мене звати Олег.", .profile))
        let c = await context(lexicalBuilder(s), "Привіт")
        let r = try await reply(c, "Привіт")
        #expect(!r.localizedCaseInsensitiveContains("given that"))
        #expect(!r.localizedCaseInsensitiveContains("олег"))
        #expect(r == "Привіт! Чим можу допомогти?")
    }

    @Test("English greeting with an unrelated profile fact on file gets a natural greeting, never memory scaffolding")
    func englishGreetingDoesNotLeakMemory() async throws {
        let s = await store(("My name is Oleg.", .profile))
        let c = await context(lexicalBuilder(s), "Hello")
        let r = try await reply(c, "Hello")
        #expect(!r.localizedCaseInsensitiveContains("given that"))
        #expect(!r.localizedCaseInsensitiveContains("oleg"))
        #expect(r == "Hi! What can I help you with?")
    }

    @Test("a memory that genuinely connects to the message is quoted as something the user said, never spliced as \"Given that ...\"")
    func connectedMemoryIsQuotedNotSpliced() async throws {
        let memory = MemoryRecord(category: .preferences, canonicalContent: "I prefer dark mode for coding.", importance: 0.6, userConfirmed: false)
        let c = bareContext(relevantMemories: [memory])
        let r = try await reply(c, rawMessage: "What's a good dark theme for coding?")
        #expect(!r.localizedCaseInsensitiveContains("given that"))
        // Quoted verbatim, explicitly attributed to the user — not restated
        // as the assistant's own claim.
        #expect(r.contains("I prefer dark mode for coding"))
        #expect(r.localizedCaseInsensitiveContains("you've mentioned") || r.localizedCaseInsensitiveContains("mentioned before"))
    }

    @Test("PersonalAIContextRenderer quotes profile-fact bullets as the user's own words, never bare first person")
    func rendererQuotesProfileFactsForModelProviders() {
        let fact = MemoryRecord(category: .profile, canonicalContent: "My name is Oleg.", importance: 0.6, userConfirmed: false)
        let input = PersonalAIContextRenderer.Input(
            currentInstruction: nil, rules: [], knownProfileFacts: [fact], projects: [], people: [],
            otherMemories: [], excerpts: [], styleInstructions: "", tokenBudget: 1200, memoryDisabled: false
        )
        let (text, _) = PersonalAIContextRenderer.render(input)
        #expect(text.contains("The user has said:"))
        #expect(text.contains("My name is Oleg."))
        // The bare, unattributed bullet shape must be gone.
        #expect(!text.contains("\n• My name is Oleg.\n"))
    }

    // MARK: - C: user identity vs assistant identity

    @Test("Ukrainian \"Як мене звати?\" answers as a fact about the USER, never \"My name is ...\"")
    func ukrainianNameQuestionAttributesToUser() async throws {
        let s = await store(("Мене звати Олег.", .profile))
        let c = await context(lexicalBuilder(s), "Як мене звати?")
        let r = try await reply(c, "Як мене звати?")
        #expect(r == "Тебе звати Олег.")
        #expect(!r.localizedCaseInsensitiveContains("my name"))
    }

    @Test("full-name behavior is preserved: Ukrainian full-name question returns the complete stored name, attributed to the user")
    func ukrainianFullNameQuestionPreservesFullName() async throws {
        let s = await store(("Моє повне ім'я — Олег Денега.", .profile))
        let c = await context(lexicalBuilder(s), "Яке моє повне ім'я?")
        let r = try await reply(c, "Яке моє повне ім'я?")
        #expect(r == "Твоє повне ім'я — Олег Денега.")
    }

    @Test("English \"What is my name?\" still answers \"Your name is ...\" — unchanged existing behavior")
    func englishNameQuestionUnchanged() async throws {
        let s = await store(("My name is Oleg.", .profile))
        let c = await context(lexicalBuilder(s), "What is my name?")
        let r = try await reply(c, "What is my name?")
        #expect(r == "Your name is Oleg.")
    }

    @Test("German \"Wie heiße ich?\" answers in German, attributed to the user")
    func germanNameQuestionAnswersInGerman() async throws {
        let s = await store(("My name is Oleg.", .profile))
        let c = await context(lexicalBuilder(s), "Wie heiße ich?")
        let r = try await reply(c, "Wie heiße ich?")
        #expect(r == "Du heißt Oleg.")
    }

    @Test("a single-token stored name never fabricates a surname, in any supported language")
    func noFabricatedSurnameCrossLingually() async throws {
        let s = await store(("Мене звати Олег.", .profile))
        let c = await context(lexicalBuilder(s), "Яке моє прізвище?")
        let r = try await reply(c, "Яке моє прізвище?")
        #expect(r.contains("Олег"))
        #expect(!r.contains("Денега")) // never invented
    }

    // MARK: - D: response language matches the current message

    @Test("a Ukrainian statement with no matching memory gets a Ukrainian reply")
    func ukrainianStatementGetsUkrainianReply() async throws {
        let c = bareContext()
        let r = try await reply(c, rawMessage: "Мені потрібна допомога з проектом.")
        #expect(r == "Зрозуміло. Найкорисніший наступний крок — визначити, якого результату ти хочеш від цього. Скажи мені, і я допоможу цього досягти.")
    }

    @Test("an English statement with no matching memory gets an English reply — unchanged existing behavior")
    func englishStatementGetsEnglishReply() async throws {
        let c = bareContext()
        let r = try await reply(c, rawMessage: "I need help with a project.")
        #expect(r == "Noted. The most useful next step is probably to decide what outcome you want from this — tell me that and I can help you get there.")
    }

    @Test("an explicit \"reply in Ukrainian\" style instruction overrides auto-detected English")
    func explicitLanguageRuleOverridesDetection() async throws {
        let c = bareContext(styleInstructions: "Reply in Ukrainian. Keep it short and direct.")
        let r = try await reply(c, rawMessage: "Hello")
        // Overridden to Ukrainian even though the message itself is English.
        #expect(r == "Привіт! Чим можу допомогти?")
    }

    @Test("PersonalAIResponseLanguage detection: Cyrillic → Ukrainian, plain Latin → English, unchanged default")
    func languageDetectionBasics() {
        #expect(HeuristicPersonalAIModelProvider.detectedResponseLanguage("Привіт, як справи?") == .uk)
        #expect(HeuristicPersonalAIModelProvider.detectedResponseLanguage("Hello, how are you?") == .en)
        #expect(HeuristicPersonalAIModelProvider.detectedResponseLanguage("Wie geht es dir?") == .de)
        #expect(HeuristicPersonalAIModelProvider.detectedResponseLanguage("Jak się masz?") == .pl)
    }
}
