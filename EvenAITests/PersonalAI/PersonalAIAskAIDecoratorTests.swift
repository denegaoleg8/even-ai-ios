import Testing
import Foundation
import OSLog
@testable import EvenAI

/// **Single-tap "Ask Personal AI" → the JARVIS pipeline.** A G2 Personal AI
/// question is answered by `PersonalAIService.answerG2Question` — the same
/// `JarvisTurnPipeline` AI Chat uses — and never by the suggested-reply
/// decorator (the old Ask AI route through it is removed). Every suite in
/// this file asks through `JarvisG2Ask.ask`, exactly as `AIConversationEngine`
/// does. All facts are synthetic fixture identities — never the real user's data.
enum JarvisG2Ask {
    /// One G2 Personal AI question through the JARVIS pipeline, over `store`,
    /// answered by `provider`; the answer as G2 shows it (one direct answer),
    /// or nothing when the pipeline produced none.
    @MainActor
    static func ask(_ question: String, store: any PersonalMemoryStore, provider: any PersonalAIModelProviding) async -> [SuggestedReply] {
        let service = PersonalAIService(
            store: store,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            modelProvider: provider,
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        guard let answer = await service.answerG2Question(question) else { return [] }
        return [SuggestedReply(originalLanguageText: answer.text, ukrainianText: answer.text, ordering: 0, isDirectAnswer: true)]
    }
}

@Suite("Single-tap Ask Personal AI — answered only by the JARVIS pipeline")
struct PersonalAIAskAIDecoratorTests {

    private func turn(_ text: String, isAskAI: Bool = true) -> ConversationTurn {
        ConversationTurn.liveConversationTurn(
            originalText: text, detectedLanguage: "askPersonalAI", ukrainianTranslation: nil,
            isAskPersonalAIQuery: isAskAI
        )
    }

    private let ordinaryReplies = [SuggestedReply(originalLanguageText: "Sure.", ukrainianText: "Звісно.", ordering: 0)]

    @Test("the suggested-reply decorator never answers an Ask AI question and never drafts suggested replies for it")
    func decoratorNeverAnswersAskAI() async throws {
        let fakeBase = FakeSuggestedReplyGenerator(defaultReplies: ordinaryReplies)
        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: fakeBase,
            contextBuilder: ScriptedContextBuilder(result: .empty),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation }
        )
        for question in ["Що я казав про Aurora?", "Як мене звати?", "What is my name?"] {
            let out = try await sut.generateReplies(for: turn(question), context: SuggestedReplyContext())
            #expect(out.isEmpty, "\(question)")
        }
        #expect(await fakeBase.calls.isEmpty)
    }

    @Test("an armed project-memory question is answered from real stored memory")
    func armedProjectMemoryQuestionUsesRealMemory() async throws {
        let store = InMemoryPersonalMemoryStore()
        _ = await MemoryCommandProcessor().process(
            message: "Запам'ятай: у проєкті Aurora мій пріоритет — автономна робота.",
            conversationID: UUID(), messageID: UUID(), store: store
        )
        let out = await JarvisG2Ask.ask("Який мій пріоритет у проєкті Aurora?", store: store, provider: HeuristicPersonalAIModelProvider())
        #expect(out.count == 1)
        #expect(out.first?.isDirectAnswer == true)
        #expect(out.first?.originalLanguageText.localizedCaseInsensitiveContains("автономна") == true)
    }

    @Test("a generation failure gives no answer — never ordinary suggested replies, no crash")
    func providerFailureGivesNoAnswer() async throws {
        let out = await JarvisG2Ask.ask(
            "Що я раніше вирішив щодо цієї функції?", store: InMemoryPersonalMemoryStore(),
            provider: FakePersonalAIModelProvider(error: FakePersonalAIError(message: "boom"))
        )
        #expect(out.isEmpty)
    }

    @Test("'Як мене звати?' is answered through the general pipeline")
    func nameQuestionAnsweredByPipeline() async throws {
        let store = InMemoryPersonalMemoryStore()
        _ = await MemoryCommandProcessor().process(
            message: "Remember my name is Zoe Fixture.",
            conversationID: UUID(), messageID: UUID(), store: store
        )
        let out = await JarvisG2Ask.ask("Як мене звати?", store: store, provider: HeuristicPersonalAIModelProvider())
        #expect(out.first?.isDirectAnswer == true)
        #expect(out.first?.originalLanguageText.localizedCaseInsensitiveContains("Zoe Fixture") == true)
    }

    @Test("a NOT-armed turn still gets ordinary suggested replies")
    func unarmedTurnUnaffected() async throws {
        let fakeBase = FakeSuggestedReplyGenerator(defaultReplies: ordinaryReplies)
        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: fakeBase,
            contextBuilder: ScriptedContextBuilder(result: .empty),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation }
        )
        let out = try await sut.generateReplies(for: turn("Hello, how are you?", isAskAI: false), context: SuggestedReplyContext())
        #expect(out == ordinaryReplies)
        #expect(await fakeBase.calls.count == 1)
    }
}

/// **End-to-end Personal AI memory → G2 Ask AI (scenarios A–I).** Every fact
/// is written through the real AI Chat path (`PersonalAIService.send` →
/// extraction / conversation archive → merge → store) and read back through
/// the real G2 Ask AI path (`JarvisG2Ask.ask` → `PersonalAIService
/// .answerG2Question` → `JarvisTurnPipeline` → `DefaultPersonalAIContextBuilder`
/// → `MemoryRetriever` → renderer → provider). The capturing provider proves what retrieval hands the model;
/// the heuristic provider proves the answer the glasses show when no model
/// tier is available. Synthetic fixture data only.
@MainActor
@Suite("Personal AI memory → G2 Ask AI — end to end (A–I)")
struct PersonalAIMemoryToAskAIEndToEndTests {

    private let ordinaryReplies = [SuggestedReply(originalLanguageText: "Sure.", ukrainianText: "Звісно.", ordering: 0)]

    private func chat(_ store: any PersonalMemoryStore) -> PersonalAIService {
        PersonalAIService(
            store: store,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            modelProvider: FakePersonalAIModelProvider(reply: "ok"),
            conversationStore: InMemoryPersonalAIConversationStore()
        )
    }

    private func told(_ messages: [String], store: any PersonalMemoryStore = InMemoryPersonalMemoryStore()) async -> any PersonalMemoryStore {
        let service = chat(store)
        for m in messages { await service.send(m) }
        return store
    }

    /// The memory block the model receives for one Ask AI question.
    private func askedContext(_ question: String, store: any PersonalMemoryStore) async throws -> String {
        let provider = FakePersonalAIModelProvider(reply: "answer")
        _ = try await askAI(question, store: store, provider: provider)
        return try #require(await provider.lastRequest).personalContext.systemPromptText
    }

    /// The answer the glasses show from the heuristic tier.
    private func heuristicAnswer(_ question: String, store: any PersonalMemoryStore) async throws -> String {
        let out = try await askAI(question, store: store, provider: HeuristicPersonalAIModelProvider())
        #expect(out.count == 1)
        #expect(out.first?.isDirectAnswer == true)
        return out.first?.originalLanguageText ?? ""
    }

    private func askAI(_ question: String, store: any PersonalMemoryStore, provider: any PersonalAIModelProviding) async throws -> [SuggestedReply] {
        await JarvisG2Ask.ask(question, store: store, provider: provider)
    }

    private let notInMemoryMarkers = ["don't have that in my memory", "не маю цього в пам'яті"]

    // MARK: A — basic fact

    @Test("A: «Моє хобі — плавання.» in AI Chat → G2 'What is my hobby?' answers плавання")
    func a_basicFact() async throws {
        let store = await told(["Моє хобі — плавання."])
        #expect(try await askedContext("What is my hobby?", store: store).contains("плавання"))
        #expect(try await heuristicAnswer("What is my hobby?", store: store).contains("плавання"))
    }

    // MARK: B — project name / goal / status

    @Test("B: project name, goal and status told in one message are retrieved — and still retrievable two days later")
    func b_projectGoalStatus() async throws {
        let store = await told(["Зараз я працюю над проєктом Aurora. Мета проєкту Aurora — офлайн-переклад для окулярів. Статус Aurora: бета-тестування."])
        let context = try await askedContext("Яка мета мого проєкту Aurora?", store: store)
        #expect(context.contains("офлайн-переклад"))
        #expect(context.contains("бета-тестування"))

        let records = await store.allMemories().filter { $0.canonicalContent.contains("офлайн-переклад") }
        #expect(!records.isEmpty)
        #expect(records.allSatisfy { $0.category != .workingContext && $0.expiresAt == nil })

        let later = await DefaultPersonalAIContextBuilder(store: store).buildContext(PersonalAIContextRequest(
            surface: .personalChat, userMessage: "Яка мета мого проєкту Aurora?", now: Date().addingTimeInterval(2 * 86_400)
        ))
        #expect(later.systemPromptText.contains("офлайн-переклад"))
    }

    // MARK: C — decision + reason

    @Test("C: a decision and its reason (no fact shape) are both found")
    func c_decisionAndReason() async throws {
        let store = await told(["Ми обрали Swift замість Kotlin через швидкодію та безпеку типів."])
        let context = try await askedContext("Чому ми обрали Swift?", store: store)
        #expect(context.contains("Swift"))
        #expect(context.contains("швидкодію"))
        let answer = try await heuristicAnswer("Чому ми обрали Swift?", store: store)
        #expect(answer.contains("швидкодію"))
        #expect(!notInMemoryMarkers.contains(where: answer.contains))
        #expect(!answer.contains("Ось як би я підійшов"), "a recall answer must not end with the generic advice template")
    }

    // MARK: D — reworded question

    @Test("D: a reworded question sharing one content word finds the decision")
    func d_rewordedQuestion() async throws {
        let store = await told(["Для бекенду ми вирішили використовувати PostgreSQL, бо потрібні транзакції."])
        let context = try await askedContext("Яку базу даних ми обрали для бекенду?", store: store)
        #expect(context.contains("PostgreSQL"))
    }

    // MARK: E — long chat, fact not in the last message

    @Test("E: in an 8-message chat, a fact from message 2 is still found")
    func e_longChat() async throws {
        let store = await told([
            "Привіт!",
            "Мій дедлайн для релізу Aurora — 15 листопада.",
            "Сьогодні гарна погода.",
            "Я снідав вівсянку з ягодами.",
            "Вчора дивився футбольний матч з друзями.",
            "Ok, thanks",
            "Колега Марко повернувся з відпустки.",
            "Ввечері піду в спортзал."
        ])
        let context = try await askedContext("Який мій дедлайн для релізу Aurora?", store: store)
        #expect(context.contains("15 листопада"))
    }

    // MARK: F — cross-session (new conversation, store reopened from disk)

    @Test("F: a fact told in one AI Chat session is found by G2 after a new conversation and an encrypted store reopen")
    func f_crossSession() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PA-e2e-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileStore = EncryptedDocumentFile(keyStore: InMemorySymmetricKeyStore())

        do {
            let service = chat(LocalPersonalMemoryStore(directory: dir, fileStore: fileStore))
            await service.send("Ми обрали Swift замість Kotlin через швидкодію та безпеку типів.")
            await service.startNewConversation()
        }

        let reopened = LocalPersonalMemoryStore(directory: dir, fileStore: fileStore)
        #expect(try await askedContext("Чому ми обрали Swift?", store: reopened).contains("швидкодію"))
    }

    // MARK: G — newer information updates older

    @Test("G: a later statement updates the earlier one — the newest value leads the answer")
    func g_newerUpdatesOlder() async throws {
        let store = await told(["Дедлайн релізу Aurora — 15 листопада."])
        // Make the first statement genuinely older than the second.
        let aged = await store.allMemories().map { r -> MemoryRecord in
            var r = r; r.createdAt = r.createdAt.addingTimeInterval(-3 * 86_400); r.updatedAt = r.createdAt; return r
        }
        await store.upsert(aged)
        _ = await told(["Дедлайн релізу Aurora перенесли на 1 грудня."], store: store)

        let context = try await askedContext("Який дедлайн релізу Aurora?", store: store)
        #expect(context.contains("1 грудня"))
        if let old = context.range(of: "15 листопада"), let new = context.range(of: "1 грудня") {
            #expect(new.lowerBound < old.lowerBound, "newest value must be listed first")
        }
        let answer = try await heuristicAnswer("Який дедлайн релізу Aurora?", store: store)
        #expect(answer.contains("1 грудня"))
        #expect(!answer.contains("15 листопада"))
    }

    // MARK: H — no data → no fabrication

    @Test("H: a personal question with nothing in memory is declined honestly — no fabricated fact")
    func h_noDataNoFabrication() async throws {
        let store = await told(["Моє хобі — плавання."])
        let answer = try await heuristicAnswer("What is my favorite movie?", store: store)
        #expect(answer.contains("don't have that in my memory"))
        #expect(!answer.contains("плавання"))

        let uk = try await heuristicAnswer("Який мій улюблений фільм?", store: InMemoryPersonalMemoryStore())
        #expect(uk.contains("не маю цього в пам'яті"))
    }

    @Test("H: the Apple FM tier's instructions require context-only answers and an honest 'not in memory'")
    func h_foundationModelsInstructionsForbidGuessing() {
        let instructions = OnDevicePersonalAIModelProvider.instructions
        #expect(instructions.contains("ONLY from the context"))
        #expect(instructions.contains("never guess"))
        #expect(instructions.contains("don't have that in memory"))
    }

    // MARK: I — regressions

    @Test("I: AI Chat still answers a stored profile fact")
    func i_aiChatMemoryStillWorks() async throws {
        let store = InMemoryPersonalMemoryStore()
        let conversations = InMemoryPersonalAIConversationStore()
        let service = PersonalAIService(
            store: store,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            modelProvider: HeuristicPersonalAIModelProvider(),
            conversationStore: conversations
        )
        await service.send("Мене звати Зоя.")
        await service.send("Як мене звати?")
        let last = try #require(await conversations.allMessages().last)
        #expect(last.role == .assistant)
        #expect(last.text.contains("Зоя"))
    }

    @Test("I: a general (non-personal) Ask AI question and an advice question are not declined as 'not in memory'")
    func i_generalQuestionsAnsweredNormally() async throws {
        let store = InMemoryPersonalMemoryStore()
        for q in ["What is the capital of France?", "How should I prepare for my interview?"] {
            let answer = try await heuristicAnswer(q, store: store)
            #expect(!notInMemoryMarkers.contains(where: answer.contains), "\(q) → \(answer)")
        }
    }

    @Test("I: questions, memory commands, secrets and filler are never archived as conversation memory")
    func i_nonStatementsNotArchived() async throws {
        let store = await told([
            "Що ти думаєш про погоду сьогодні?",
            "Чи можна зробити це швидше",
            "Запам'ятай: я люблю каву без цукру.",
            "My password is hunter2-fixture-secret",
            "Ok, thanks"
        ])
        let archived = await store.allMemories().filter { $0.category == .conversationArchive }
        #expect(archived.isEmpty, "archived: \(archived.map(\.canonicalContent))")
        #expect(await store.allMemories().contains { $0.canonicalContent.contains("каву") })
    }

    @Test("I: a conversation-archive record never enters the bounded G2 listener-reply fallback")
    func i_archiveNotInG2ReplyFallback() async throws {
        let store = await told(["Ми обрали Swift замість Kotlin через швидкодію та безпеку типів."])
        let context = await DefaultPersonalAIContextBuilder(store: store).buildContext(PersonalAIContextRequest(
            surface: .g2Replies, userMessage: "Nice weather today, isn't it?", now: Date()
        ))
        #expect(!context.relevantMemories.contains { $0.category == .conversationArchive })
    }

    // MARK: J — several statements about ONE project (physical Atlas regression)

    /// Five statements about the same project, each naming it — every one
    /// carries the same `Atlas` entity, which used to tie them all at one
    /// relevance score so the 3-excerpt prompt bound kept whichever came
    /// first in the store, and the heuristic tier gave every question the
    /// same "this looks related to <project>" + first-excerpt reply.
    private let atlas = [
        "Я працюю над проєктом Atlas.",
        "Мета проєкту Atlas — скоротити час інвентаризації вдвічі.",
        "Реліз Atlas запланований на 1 грудня.",
        "Команда Atlas складається з чотирьох розробників.",
        "Для Atlas ми обрали PostgreSQL через надійність транзакцій.",
    ]

    private let atlasQuestions: [(question: String, answer: String)] = [
        ("Яку базу даних ми обрали для Atlas?", "PostgreSQL"),
        ("Коли реліз Atlas?", "1 грудня"),
        ("Яка мета проєкту Atlas?", "інвентаризації"),
        ("Скільки розробників у команді Atlas?", "чотирьох"),
    ]

    @Test("J1: with five statements about Atlas, each question's answering statement reaches the model and leads the excerpts")
    func j1_answeringStatementReachesModel() async throws {
        let store = await told(atlas)
        for (question, answer) in atlasQuestions {
            let provider = FakePersonalAIModelProvider(reply: "answer")
            _ = try await askAI(question, store: store, provider: provider)
            let context = try #require(await provider.lastRequest).personalContext
            #expect(context.systemPromptText.contains(answer), "\(question) → prompt lacks \(answer)")
            #expect(context.historicalExcerpts.first?.text.contains(answer) == true,
                    "\(question) → first excerpt: \(context.historicalExcerpts.first?.text ?? "none")")
        }
    }

    @Test("J2: different questions about one project get different, correct heuristic answers — no 'this looks related to' template")
    func j2_differentQuestionsDifferentAnswers() async throws {
        let store = await told(atlas)
        var answers: Set<String> = []
        for (question, answer) in atlasQuestions {
            let text = try await heuristicAnswer(question, store: store)
            #expect(text.contains(answer), "\(question) → \(text)")
            #expect(!text.contains("Це схоже на"), "\(question) → \(text)")
            #expect(!text.contains("Ось як би я підійшов"), "\(question) → \(text)")
            answers.insert(text)
        }
        #expect(answers.count == atlasQuestions.count)
    }

    @Test("J2: a question sharing only function words with a memory ('для', 'мені') does not quote it")
    func j2_functionWordOverlapDoesNotQuote() async throws {
        let store = await told(atlas)
        let text = try await heuristicAnswer("Що мені взяти для подорожі?", store: store)
        #expect(!text.contains("Atlas"), "→ \(text)")
    }

    @Test("J3: the provider router reports the answering tier in the unified system log (content-free)")
    func j3_routerLogsTierToSystemLog() async throws {
        let marker = "J3-\(UUID().uuidString)"
        let start = Date().addingTimeInterval(-1)
        let router = FallbackPersonalAIModelProvider(tiers: [
            .init(.onDeviceFoundationModel, FakePersonalAIModelProvider(error: PersonalAIError.modelUnavailable(reason: "test"))),
            .init(.heuristic, FakePersonalAIModelProvider(reply: "ok")),
        ])
        _ = try await router.generate(PersonalAIGenerationRequest(personalContext: .empty, messages: [], userMessage: marker))

        let logStore = try OSLogStore(scope: .currentProcessIdentifier)
        let lines = try logStore.getEntries(at: logStore.position(date: start))
            .compactMap { $0 as? OSLogEntryLog }
            .filter { $0.category == "personalAI" }
            .map(\.composedMessage)
        #expect(lines.contains { $0.contains("tier=onDeviceFoundationModel outcome=failed") }, "\(lines)")
        #expect(lines.contains { $0.contains("tier=heuristic outcome=success") }, "\(lines)")
        #expect(!lines.contains { $0.contains(marker) }, "the question must never reach the system log")
    }
}

/// **Ask AI → memory → Remote AI (F–K).** Facts are told through the real
/// AI Chat path (`PersonalAIService.send`); the question goes through the
/// real Ask AI decorator, context builder, retriever, renderer, provider
/// router and `RemotePersonalAIModelProvider`. Only the network transport
/// (`FakePersonalAIRemoteTransport`, which records exactly what would be
/// sent) and the unavailable Foundation Models tier are fakes.
@MainActor
@Suite("Ask Personal AI → memory → Remote AI (F–K)")
struct AskPersonalAIRemoteContextTests {

    private func told(_ messages: [String]) async -> InMemoryPersonalMemoryStore {
        let store = InMemoryPersonalMemoryStore()
        let service = PersonalAIService(
            store: store, contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            modelProvider: FakePersonalAIModelProvider(reply: "ok"),
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        for m in messages { await service.send(m) }
        return store
    }

    /// Production tier order with Apple Intelligence off (the physical
    /// device's state): FM fails → remote → heuristic.
    private func router(remote: FakePersonalAIRemoteTransport?) -> FallbackPersonalAIModelProvider {
        FallbackPersonalAIModelProvider(tiers: PersonalAIProviderComposition.tiers(
            appleProvider: FakePersonalAIModelProvider(error: PersonalAIError.modelUnavailable(reason: "Apple Intelligence is off")),
            remoteEnabled: remote != nil,
            remoteAuth: FakePersonalAIRemoteAuth(),
            remoteTransport: remote,
            heuristicProvider: HeuristicPersonalAIModelProvider()
        ))
    }

    private func askAI(_ question: String, store: InMemoryPersonalMemoryStore, provider: any PersonalAIModelProviding) async throws -> String {
        let out = await JarvisG2Ask.ask(question, store: store, provider: provider)
        #expect(out.count == 1 && out.first?.isDirectAnswer == true)
        return out.first?.originalLanguageText ?? ""
    }

    /// What the context builder gives a G2 Personal AI question — the same
    /// request shape the JARVIS pipeline makes for it.
    private func askAIContext(_ question: String, store: InMemoryPersonalMemoryStore) async -> PersonalAIContext {
        await DefaultPersonalAIContextBuilder(store: store).buildContext(PersonalAIContextRequest(
            surface: .personalChat, userMessage: question, tokenBudget: 1200, offersUnmatchedRecentNotes: true
        ))
    }

    private let atlas = [
        "Я працюю над проєктом Atlas.",
        "Мета проєкту Atlas — скоротити час інвентаризації вдвічі.",
        "Реліз Atlas запланований на 1 грудня.",
        "Для Atlas ми обрали PostgreSQL через надійність транзакцій.",
    ]

    // MARK: F — a fact told in AI Chat is retrieved for a direct question

    @Test("F: «Моє хобі — плавання» told in AI Chat is retrieved for «Яке моє хобі?» and reaches the Remote AI request")
    func f_directQuestionRetrievesChatFact() async throws {
        let store = await told(["Моє хобі — плавання."])
        let context = await askAIContext("Яке моє хобі?", store: store)
        #expect(context.relevantMemories.contains { $0.canonicalContent.contains("плавання") })
        #expect(context.unmatchedNoteCount == 0)

        let remote = FakePersonalAIRemoteTransport(reply: "Твоє хобі — плавання.")
        let answer = try await askAI("Яке моє хобі?", store: store, provider: router(remote: remote))
        #expect(answer == "Твоє хобі — плавання.")
        let sent = try #require(await remote.lastRequest)
        #expect(sent.contextText.contains("плавання"))
        #expect(!sent.contextText.contains(PersonalAIContextRenderer.noMemoryMatchedNote))
    }

    // MARK: G — the statement that answers THIS question about one project

    @Test("G: with several statements about Atlas, each question's Remote AI request leads with the statement that answers it")
    func g_rightStatementPerQuestion() async throws {
        let store = await told(atlas)
        for (question, answer) in [("Яку базу даних ми обрали для Atlas?", "PostgreSQL"), ("Коли реліз Atlas?", "1 грудня"), ("Яка мета проєкту Atlas?", "інвентаризації")] {
            let remote = FakePersonalAIRemoteTransport()
            _ = try await askAI(question, store: store, provider: router(remote: remote))
            let sent = try #require(await remote.lastRequest)
            let excerpts = sent.contextText.components(separatedBy: "From earlier conversations:").last ?? ""
            let firstLine = excerpts.split(separator: "\n").first { $0.contains("the user said") } ?? ""
            #expect(firstLine.contains(answer), "\(question) → first excerpt: \(firstLine)")
        }
    }

    // MARK: H — an empty retrieval is never presented as used memory

    @Test("H: 'Hello' retrieves nothing — the context says nothing matched and does not count as personalized")
    func h_emptyRetrievalIsExplicit() async throws {
        let store = await told(["Моє хобі — плавання."])
        let plain = await DefaultPersonalAIContextBuilder(store: store).buildContext(
            PersonalAIContextRequest(surface: .personalChat, userMessage: "Hello")
        )
        #expect(plain.relevantMemories.isEmpty && plain.historicalExcerpts.isEmpty)
        #expect(!plain.hasPersonalization)
        #expect(plain.systemPromptText.contains(PersonalAIContextRenderer.noMemoryMatchedNote))
        #expect(plain.systemPromptText.contains(PersonalAIContextRenderer.memoryGroundingGuidance))

        let askAI = await askAIContext("Hello", store: store)
        #expect(askAI.relevantMemories.isEmpty)
        #expect(!askAI.hasPersonalization, "unmatched notes must not count as used personal memory")
        #expect(askAI.systemPromptText.contains("NOT matched to this message"))
    }

    // MARK: I — Remote AI receives the exact question and the selected context

    @Test("I: Remote AI receives the exact question, the selected context and the memory-grounding rule — and an unmatched question is labelled as such")
    func i_remoteReceivesQuestionAndContext() async throws {
        let store = await told(atlas)
        let remote = FakePersonalAIRemoteTransport(reply: "PostgreSQL.")
        _ = try await askAI("Яку базу даних ми обрали для Atlas?", store: store, provider: router(remote: remote))
        let sent = try #require(await remote.lastRequest)
        #expect(sent.userMessage == "Яку базу даних ми обрали для Atlas?")
        #expect(sent.contextText.contains("PostgreSQL"))
        #expect(sent.contextText.contains(PersonalAIContextRenderer.memoryGroundingGuidance))
        #expect(sent.recentMessages.isEmpty)

        let unmatched = FakePersonalAIRemoteTransport()
        _ = try await askAI("Hello", store: store, provider: router(remote: unmatched))
        let sentUnmatched = try #require(await unmatched.lastRequest)
        #expect(sentUnmatched.userMessage == "Hello")
        #expect(sentUnmatched.contextText.contains(PersonalAIContextRenderer.noMemoryMatchedNote))
        #expect(sentUnmatched.contextText.contains("NOT matched to this message"))

        // Unmatched notes alone never count as personalization. Measured on
        // memory as AI Chat left it — the G2 questions above also taught the
        // shared style profile ("keep it short"), which is personalization
        // of its own.
        let chatOnly = await told(atlas)
        let result = try await router(remote: FakePersonalAIRemoteTransport()).generate(PersonalAIGenerationRequest(
            personalContext: await askAIContext("Hello", store: chatOnly), messages: [], userMessage: "Hello"
        ))
        #expect(result.provider == .cloud)
        #expect(result.usedPersonalization == false)
    }

    // MARK: J — no Remote AI → no invented memories

    @Test("J: without Remote AI, a question with nothing in memory is declined — offered unmatched notes are never stated as facts")
    func j_noRemoteNoFabrication() async throws {
        let store = await told(["Моя кішка любить спати на клавіатурі.", "Мені подобається працювати вранці."])
        let answer = try await askAI("Який мій улюблений фільм?", store: store, provider: router(remote: nil))
        #expect(answer.contains("не маю цього в пам'яті"), "→ \(answer)")
        #expect(!answer.contains("кішка") && !answer.contains("вранці"), "→ \(answer)")
    }

    // MARK: K — a reworded question sharing no words with the note

    @Test("K: a reworded question sharing no content word isn't matched lexically (known limit) — the Remote AI is offered the note as unmatched and can answer it")
    func k_rewordedQuestionReachesRemoteAsUnmatchedNote() async throws {
        let store = await told(["Для бекенду ми вирішили використовувати PostgreSQL, бо потрібні транзакції."])
        let context = await askAIContext("Яку базу даних ми взяли?", store: store)
        #expect(context.relevantMemories.isEmpty, "lexical retrieval has no shared word to match on")
        #expect(context.unmatchedNoteCount == 1)

        let remote = FakePersonalAIRemoteTransport(reply: "PostgreSQL.")
        let answer = try await askAI("Яку базу даних ми взяли?", store: store, provider: router(remote: remote))
        #expect(answer == "PostgreSQL.")
        #expect(try #require(await remote.lastRequest).contextText.contains("PostgreSQL"))

        // Without a capable model the heuristic tier still never quotes it.
        let local = try await askAI("Яку базу даних ми взяли?", store: store, provider: router(remote: nil))
        #expect(!local.contains("PostgreSQL"), "→ \(local)")
    }

    @Test("K: unmatched notes are bounded and newest-first, and never offered outside an explicit Ask AI question")
    func k_unmatchedNotesBoundedAndScoped() async throws {
        let topics = ["садівництво", "велосипед", "шахи", "гітара", "фотографія", "кулінарія", "астрономія", "волейбол", "кераміка"]
        let store = InMemoryPersonalMemoryStore()
        let base = Date().addingTimeInterval(-86_400)
        await store.upsert(topics.enumerated().map { index, topic in
            let at = base.addingTimeInterval(Double(index) * 60)
            return MemoryRecord(category: .conversationArchive, canonicalContent: "Вчора говорили про \(topic).", createdAt: at, updatedAt: at)
        })
        let context = await askAIContext("Яку базу даних ми взяли?", store: store)
        #expect(context.unmatchedNoteCount == DefaultPersonalAIContextBuilder.unmatchedRecentNoteBound)
        for topic in topics.suffix(6) { #expect(context.systemPromptText.contains(topic), "newest note missing: \(topic)") }
        for topic in topics.prefix(3) { #expect(!context.systemPromptText.contains(topic), "oldest note offered: \(topic)") }

        let chat = await DefaultPersonalAIContextBuilder(store: store).buildContext(
            PersonalAIContextRequest(surface: .personalChat, userMessage: "Яку базу даних ми взяли?")
        )
        #expect(chat.unmatchedNoteCount == 0)
        #expect(!topics.contains { chat.systemPromptText.contains($0) })
    }
}

// MARK: - Every answering tier receives the same selected memory (physical 2026-10-30)

/// Physical log: `selectedCount=3` on one pass while the tier that actually
/// answered had `winningTierReceivedMemory=no`. A count is not proof — these
/// tests follow one concrete AI Chat fact through extraction → persistence →
/// reopen → retrieval → the exact request each Ask AI tier receives → the
/// shown answer, with Apple Intelligence off as on the device.
@MainActor
@Suite("Ask Personal AI — selected memory reaches every tier (D–J)")
struct AskPersonalAITierContextTests {

    /// Records what a tier received, then delegates (or fails, to let the
    /// router fall through to the next tier).
    actor RecordingProvider: PersonalAIModelProviding {
        private(set) var requests: [PersonalAIGenerationRequest] = []
        private let inner: (any PersonalAIModelProviding)?
        init(_ inner: (any PersonalAIModelProviding)?) { self.inner = inner }
        func generate(_ request: PersonalAIGenerationRequest) async throws -> PersonalAIGenerationResult {
            requests.append(request)
            guard let inner else { throw PersonalAIError.modelUnavailable(reason: "unavailable") }
            return try await inner.generate(request)
        }
    }

    struct RemoteDown: Error {}

    private let fact = "Для Atlas ми обрали PostgreSQL через надійність транзакцій."

    private func chat(_ store: any PersonalMemoryStore) -> PersonalAIService {
        PersonalAIService(
            store: store, contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            modelProvider: FakePersonalAIModelProvider(reply: "ok"),
            conversationStore: InMemoryPersonalAIConversationStore()
        )
    }

    private func askAI(_ question: String, store: any PersonalMemoryStore, provider: any PersonalAIModelProviding) async throws -> SuggestedReply? {
        let out = await JarvisG2Ask.ask(question, store: store, provider: provider)
        #expect(out.count <= 1)
        return out.first
    }

    // MARK: D + E — AI Chat fact → extraction → persistence → reopen → new conversation

    @Test("D+E: an arbitrary AI Chat statement is extracted, persisted, survives a store reopen and is retrieved in a new conversation")
    func d_e_chatFactPersistsAndIsRetrieved() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PA-tiers-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileStore = EncryptedDocumentFile(keyStore: InMemorySymmetricKeyStore())

        do {
            let service = chat(LocalPersonalMemoryStore(directory: dir, fileStore: fileStore))
            await service.send(fact)
            await service.startNewConversation()
        }

        let reopened = LocalPersonalMemoryStore(directory: dir, fileStore: fileStore)
        let stored = await reopened.allMemories()
        #expect(stored.contains { $0.canonicalContent.contains("PostgreSQL") }, "the specific fact, not just a non-zero count")

        let context = await DefaultPersonalAIContextBuilder(store: reopened).buildContext(PersonalAIContextRequest(
            surface: .personalChat, userMessage: "Чому ми обрали PostgreSQL?", tokenBudget: 1200, offersUnmatchedRecentNotes: true
        ))
        #expect(context.systemPromptText.contains("надійність транзакцій"))
    }

    // MARK: F + G — the same rendered context reaches every tier

    @Test("F+G: Apple off and Remote down — Apple, Remote and the heuristic tier all receive the identical context holding the fact; the heuristic answer is grounded in it")
    func f_g_everyTierGetsSameContext() async throws {
        let store = InMemoryPersonalMemoryStore()
        await chat(store).send(fact)

        let apple = RecordingProvider(nil)
        let remoteTransport = FakePersonalAIRemoteTransport(error: RemoteDown())
        let heuristic = RecordingProvider(HeuristicPersonalAIModelProvider())
        let router = FallbackPersonalAIModelProvider(tiers: PersonalAIProviderComposition.tiers(
            appleProvider: apple, remoteEnabled: true,
            remoteAuth: FakePersonalAIRemoteAuth(), remoteTransport: remoteTransport,
            heuristicProvider: heuristic
        ))

        let reply = try await askAI("Чому ми обрали PostgreSQL?", store: store, provider: router)

        let appleContext = try #require(await apple.requests.first).personalContext.systemPromptText
        let heuristicContext = try #require(await heuristic.requests.first).personalContext.systemPromptText
        let remoteContext = try #require(await remoteTransport.lastRequest).contextText
        #expect(appleContext.contains("надійність транзакцій"))
        #expect(heuristicContext == appleContext, "the fallback tier must not get a thinner context")
        #expect(remoteContext.contains("надійність транзакцій"))
        #expect(reply?.isDirectAnswer == true)
        #expect(reply?.originalLanguageText.contains("PostgreSQL") == true || reply?.originalLanguageText.contains("транзакц") == true,
                "→ \(reply?.originalLanguageText ?? "nil")")
    }

    // MARK: H — lightweight ambient tier never invents a personal answer

    @Test("H: the lightweight template tier without a memory fact produces generic replies only — no stored value, never a direct answer")
    func h_lightweightWithoutContextInventsNothing() async throws {
        let turn = ConversationTurn.liveConversationTurn(originalText: "What database did you choose?", detectedLanguage: "en", ukrainianTranslation: nil)
        let replies = try await LightweightLocalReplyGenerator().generateReplies(for: turn, context: SuggestedReplyContext())
        #expect(!replies.isEmpty)
        #expect(replies.allSatisfy { !$0.isDirectAnswer })
        #expect(replies.allSatisfy { !$0.originalLanguageText.contains("PostgreSQL") })
    }

    // MARK: J — Remote unavailable never turns a template into a "fact"

    @Test("J: Remote unavailable and nothing in memory for the question — the answer says so, it never states a stored fact or a template as personal")
    func j_remoteDownNoMatchIsHonest() async throws {
        let store = InMemoryPersonalMemoryStore()
        await chat(store).send(fact)
        let router = FallbackPersonalAIModelProvider(tiers: PersonalAIProviderComposition.tiers(
            appleProvider: FakePersonalAIModelProvider(error: PersonalAIError.modelUnavailable(reason: "Apple Intelligence is off")),
            remoteEnabled: true,
            remoteAuth: FakePersonalAIRemoteAuth(), remoteTransport: FakePersonalAIRemoteTransport(error: RemoteDown()),
            heuristicProvider: HeuristicPersonalAIModelProvider()
        ))

        let reply = try await askAI("Який мій улюблений фільм?", store: store, provider: router)
        let text = reply?.originalLanguageText ?? ""
        #expect(text.contains("не маю цього в пам'яті"), "→ \(text)")
        #expect(!text.contains("PostgreSQL"), "→ \(text)")
    }
}
