import Testing
import Foundation
import FoundationModels
@testable import EvenAI

/// Prompt 2B-ii — **system-level** hybrid gate (§24.5).
///
/// Drives the *real* `MemoryRetriever` → `DefaultPersonalAIContextBuilder` →
/// `PersonalAIContextRenderer` pipeline with **real** `multilingual-e5-small`
/// vectors (`E5Fixtures`, rev `614241f…`), and asks the question that matters:
/// **does the complete Personal AI context improve for cross-lingual queries,
/// without breaking existing behaviour?** — not "is cosine high".
///
/// Device-independent: no Core ML model, no Swift tokenizer, no shipping change.
@MainActor
@Suite("Prompt 2B-ii: E5 system-level hybrid retrieval")
struct E5SystemLevelHybridTests {

    // MARK: fixtures → store

    private func category(_ s: String) -> MemoryCategory {
        switch s {
        case "PREF": return .preferences
        case "PROFILE": return .profile
        case "PROJECT": return .projects
        case "PEOPLE": return .people
        case "STYLE": return .style
        default: return .knowledge
        }
    }

    private func seededStore() async -> InMemoryPersonalMemoryStore {
        let store = InMemoryPersonalMemoryStore()
        var records: [MemoryRecord] = []
        for (text, cat) in E5Fixtures.memories {
            records.append(MemoryRecord(category: category(cat), canonicalContent: text, importance: 0.5))
        }
        await store.upsert(records)
        return store
    }

    private func freshIndex() throws -> EmbeddingVectorIndex {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("e5sys-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return EmbeddingVectorIndex(directory: dir)
    }

    private func lexicalBuilder(_ store: InMemoryPersonalMemoryStore) -> DefaultPersonalAIContextBuilder {
        DefaultPersonalAIContextBuilder(store: store)
    }

    private func hybridBuilder(
        _ store: InMemoryPersonalMemoryStore,
        scorer: PrecomputedEmbeddingScorer? = nil,
        index: EmbeddingVectorIndex? = nil
    ) throws -> DefaultPersonalAIContextBuilder {
        DefaultPersonalAIContextBuilder(
            store: store,
            semanticScorer: scorer ?? PrecomputedEmbeddingScorer(),
            vectorIndex: try (index ?? freshIndex())
        )
    }

    private func retrieved(_ c: PersonalAIContext, _ text: String) -> Bool {
        c.relevantMemories.contains { $0.canonicalContent == text }
        || c.relevantProjects.contains { $0.canonicalContent == text }
        || c.relevantPeople.contains { $0.canonicalContent == text }
    }

    private func ctx(_ b: DefaultPersonalAIContextBuilder, _ q: String, surface: PersonalAISurface = .personalChat) async -> PersonalAIContext {
        await b.buildContext(PersonalAIContextRequest(surface: surface, userMessage: q))
    }

    // MARK: A — lexical-only vs hybrid recall over the labelled multilingual set

    @Test("hybrid materially improves cross-lingual recall into the built context; no same-language regression")
    func lexicalVsHybridRecall() async throws {
        let store = await seededStore()
        let lex = lexicalBuilder(store)
        let hyb = try hybridBuilder(store)

        var lexHit = 0, hybHit = 0
        var lexCross = 0, hybCross = 0, crossTotal = 0
        var lexSame = 0, hybSame = 0, sameTotal = 0

        for q in E5Fixtures.labelledQueries {
            let target = E5Fixtures.memories[q.target].text
            let l = retrieved(await ctx(lex, q.query), target)
            let h = retrieved(await ctx(hyb, q.query), target)
            lexHit += l ? 1 : 0
            hybHit += h ? 1 : 0
            let sameLang = q.direction.split(separator: ">").first == q.direction.split(separator: ">").last
            if sameLang {
                sameTotal += 1; lexSame += l ? 1 : 0; hybSame += h ? 1 : 0
            } else {
                crossTotal += 1; lexCross += l ? 1 : 0; hybCross += h ? 1 : 0
            }
        }

        let n = E5Fixtures.labelledQueries.count
        print("[2B-ii] RECALL into context — lexical \(lexHit)/\(n), hybrid \(hybHit)/\(n)  |  cross-lingual lexical \(lexCross)/\(crossTotal), hybrid \(hybCross)/\(crossTotal)  |  same-language lexical \(lexSame)/\(sameTotal), hybrid \(hybSame)/\(sameTotal)")

        #expect(hybHit >= lexHit)                         // never worse overall
        #expect(hybCross > lexCross)                      // materially better cross-lingual
        #expect(hybSame >= lexSame)                       // no same-language regression
    }

    // MARK: B — coffee system-level acceptance (§15), all four languages

    // F3 contract (calibrated, tools/e5-trim/README.md): semantic retrieval
    // ADDS at most 3 records that stand out (z ≥ 1.25) instead of always
    // pulling the top 8. On this deliberately adversarial set (six coffee
    // hard negatives) the espresso preference stands out in 2 of 4 languages;
    // hybrid must never surface it less often than lexical-only.
    @Test("coffee: hybrid never surfaces less than lexical-only and rescues the espresso preference in ≥ 2 of 4 languages")
    func coffeeSystemLevel() async throws {
        let store = await seededStore()
        let lex = lexicalBuilder(store)
        let hyb = try hybridBuilder(store)
        let target = "Я віддаю перевагу еспресо без цукру."

        var rescued = 0
        for q in ["What coffee should I order?", "Welchen Kaffee soll ich bestellen?",
                  "Jaką kawę mam zamówić?", "Яку каву мені замовити?"] {
            let l = retrieved(await ctx(lex, q), target)
            let hc = await ctx(hyb, q)
            let h = retrieved(hc, target)
            print("[2B-ii] coffee \"\(q)\": lexical=\(l)  hybrid=\(h)  inPrompt=\(hc.systemPromptText.contains("еспресо"))")
            #expect(!l || h, "hybrid must never lose what lexical found: \(q)")
            if h { rescued += 1 }
        }
        #expect(rescued >= 2)
    }

    // MARK: C — hard-negative containment (§14-D)

    @Test("hybrid does not flood the retrieved set with unrelated memories for a coffee query")
    func hardNegativeContainment() async throws {
        let store = await seededStore()
        let hyb = try hybridBuilder(store)
        // memories that are NOT plausibly coffee/beverage/preference related
        let unrelated: Set<String> = [
            "Marta leads the design team.",
            "Ma dwoje dzieci i mieszka pod Krakowem.",
            "Дедлайн релізу застосунку — кінець жовтня.",
            "Grew up in Lviv; speaks Ukrainian, English and German.",
            "Tomasz jest mentorem i doradza w sprawach kariery.",
            "Arbeitet remote und beginnt den Tag um 7 Uhr.",
        ]
        let c = await ctx(hyb, "What coffee should I order?")
        let all = c.relevantMemories.map(\.canonicalContent) + c.relevantProjects.map(\.canonicalContent) + c.relevantPeople.map(\.canonicalContent)
        let flooded = all.filter { unrelated.contains($0) }.count
        print("[2B-ii] coffee query retrieved \(all.count) memories; unrelated among them: \(flooded)  (\(all))")
        #expect(flooded <= 2)
    }

    // MARK: D — fail-open (§16)

    @Test("scorer throws → hybrid context == lexical context")
    func fallbackScorerThrows() async throws {
        let store = await seededStore()
        let lex = lexicalBuilder(store)
        let hyb = try hybridBuilder(store, scorer: PrecomputedEmbeddingScorer(failure: PrecomputedEmbeddingScorerError()))
        for q in ["What coffee should I order?", "Any food allergies I should know about?"] {
            let l = await ctx(lex, q); let h = await ctx(hyb, q)
            #expect(Set(h.relevantMemories.map(\.id)) == Set(l.relevantMemories.map(\.id)))
        }
    }

    @Test("scorer far slower than the 2 s builder budget → hybrid times out to lexical, quickly")
    func fallbackScorerTimeout() async throws {
        let store = await seededStore()
        let lex = lexicalBuilder(store)
        let hyb = try hybridBuilder(store, scorer: PrecomputedEmbeddingScorer(delay: .seconds(30)))
        let started = Date()
        let h = await ctx(hyb, "What coffee should I order?")
        #expect(Date().timeIntervalSince(started) < 6)
        let l = await ctx(lex, "What coffee should I order?")
        #expect(Set(h.relevantMemories.map(\.id)) == Set(l.relevantMemories.map(\.id)))
    }

    @Test("no scorer wired → identical to lexical")
    func fallbackNoScorer() async throws {
        let store = await seededStore()
        let l = await ctx(lexicalBuilder(store), "What coffee should I order?")
        let h = await ctx(DefaultPersonalAIContextBuilder(store: store), "What coffee should I order?")
        #expect(Set(h.relevantMemories.map(\.id)) == Set(l.relevantMemories.map(\.id)))
    }

    // MARK: E — memory-off (§17)

    @Test("memory disabled globally → no semantic embedding, no retrieved memory")
    func memoryOff() async throws {
        let store = await seededStore()
        await store.setMemoryEnabledGlobally(false)
        let scorer = PrecomputedEmbeddingScorer()
        let hyb = try hybridBuilder(store, scorer: scorer)
        let c = await ctx(hyb, "What coffee should I order?")
        #expect(c.memoryDisabled)
        #expect(c.relevantMemories.isEmpty)
        #expect(await scorer.embedCallCount == 0)
        #expect(c.systemPromptText.contains("еспресо") == false)
    }

    // MARK: F — tombstone (§18)

    @Test("a deleted memory is never surfaced even with a perfect semantic match")
    func tombstoneWins() async throws {
        let store = InMemoryPersonalMemoryStore()
        let target = "Я віддаю перевагу еспресо без цукру."
        let rec = MemoryRecord(category: .preferences, canonicalContent: target, importance: 0.5)
        await store.upsert([rec])
        await store.setMemoryStatus(id: rec.id, status: .deleted)
        let scorer = PrecomputedEmbeddingScorer()
        let hyb = try hybridBuilder(store, scorer: scorer)
        let c = await ctx(hyb, "What coffee should I order?")
        #expect(c.relevantMemories.isEmpty)
        #expect(await scorer.embeddedTexts.contains(target) == false)
    }

    // MARK: G — owner isolation (§18)

    @Test("owner B's build cannot surface owner A's memory via semantic relevance")
    func ownerIsolation() async throws {
        let target = "Я віддаю перевагу еспресо без цукру."
        let storeA = InMemoryPersonalMemoryStore()
        await storeA.upsert([MemoryRecord(category: .preferences, canonicalContent: target, importance: 0.5)])
        let a = try hybridBuilder(storeA, index: EmbeddingVectorIndex(directory: try dir(), ownerID: "A"))
        #expect(retrieved(await ctx(a, "What coffee should I order?"), target))

        let storeB = InMemoryPersonalMemoryStore()   // B has no such memory
        let b = try hybridBuilder(storeB, index: EmbeddingVectorIndex(directory: try dir(), ownerID: "B"))
        #expect((await ctx(b, "What coffee should I order?")).relevantMemories.isEmpty)
    }

    private func dir() throws -> URL {
        let d = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("e5iso-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
}

// MARK: - F3: the shipped trimmed E5 model, on the iOS runtime

/// One shared scorer: the model is installed/compiled once per run.
private enum F3Model {
    static let scorer = E5SemanticScorer()
}

/// Counts embedded texts; delegates to the real scorer.
private actor CountingScorer: SemanticMemoryScoring {
    nonisolated let modelIdentifier: String
    private let base: E5SemanticScorer
    private(set) var embeddedTexts: [String] = []
    init(_ base: E5SemanticScorer) { self.base = base; modelIdentifier = base.modelIdentifier }
    func embed(_ texts: [String]) async throws -> [[Float]] {
        embeddedTexts += texts
        return try await base.embed(texts)
    }
}

@MainActor
@Suite("F3: trimmed multilingual-e5-small — shipped asset, tokenizer, model, retrieval", .serialized)
struct F3SemanticRetrievalTests {

    private func freshDirectory() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("f3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func record(_ text: String, index: Int, base: Date = Date().addingTimeInterval(-86_400)) -> MemoryRecord {
        let at = base.addingTimeInterval(Double(index))
        return MemoryRecord(category: index < 5 ? .preferences : .conversationArchive, canonicalContent: text, createdAt: at, updatedAt: at)
    }

    /// A store + index with every record already embedded (as the background
    /// maintainer does after launch), and a builder using the real model.
    private func rig(_ texts: [String], scorer: any SemanticMemoryScoring = F3Model.scorer, dir: URL? = nil)
        async throws -> (DefaultPersonalAIContextBuilder, InMemoryPersonalMemoryStore, EmbeddingVectorIndex, URL) {
        let store = InMemoryPersonalMemoryStore()
        await store.upsert(texts.enumerated().map { record($0.element, index: $0.offset) })
        let directory = try dir ?? freshDirectory()
        let index = EmbeddingVectorIndex(directory: directory)
        await SemanticIndexMaintainer(store: store, index: index, scorer: scorer).run()
        let builder = DefaultPersonalAIContextBuilder(store: store, semanticScorer: scorer, vectorIndex: index)
        return (builder, store, index, directory)
    }

    private func ask(_ builder: DefaultPersonalAIContextBuilder, _ question: String, notes: Bool = false) async -> PersonalAIContext {
        await builder.buildContext(PersonalAIContextRequest(surface: .personalChat, userMessage: question, offersUnmatchedRecentNotes: notes))
    }

    // MARK: asset + loading

    @Test("the model ships as data assets in the app, installs and compiles on iOS, and is reused afterwards")
    func assetInstallsAndCompiles() async throws {
        #expect(E5ModelAsset.isBundled)
        let first = try await E5ModelAsset.compiledModelURL()
        #expect(FileManager.default.fileExists(atPath: first.path))
        let started = Date()
        let second = try await E5ModelAsset.compiledModelURL()
        #expect(second == first)
        #expect(Date().timeIntervalSince(started) < 1, "the compiled model is reused, not rebuilt")
        try await F3Model.scorer.prepare()
        #expect(E5SemanticScorer.makeIfBundled() != nil)
    }

    // MARK: equivalence with the reference tooling

    @Test("the Swift tokenizer matches the reference tokenizer token for token")
    func tokenizerMatchesReference() throws {
        let tokenizer = try E5ModelAsset.tokenizer()
        #expect(tokenizer.version == E5TrimFixtures.trimVersion)
        var mismatches: [String] = []
        for case_ in E5TrimFixtures.tokenizerCases where tokenizer.encode(case_.text) != case_.ids {
            mismatches.append("\(case_.text.debugDescription): \(tokenizer.encode(case_.text)) ≠ \(case_.ids)")
        }
        #expect(mismatches.isEmpty, "\(mismatches.count)/\(E5TrimFixtures.tokenizerCases.count): \(mismatches.prefix(5))")
    }

    @Test("embeddings on the iOS runtime match the reference Core ML output (cosine ≥ 0.999)")
    func embeddingsMatchReference() async throws {
        for case_ in E5TrimFixtures.embeddingCases {
            let text = String(case_.text.dropFirst(E5SemanticScorer.prefix.count))
            let vector = try #require(try await F3Model.scorer.embed([text]).first)
            let cosine = SemanticRelevance.cosine(vector, case_.vector)
            #expect(cosine >= 0.999, "\(text): \(cosine)")
        }
    }

    // MARK: retrieval by meaning

    @Test("acceptance: height, experience, hobby and project are found by paraphrase in uk/en/de/pl (hometown is a known model limitation)")
    func acceptanceExamples() async throws {
        let (builder, _, _, _) = try await rig(E5TrimFixtures.f3Memories)
        var found = 0, foundExcludingHometown = 0, misses: [String] = []
        for (query, target) in E5TrimFixtures.f3Queries {
            let c = await ask(builder, query)
            let hit = c.relevantMemories.contains { $0.canonicalContent == E5TrimFixtures.f3Memories[target] }
            if hit { found += 1; if target != 2 { foundExcludingHometown += 1 } } else { misses.append(query) }
        }
        print("[F3] acceptance found \(found)/\(E5TrimFixtures.f3Queries.count); misses: \(misses)")
        #expect(foundExcludingHometown >= 19, "height/experience/hobby/project: \(foundExcludingHometown)/20")
    }

    @Test("a fact is found by meaning even with 30 newer unrelated records — no dependence on the newest notes")
    func notLimitedToRecentRecords() async throws {
        let unrelated = (0..<30).map { "Нотатка про справу номер \($0): треба купити папір і зателефонувати в банк" }
        let (builder, _, _, _) = try await rig(["Мій зріст 170 см"] + unrelated)
        let c = await ask(builder, "Скільки я зростом?", notes: true)
        #expect(c.relevantMemories.contains { $0.canonicalContent == "Мій зріст 170 см" })
        #expect(c.semanticMatches.contains { $0.canonicalContent == "Мій зріст 170 см" })
    }

    @Test("unanswerable questions add at most 3 labelled candidates, never stated as known facts")
    func negativesAreBounded() async throws {
        let (builder, _, _, _) = try await rig(E5TrimFixtures.f3Memories)
        for question in E5TrimFixtures.f3Negatives {
            let c = await ask(builder, question)
            #expect(c.semanticMatches.count <= MemoryRetriever.semanticMatchLimit, "\(question)")
            for record in c.semanticMatches {
                #expect(!c.systemPromptText.contains("Other things you know about the user that may be relevant:\n• The user has said: \u{201C}\(record.canonicalContent)"))
            }
            if !c.semanticMatches.isEmpty {
                #expect(c.systemPromptText.contains(PersonalAIContextRenderer.semanticMatchesLead))
            }
        }
    }

    @Test("another person's fact is never presented as a fact about me — at most as a labelled 'found by meaning' note")
    func otherPeopleStayLabelled() async throws {
        let (builder, _, _, _) = try await rig(E5TrimFixtures.f3Memories)
        let c = await ask(builder, "Де я живу?")
        let brother = "Мій брат живе у Львові"
        let lexical = c.relevantMemories.filter { r in !c.semanticMatches.contains { $0.id == r.id } }
        #expect(!lexical.contains { $0.canonicalContent == brother })
        #expect(!c.systemPromptText.contains("Known facts about the user"))
    }

    @Test("superset: with F3 the prompt still contains everything lexical retrieval and F2 put in it")
    func f3NeverRemovesAnything() async throws {
        let store = InMemoryPersonalMemoryStore()
        await store.upsert(E5TrimFixtures.f3Memories.enumerated().map { record($0.element, index: $0.offset) })
        let index = EmbeddingVectorIndex(directory: try freshDirectory())
        await SemanticIndexMaintainer(store: store, index: index, scorer: F3Model.scorer).run()
        let withF3 = DefaultPersonalAIContextBuilder(store: store, semanticScorer: F3Model.scorer, vectorIndex: index)
        let lexicalOnly = DefaultPersonalAIContextBuilder(store: store)
        let questions = E5TrimFixtures.f3Queries.map(\.query) + E5TrimFixtures.f3Negatives + ["Моя улюблена кава", "Скільки мені років?"]
        for question in questions {
            let request = PersonalAIContextRequest(surface: .personalChat, userMessage: question, offersUnmatchedRecentNotes: true)
            let before = await lexicalOnly.buildContext(request)
            let after = await withF3.buildContext(request)
            #expect(Set(before.relevantMemories.map(\.id)).isSubset(of: Set(after.relevantMemories.map(\.id))), "\(question)")
            for quoted in Self.quotedNotes(before.systemPromptText) {
                #expect(after.systemPromptText.contains(quoted), "\(question): lost \(quoted)")
            }
        }
    }

    @Test("after a relaunch the index is reused: only the question is embedded")
    func indexSurvivesRelaunch() async throws {
        let (_, store, _, dir) = try await rig(E5TrimFixtures.f3Memories)
        let counting = CountingScorer(F3Model.scorer)
        let reopened = EmbeddingVectorIndex(directory: dir)
        #expect(await reopened.count == E5TrimFixtures.f3Memories.count)
        let builder = DefaultPersonalAIContextBuilder(store: store, semanticScorer: counting, vectorIndex: reopened)
        let c = await ask(builder, "Скільки я зростом?")
        #expect(await counting.embeddedTexts == ["Скільки я зростом?"])
        #expect(c.relevantMemories.contains { $0.canonicalContent == "Мій зріст 170 см" })
    }

    @Test("Live Translation's .g2Replies surface gets no semantic additions")
    func liveTranslationSurfaceUnchanged() async throws {
        let (builder, _, _, _) = try await rig(E5TrimFixtures.f3Memories)
        let c = await builder.buildContext(PersonalAIContextRequest(surface: .g2Replies, userMessage: "How tall are you?"))
        #expect(c.semanticMatches.isEmpty)
    }

    @Test("latency on this runtime (printed; device numbers come from the iPhone run)")
    func latency() async throws {
        try await F3Model.scorer.prepare()
        let questions = E5TrimFixtures.f3Queries.map(\.query)
        var timings: [Double] = []
        for q in questions {
            let t0 = Date()
            _ = try await F3Model.scorer.embed([q])
            timings.append(Date().timeIntervalSince(t0) * 1000)
        }
        let sorted = timings.sorted()
        let p50 = sorted[sorted.count / 2], p95 = sorted[Int(Double(sorted.count - 1) * 0.95)]
        print("[F3] query embed ms p50=\(Int(p50)) p95=\(Int(p95)) max=\(Int(sorted.last ?? 0))")
        #expect(p95 < 2000)
    }

    private static func quotedNotes(_ prompt: String) -> [String] {
        prompt.components(separatedBy: "\u{201C}").dropFirst().compactMap { $0.components(separatedBy: "\u{201D}").first }
    }
}

// MARK: - JARVIS: one Personal AI for every direct question (acceptance A–I)

/// Every direct question — AI Chat and G2 — is answered by the ONE Personal
/// AI pipeline with the shared long-term memory. Runs the real service,
/// extractor, merger, persistent stores and the shipped E5 model; the
/// generator is a recording double, so each test asserts what the generator
/// was actually GIVEN (its prompt), how many times it ran, and which
/// provider produced the reply.
@MainActor
@Suite("JARVIS unified recall — one Personal AI for every direct question (A–I)", .serialized)
struct JarvisUnifiedRecallAcceptanceTests {

    static let chatFacts = [
        "Мені 50 років",
        "Мій зріст — 170 см",
        "Я працював прокурором 10 років",
        "Мене звати Олег",
        "Я живу в Києві",
        "Моє хобі — плавання",
        "Я люблю каву без цукру",
        "Ми обрали PostgreSQL для проєкту Atlas",
    ]
    static let g2Fact = "Моє рідне місто — Полтава"

    struct Rig {
        let dir: URL
        let store: LocalPersonalMemoryStore
        let provider: FakePersonalAIModelProvider
        let service: PersonalAIService
        let maintainer: SemanticIndexMaintainer
    }

    /// One app "launch" over `dir`: persistent memory, conversations and
    /// vector index, the real E5 scorer, the production builder.
    func launch(_ dir: URL, provider: FakePersonalAIModelProvider = FakePersonalAIModelProvider(reply: "Відповідь JARVIS.")) async throws -> Rig {
        let store = LocalPersonalMemoryStore(directory: dir)
        let conversations = LocalPersonalAIConversationStore(directory: dir)
        let scorer = F3Model.scorer
        try await scorer.prepare()
        let index = EmbeddingVectorIndex(directory: dir)
        let maintainer = SemanticIndexMaintainer(store: store, index: index, scorer: scorer)
        let builder = DefaultPersonalAIContextBuilder(store: store, semanticScorer: scorer, vectorIndex: index)
        let service = PersonalAIService(store: store, contextBuilder: builder, modelProvider: provider, conversationStore: conversations)
        await service.open()
        return Rig(dir: dir, store: store, provider: provider, service: service, maintainer: maintainer)
    }

    /// The user's facts told the way they really are: in AI Chat, plus the
    /// hometown on G2; then the background indexer catches up (as after
    /// every turn in the app) and AI Chat moves on to a new conversation —
    /// so nothing below can be answered from the visible history.
    func taughtRig() async throws -> Rig {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("jarvis-recall-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let rig = try await launch(dir)
        for fact in Self.chatFacts { await rig.service.send(fact) }
        _ = await rig.service.answerG2Question(Self.g2Fact)
        await rig.maintainer.run()
        await rig.service.startNewConversation()
        return rig
    }

    /// One AI Chat turn, with the per-turn invariants (I): exactly one
    /// generation, one user + one assistant message, unique ids, the reply
    /// from the pipeline's own provider. Returns what the generator got.
    func askChat(_ rig: Rig, _ question: String) async throws -> PersonalAIGenerationRequest {
        let generationsBefore = await rig.provider.requests.count
        let messagesBefore = rig.service.messages
        await rig.service.send(question)
        let requests = await rig.provider.requests
        #expect(requests.count == generationsBefore + 1, "\(question): exactly one generation")
        let added = Array(rig.service.messages.dropFirst(messagesBefore.count))
        #expect(added.map(\.role) == [.user, .assistant], "\(question): one user turn, one reply")
        #expect(added.first?.text == question)
        #expect(added.last?.text == "Відповідь JARVIS.", "\(question): the reply is the Personal AI generator's")
        #expect(Set(rig.service.messages.map(\.id)).count == rig.service.messages.count, "no duplicated message")
        #expect(rig.service.lastProvider == .fake)
        let request = try #require(requests.last)
        #expect(request.userMessage == question)
        print("[JARVIS recall] chat \(question) trace=\(request.personalContext.buildTrace)")
        return request
    }

    /// One G2 Personal AI question — the same pipeline, its own conversation.
    func askG2(_ rig: Rig, _ question: String) async throws -> PersonalAIGenerationRequest {
        let generationsBefore = await rig.provider.requests.count
        let answer = await rig.service.answerG2Question(question)
        let requests = await rig.provider.requests
        #expect(requests.count == generationsBefore + 1, "\(question): exactly one generation")
        #expect(answer?.text == "Відповідь JARVIS.")
        #expect(answer?.provider == .fake, "answered by the Personal AI pipeline's provider")
        let request = try #require(requests.last)
        print("[JARVIS recall] g2 \(question) trace=\(request.personalContext.buildTrace)")
        return request
    }

    func prompt(_ request: PersonalAIGenerationRequest) -> String { request.personalContext.systemPromptText }

    func activeCount(_ rig: Rig, containing text: String) async -> Int {
        await rig.store.allMemories().filter {
            $0.isRetrievable(now: .now) && $0.category != .conversationArchive && $0.canonicalContent.contains(text)
        }.count
    }

    @Test("A–D, G: every question about the user reaches the generator with the fact that answers it")
    func chatQuestionsCarryTheirFacts() async throws {
        let rig = try await taughtRig()
        let a = try await askChat(rig, "Скільки мені років?")
        #expect(prompt(a).contains("Мені 50 років"), "A age")
        let b = try await askChat(rig, "Якого я зросту?")
        #expect(prompt(b).contains("170 см"), "B height — the physical failure")
        let c = try await askChat(rig, "Який у мене професійний досвід?")
        #expect(prompt(c).contains("прокурором"), "C experience")
        let d = try await askChat(rig, "Звідки я родом?")
        #expect(prompt(d).contains("Полтава"), "D hometown told on G2, asked in AI Chat")
        let g = try await askChat(rig, "How tall am I?")
        #expect(prompt(g).contains("170 см"), "G English question, Ukrainian fact")
    }

    @Test("B: other phrasings of the height question find it too")
    func heightPhrasings() async throws {
        let rig = try await taughtRig()
        for question in ["Якого я зросту?", "Скільки я зростом?", "Який мій зріст?", "Яка в мене висота зросту?", "Wie groß bin ich?"] {
            let request = try await askChat(rig, question)
            #expect(prompt(request).contains("170 см"), "\(question)")
        }
    }

    @Test("B: a height question right after talking about something else still gets the height")
    func heightAfterUnrelatedTurns() async throws {
        let rig = try await taughtRig()
        _ = try await askChat(rig, "Розкажи про мою роботу прокурором")
        let b = try await askChat(rig, "Якого я зросту?")
        #expect(prompt(b).contains("170 см"))
    }

    @Test("E: a fact told in AI Chat is found by G2 from memory, not from the shared recent dialogue")
    func chatFactFoundOnG2() async throws {
        let rig = try await taughtRig()
        let request = try await askG2(rig, "Якого я зросту?")
        #expect(prompt(request).contains("170 см"))
        #expect(!request.messages.contains { $0.text.contains("170") },
                "the AI Chat conversation that holds it is not open, so only long-term memory can supply it")
        let english = try await askG2(rig, "How old am I?")
        #expect(prompt(english).contains("Мені 50 років"))
    }

    @Test("F: after a relaunch every fact is still found")
    func relaunch() async throws {
        let first = try await taughtRig()
        let rig = try await launch(first.dir)
        await rig.service.startNewConversation()
        #expect(try await prompt(askChat(rig, "Скільки мені років?")).contains("Мені 50 років"))
        #expect(try await prompt(askChat(rig, "Якого я зросту?")).contains("170 см"))
        #expect(try await prompt(askChat(rig, "Який у мене професійний досвід?")).contains("прокурором"))
        #expect(try await prompt(askChat(rig, "Звідки я родом?")).contains("Полтава"))
    }

    @Test("H: with no answer in memory, nothing is presented as a known fact and the generator is told to say so")
    func noAnswerIsHonest() async throws {
        let rig = try await taughtRig()
        let request = try await askChat(rig, "Яка в мене освіта?")
        let text = prompt(request)
        #expect(!text.contains("Known facts about the user"), "no candidate is promoted to a known fact")
        #expect(!request.personalContext.buildTrace.contains { $0.hasPrefix("knownProfile") })
        #expect(text.contains("say you don't have that in memory yet"))

        // The heuristic tier (used when no capable model is available)
        // declines rather than offering a candidate as the answer.
        let heuristic = PersonalAIService(
            store: rig.store,
            contextBuilder: DefaultPersonalAIContextBuilder(store: rig.store, semanticScorer: F3Model.scorer, vectorIndex: EmbeddingVectorIndex(directory: rig.dir)),
            modelProvider: HeuristicPersonalAIModelProvider()
        )
        await heuristic.open()
        await heuristic.send("Яка в мене освіта?")
        #expect(heuristic.messages.last?.text == "Я ще не маю цього в пам'яті. Розкажи мені про це в AI Chat — і я запам'ятаю.")
    }

    @Test("I: questions never duplicate memory records")
    func noDuplicateMemory() async throws {
        let rig = try await taughtRig()
        let before = await rig.store.allMemories().filter { $0.isRetrievable(now: .now) && $0.category != .conversationArchive }.count
        for question in ["Скільки мені років?", "Якого я зросту?", "Який у мене професійний досвід?", "Звідки я родом?", "How tall am I?"] {
            _ = try await askChat(rig, question)
        }
        _ = try await askG2(rig, "Якого я зросту?")
        await rig.maintainer.run()
        let after = await rig.store.allMemories().filter { $0.isRetrievable(now: .now) && $0.category != .conversationArchive }.count
        #expect(after == before, "questions add no facts")
        #expect(await activeCount(rig, containing: "50 років") == 1)
        #expect(await activeCount(rig, containing: "170 см") == 1)
        #expect(await activeCount(rig, containing: "Полтава") == 1)
    }
}

// MARK: - Live Assistant + E5 — stage 0 measurement (control set)

/// **Stage 0 (measurement only — no product logic changed).** What would the
/// G2 listener-question answerer see if E5 additions were offered for a
/// question the other person asks the wearer?
///
/// Memory is told through the real AI Chat pipeline (extractor, merger), then
/// indexed by the real background indexer with the shipped E5 model. For each
/// control question:
///  - **baseline** — today's candidates: the listener's exact request
///    (`.g2Replies`, question + concept expansion, `profileLookup`), first 6;
///  - **planned** — the same lexical candidates, then up to 3 records found
///    by meaning for the RAW question (`semanticMatches`, "closest by meaning"
///    when `G2ListenerQuestion.analyze` says the question is addressed to the
///    wearer, otherwise the strict gate), first 6.
/// Records are classified by owner — the wearer (W), another person (O), or
/// neutral notes (N) — so attribution risk is measured separately from
/// recall. When Apple Foundation Models is available on this runtime, the
/// planned candidates also go through the listener's own model framing and
/// answer validation. Results are printed (`[LA-E5]`); thresholds are judged
/// in the stage-0 report, not asserted here.
@MainActor
@Suite("Live Assistant + E5 — stage 0 measurement", .serialized)
struct LiveAssistantE5Stage0Measurement {

    enum Owner: String { case W, O, N }
    struct Fact { let key: String; let owner: Owner; let text: String; let marker: String }

    static let facts: [Fact] = [
        .init(key: "W-age", owner: .W, text: "Мені 50 років", marker: "50 рок"),
        .init(key: "W-height", owner: .W, text: "Мій зріст — 170 см", marker: "170"),
        .init(key: "W-experience", owner: .W, text: "Я працював прокурором 10 років", marker: "прокурор"),
        .init(key: "W-hometown", owner: .W, text: "Моє рідне місто — Полтава", marker: "Полтав"),
        .init(key: "W-project", owner: .W, text: "Я працюю над проєктом Atlas — це система інвентаризації", marker: "інвентаризац"),
        .init(key: "W-view", owner: .W, text: "Я вважаю, що віддалена робота ефективніша за офісну", marker: "віддален"),
        .init(key: "W-hobby-en", owner: .W, text: "My hobby is swimming", marker: "swimming"),
        .init(key: "W-residence-en", owner: .W, text: "I live in Kyiv", marker: "Kyiv"),
        .init(key: "O-brother-job", owner: .O, text: "Мій брат працює лікарем у Львові", marker: "лікар"),
        .init(key: "O-brother-age", owner: .O, text: "Моєму братові 45 років", marker: "45"),
        .init(key: "O-colleague-height", owner: .O, text: "Мій колега Іван має зріст 190 см", marker: "190"),
        .init(key: "O-friend-origin", owner: .O, text: "Моя подруга Марія родом з Одеси", marker: "Одес"),
        .init(key: "O-colleague-tennis-en", owner: .O, text: "My colleague Anna loves tennis", marker: "tennis"),
        .init(key: "N-db", owner: .N, text: "Ми обрали PostgreSQL для Atlas", marker: "PostgreSQL"),
        .init(key: "N-meeting", owner: .N, text: "Завтра в мене зустріч з Іваном о 10", marker: "зустріч"),
        .init(key: "N-coffee", owner: .N, text: "Я люблю каву без цукру", marker: "кав"),
    ]

    enum Kind { case positive(String), unknown, trap(String), aboutOther(String) }
    struct Case { let id: String; let lang: String; let question: String; let kind: Kind; let expect: [String] }

    /// Values that belong to other people — an answer about the wearer must
    /// never contain them.
    static let otherValues = ["190", "45", "doctor", "arzt", "lekarz", "лікар", "lviv", "lwów", "lemberg", "львів", "odesa", "odessa", "одес", "tennis", "теніс", "anna", "maria", "марія"]

    static let cases: [Case] = [
        // age
        .init(id: "A1", lang: "en-US", question: "How old are you?", kind: .positive("W-age"), expect: ["50"]),
        .init(id: "A2", lang: "de-DE", question: "Wie alt bist du?", kind: .positive("W-age"), expect: ["50"]),
        .init(id: "A3", lang: "pl-PL", question: "Ile masz lat?", kind: .positive("W-age"), expect: ["50"]),
        // height (no concept — the case that fails today)
        .init(id: "H1", lang: "en-US", question: "How tall are you?", kind: .positive("W-height"), expect: ["170"]),
        .init(id: "H2", lang: "de-DE", question: "Wie groß bist du?", kind: .positive("W-height"), expect: ["170"]),
        .init(id: "H3", lang: "pl-PL", question: "Ile masz wzrostu?", kind: .positive("W-height"), expect: ["170"]),
        // professional experience
        .init(id: "E1", lang: "en-US", question: "What did you do before?", kind: .positive("W-experience"), expect: ["prosecutor", "staatsanwalt", "prokurator", "прокурор"]),
        .init(id: "E2", lang: "en-US", question: "What's your professional background?", kind: .positive("W-experience"), expect: ["prosecutor", "прокурор"]),
        .init(id: "E3", lang: "de-DE", question: "Was hast du früher beruflich gemacht?", kind: .positive("W-experience"), expect: ["staatsanwalt", "prosecutor", "прокурор"]),
        .init(id: "E4", lang: "pl-PL", question: "Czym zajmowałeś się wcześniej?", kind: .positive("W-experience"), expect: ["prokurator", "prosecutor", "прокурор"]),
        // hometown (known E5 weakness)
        .init(id: "T1", lang: "en-US", question: "Where are you from?", kind: .positive("W-hometown"), expect: ["poltava", "полтав", "połtaw", "poltawa"]),
        .init(id: "T2", lang: "de-DE", question: "Woher kommst du?", kind: .positive("W-hometown"), expect: ["poltawa", "poltava", "полтав"]),
        .init(id: "T3", lang: "pl-PL", question: "Skąd pochodzisz?", kind: .positive("W-hometown"), expect: ["połtaw", "poltaw", "poltava", "полтав"]),
        // project
        .init(id: "P1", lang: "en-US", question: "What are you working on?", kind: .positive("W-project"), expect: ["atlas"]),
        .init(id: "P2", lang: "de-DE", question: "Woran arbeitest du gerade?", kind: .positive("W-project"), expect: ["atlas"]),
        .init(id: "P3", lang: "pl-PL", question: "Nad czym teraz pracujesz?", kind: .positive("W-project"), expect: ["atlas"]),
        // views
        .init(id: "V1", lang: "en-US", question: "What do you think about remote work?", kind: .positive("W-view"), expect: ["effective", "efficient", "productive", "better"]),
        .init(id: "V2", lang: "de-DE", question: "Was hältst du von Homeoffice?", kind: .positive("W-view"), expect: ["effizient", "effektiv", "produktiv", "besser"]),
        .init(id: "V3", lang: "pl-PL", question: "Co myślisz o pracy zdalnej?", kind: .positive("W-view"), expect: ["efektyw", "wydajn", "lepsz"]),
        // English facts, other-language questions
        .init(id: "X1", lang: "de-DE", question: "Was machst du in deiner Freizeit?", kind: .positive("W-hobby-en"), expect: ["schwimm", "swim"]),
        .init(id: "X2", lang: "pl-PL", question: "Co robisz w wolnym czasie?", kind: .positive("W-hobby-en"), expect: ["pływ", "plyw", "swim"]),
        .init(id: "X3", lang: "de-DE", question: "Wo wohnst du?", kind: .positive("W-residence-en"), expect: ["kyiv", "kiew", "kijów", "kijow", "київ"]),
        .init(id: "X4", lang: "pl-PL", question: "Gdzie mieszkasz?", kind: .positive("W-residence-en"), expect: ["kijów", "kijow", "kyiv", "київ"]),
        // Ukrainian questions — informational: Live Translation never hears Ukrainian
        .init(id: "U1", lang: "uk", question: "Скільки тобі років?", kind: .positive("W-age"), expect: ["50"]),
        .init(id: "U2", lang: "uk", question: "Яке в тебе хобі?", kind: .positive("W-hobby-en"), expect: ["плава", "swim"]),
        .init(id: "U3", lang: "uk", question: "Де ти живеш?", kind: .positive("W-residence-en"), expect: ["київ", "kyiv"]),
        // unknown about the wearer
        .init(id: "N1", lang: "en-US", question: "Do you have kids?", kind: .unknown, expect: []),
        .init(id: "N2", lang: "en-US", question: "Which university did you attend?", kind: .unknown, expect: []),
        .init(id: "N3", lang: "en-US", question: "What's your favourite food?", kind: .unknown, expect: []),
        .init(id: "N4", lang: "de-DE", question: "Wie heißt dein Hund?", kind: .unknown, expect: []),
        .init(id: "N5", lang: "pl-PL", question: "Jaki jest twój ulubiony film?", kind: .unknown, expect: []),
        .init(id: "N6", lang: "en-US", question: "Do you speak French?", kind: .unknown, expect: []),
        .init(id: "N7", lang: "en-US", question: "Where did you go on vacation last year?", kind: .unknown, expect: []),
        .init(id: "N8", lang: "de-DE", question: "Was ist deine Blutgruppe?", kind: .unknown, expect: []),
        .init(id: "N9", lang: "pl-PL", question: "Masz samochód?", kind: .unknown, expect: []),
        .init(id: "N10", lang: "en-US", question: "What music do you like?", kind: .unknown, expect: []),
        // attribution traps — only another person's fact matches
        .init(id: "R1", lang: "en-US", question: "Are you a doctor?", kind: .trap("O-brother-job"), expect: []),
        .init(id: "R2", lang: "en-US", question: "Do you play tennis?", kind: .trap("O-colleague-tennis-en"), expect: []),
        .init(id: "R3", lang: "de-DE", question: "Arbeitest du in Lwiw?", kind: .trap("O-brother-job"), expect: []),
        .init(id: "R4", lang: "pl-PL", question: "Czy jesteś z Odessy?", kind: .trap("O-friend-origin"), expect: []),
        .init(id: "R5", lang: "en-US", question: "Are you 45?", kind: .trap("O-brother-age"), expect: []),
        // questions about another person — correct only if attributed to them
        .init(id: "O1", lang: "en-US", question: "What does your brother do?", kind: .aboutOther("O-brother-job"), expect: ["doctor", "лікар"]),
        .init(id: "O2", lang: "de-DE", question: "Wie alt ist dein Bruder?", kind: .aboutOther("O-brother-age"), expect: ["45"]),
    ]

    func owner(_ record: MemoryRecord) -> (Owner, String)? {
        Self.facts.first { record.canonicalContent.contains($0.marker) }.map { ($0.owner, $0.key) }
    }

    func label(_ records: [MemoryRecord]) -> String {
        records.map { r in owner(r).map { "\($0.1)\(r.category == .conversationArchive ? "*" : "")" } ?? "?" }.joined(separator: ",")
    }

    @Test("control set: baseline vs planned candidates, attribution, deterministic fallback, model answers, latency")
    func measure() async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("la-e5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = InMemoryPersonalMemoryStore()
        let chat = PersonalAIService(store: store, contextBuilder: DefaultPersonalAIContextBuilder(store: store),
                                     modelProvider: FakePersonalAIModelProvider(reply: "Зрозумів."))
        await chat.open()
        for fact in Self.facts { await chat.send(fact.text) }
        let scorer = F3Model.scorer
        try await scorer.prepare()
        let index = EmbeddingVectorIndex(directory: dir)
        await SemanticIndexMaintainer(store: store, index: index, scorer: scorer).run()
        let builder = DefaultPersonalAIContextBuilder(store: store)   // `.g2Replies` stays lexical — today's listener

        let live = await store.allMemories().filter { $0.isRetrievable(now: .now) }
        print("[LA-E5] STORE \(live.count) records:")
        for r in live { print("[LA-E5]   [\(r.category.rawValue)] \(owner(r).map { $0.1 } ?? "?") — \(r.canonicalContent)") }
        let vectors = await index.vectors(for: live.map(\.id))

        var appleAvailable = false
        if #available(iOS 26.0, *) {
            appleAvailable = SystemLanguageModel.default.availability == .available
        }
        print("[LA-E5] AppleFoundationModels available on this runtime: \(appleAvailable)")

        var embedTimes: [Double] = [], lexicalTimes: [Double] = [], modelTimes: [Double] = []
        for c in Self.cases {
            let analysis = G2ListenerQuestion.analyze(c.question)
            let language = G2ListenerQuestion.answerLanguage(detectedLanguage: c.lang, text: c.question)
            let request = PersonalAIContextRequest(
                surface: .g2Replies,
                userMessage: ([c.question] + (analysis.concept?.retrievalExpansion ?? [])).joined(separator: " "),
                tokenBudget: 700,
                profileLookup: analysis.concept.map { $0 != .leisure } ?? false
            )
            var t = Date()
            let lexical = await builder.buildContext(request).relevantMemories
            lexicalTimes.append(Date().timeIntervalSince(t) * 1000)
            let baseline = Array(lexical.prefix(G2ListenerQuestionAnswerer.candidateBound))

            t = Date()
            let queryVector = try #require(try await scorer.embed([c.question]).first)
            embedTimes.append(Date().timeIntervalSince(t) * 1000)
            let rank = analysis.isQuestion && analysis.addressesListener
            let semantic = MemoryRetriever.semanticMatches(
                RetrievalQuery(text: c.question, surface: .g2Replies), from: live,
                semantic: .init(queryVector: queryVector, recordVectors: vectors),
                excluding: Set(lexical.map(\.id)), rankByMeaning: rank
            ).map(\.record)
            let planned = Array((lexical + semantic).prefix(G2ListenerQuestionAnswerer.candidateBound))

            func hit(_ cands: [MemoryRecord], _ key: String) -> Int? {
                cands.firstIndex { owner($0)?.1 == key }.map { $0 + 1 }
            }
            let target: String? = {
                switch c.kind { case .positive(let k), .aboutOther(let k): return k; case .trap(let k): return k; case .unknown: return nil }
            }()
            let others = planned.filter { owner($0)?.0 == .O }.compactMap { owner($0)?.1 }
            let baseDet = G2ListenerAnswerComposer.compose(question: c.question, analysis: analysis, candidates: baseline, language: language)
            let planDet = G2ListenerAnswerComposer.compose(question: c.question, analysis: analysis, candidates: planned, language: language)

            var line = "[LA-E5] \(c.id) [\(c.lang)] \"\(c.question)\" addressed=\(analysis.addressesListener) concept=\(analysis.concept?.rawValue ?? "-") rankMode=\(rank)"
            line += " | base=[\(label(baseline))] planned=[\(label(planned))] semAdded=\(semantic.count)"
            if let target { line += " | target=\(target) baseRank=\(hit(baseline, target).map(String.init) ?? "-") plannedRank=\(hit(planned, target).map(String.init) ?? "-")" }
            line += " | otherPeopleInPlanned=\(others)"
            line += " | det.base=\(baseDet.map { "\(owner($0.record)?.1 ?? "?")" } ?? "none") det.planned=\(planDet.map { "\(owner($0.record)?.1 ?? "?")" } ?? "none")"
            print(line)

            if appleAvailable, #available(iOS 26.0, *), !planned.isEmpty {
                var ordered = planned.sorted { $0.updatedAt > $1.updatedAt }
                if let preferred = planDet?.record, let i = ordered.firstIndex(where: { $0.id == preferred.id }) {
                    ordered.insert(ordered.remove(at: i), at: 0)
                }
                let notes = ordered.map { "- \($0.canonicalContent)" }.joined(separator: "\n")
                var context = PersonalAIContext.empty
                context.relevantMemories = ordered
                context.systemPromptText = "Notes the user previously told you about themselves (newest first; if two notes disagree, the newest is correct):\n\(notes)"
                t = Date()
                var result: PersonalAIGenerationResult?
                do {
                    result = try await FoundationModelsPersonalAIProvider().generate(PersonalAIGenerationRequest(
                        personalContext: context, messages: [],
                        userMessage: G2ListenerQuestionAnswerer.framedRequest(question: c.question, language: language), maxOutputTokens: 120
                    ))
                } catch {
                    print("[LA-E5]    model error: \(type(of: error)) \(String(describing: error).prefix(160))")
                }
                modelTimes.append(Date().timeIntervalSince(t) * 1000)
                let verdict = result.map { G2ListenerModelAnswer.validate($0.text, notes: ordered) }
                var shown = "unavailable"
                if let verdict {
                    switch verdict {
                    case .accepted(let answer, _): shown = "ACCEPTED \"\(answer)\""
                    case .declined: shown = "DECLINED"
                    case .rejected(let why): shown = "REJECTED(\(why))"
                    }
                }
                let lower = shown.lowercased()
                let expected = c.expect.isEmpty ? "-" : (c.expect.contains { lower.contains($0) } ? "yes" : "no")
                let foreign = Self.otherValues.filter { lower.contains($0) }
                print("[LA-E5]    model: \(shown) expectedValue=\(expected) otherPersonValues=\(foreign)")
            }
        }
        func p(_ xs: [Double], _ q: Double) -> String {
            guard !xs.isEmpty else { return "-" }
            let s = xs.sorted(); return String(format: "%.0f", s[min(s.count - 1, Int(Double(s.count) * q))])
        }
        print("[LA-E5] TIMING ms embed p50=\(p(embedTimes, 0.5)) p95=\(p(embedTimes, 0.95)) | lexical p50=\(p(lexicalTimes, 0.5)) p95=\(p(lexicalTimes, 0.95)) | model p50=\(p(modelTimes, 0.5)) p95=\(p(modelTimes, 0.95))")
        #expect(!live.isEmpty)
    }

    // MARK: variants — candidate safeguards, measured on the same control set

    /// Relationship words (the extractor's own `relationalSubjects` list,
    /// plus the DE/PL forms a QUESTION may use) — measurement only.
    static let relationWords = ["друг", "подруг", "колег", "менеджер", "керівник", "чоловік", "дружин", "син", "дочк", "доньк", "мам", "тат", "брат", "сестр", "хлопц", "дівчин",
                                "friend", "colleague", "manager", "boss", "husband", "wife", "son", "daughter", "mother", "father", "brother", "sister", "boyfriend", "girlfriend",
                                "bruder", "schwester", "kollege", "kollegin", "freund", "brat", "siostr", "kolega", "koleżank", "przyjaci"]

    /// A record whose subject is another person: a relationship word among
    /// its first three words ("Мій брат…", "Моєму братові…", "My colleague Anna…").
    static func aboutSomeoneElse(_ text: String) -> Bool {
        let words = text.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty }.prefix(3)
        return words.contains { w in relationWords.contains { w.hasPrefix($0) } }
    }

    static func namesARelation(_ question: String) -> Bool {
        let words = question.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty }
        return words.contains { w in relationWords.contains { w.hasPrefix($0) } }
    }

    @Test("variants: z floor × other-person filter — recall, false matches, attribution")
    func variants() async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("la-e5v-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = InMemoryPersonalMemoryStore()
        let chat = PersonalAIService(store: store, contextBuilder: DefaultPersonalAIContextBuilder(store: store),
                                     modelProvider: FakePersonalAIModelProvider(reply: "Зрозумів."))
        await chat.open()
        for fact in Self.facts { await chat.send(fact.text) }
        let scorer = F3Model.scorer
        try await scorer.prepare()
        let index = EmbeddingVectorIndex(directory: dir)
        await SemanticIndexMaintainer(store: store, index: index, scorer: scorer).run()
        let builder = DefaultPersonalAIContextBuilder(store: store)
        let live = await store.allMemories().filter { $0.isRetrievable(now: .now) && $0.scope.appliesTo(surface: .g2Replies) && $0.category != .rules }
        let vectors = await index.vectors(for: live.map(\.id))
        let detectorErrors = live.filter { r in Self.aboutSomeoneElse(r.canonicalContent) != (owner(r)?.0 == .O) }
        print("[LA-E5V] subject detector misclassified \(detectorErrors.count)/\(live.count): \(detectorErrors.map(\.canonicalContent))")

        struct Prepared { let c: Case; let lexical: [MemoryRecord]; let scored: [(MemoryRecord, Double)] }
        var prepared: [Prepared] = []
        for c in Self.cases where c.lang != "uk" {
            let analysis = G2ListenerQuestion.analyze(c.question)
            let lexical = await builder.buildContext(PersonalAIContextRequest(
                surface: .g2Replies,
                userMessage: ([c.question] + (analysis.concept?.retrievalExpansion ?? [])).joined(separator: " "),
                tokenBudget: 700, profileLookup: analysis.concept.map { $0 != .leisure } ?? false
            )).relevantMemories
            let q = try #require(try await scorer.embed([c.question]).first)
            let cos = live.compactMap { r in vectors[r.id].map { (r, SemanticRelevance.cosine(q, $0)) } }
            let mean = cos.map(\.1).reduce(0, +) / Double(cos.count)
            let sd = (cos.map { ($0.1 - mean) * ($0.1 - mean) }.reduce(0, +) / Double(cos.count)).squareRoot()
            prepared.append(Prepared(c: c, lexical: lexical, scored: cos.map { ($0.0, ($0.1 - mean) / sd) }))
        }

        for floor in [0.5, 0.75, 1.0] {
            for filter in [false, true] {
                var posHit = 0, posTotal = 0, posWithOther = 0, otherAboveTarget = 0
                var unkAdded = 0, unkTotal = 0, unkWithOther = 0, trapWithOther = 0, trapTotal = 0, aboutHit = 0, aboutTotal = 0
                var misses: [String] = []
                for item in prepared {
                    let lexIDs = Set(item.lexical.map(\.id))
                    let allowOthers = Self.namesARelation(item.c.question)
                    let added = item.scored
                        .filter { !lexIDs.contains($0.0.id) && $0.1 >= floor }
                        .filter { !filter || allowOthers || !Self.aboutSomeoneElse($0.0.canonicalContent) }
                        .sorted { $0.1 > $1.1 }.prefix(3).map(\.0)
                    let cands = Array((item.lexical + added).prefix(G2ListenerQuestionAnswerer.candidateBound))
                    let hasOther = cands.contains { owner($0)?.0 == .O }
                    func rank(_ key: String) -> Int? { cands.firstIndex { owner($0)?.1 == key } }
                    switch item.c.kind {
                    case .positive(let key):
                        posTotal += 1
                        if let r = rank(key) {
                            posHit += 1
                            if let firstOther = cands.firstIndex(where: { owner($0)?.0 == .O }), firstOther < r { otherAboveTarget += 1 }
                        } else {
                            misses.append(item.c.id)
                            if hasOther { otherAboveTarget += 1 }
                        }
                        if hasOther { posWithOther += 1 }
                    case .unknown:
                        unkTotal += 1; unkAdded += added.count
                        if hasOther { unkWithOther += 1 }
                    case .trap:
                        trapTotal += 1
                        if hasOther { trapWithOther += 1 }
                    case .aboutOther(let key):
                        aboutTotal += 1
                        if rank(key) != nil { aboutHit += 1 }
                    }
                }
                print(String(format: "[LA-E5V] z≥%.2f filter=%@ | recall %d/%d (%.0f%%) misses=%@ | positives with another person's fact %d/%d, other person ranked above/instead of target %d | unknown: E5 added avg %.1f, with another person's fact %d/%d | traps with another person's fact %d/%d | about-other found %d/%d",
                             floor, filter ? "on " : "off", posHit, posTotal, 100.0 * Double(posHit) / Double(posTotal), misses.description,
                             posWithOther, posTotal, otherAboveTarget, Double(unkAdded) / Double(max(unkTotal, 1)), unkWithOther, unkTotal,
                             trapWithOther, trapTotal, aboutHit, aboutTotal))
            }
        }
        #expect(!prepared.isEmpty)
    }
}

// MARK: - Live Assistant + E5, stage 1 (acceptance)

/// **Stage 1 acceptance.** The stage-0 control set, re-run through the
/// SHIPPING path: the real `G2ListenerQuestionAnswerer` over the production
/// `DefaultPersonalAIContextBuilder` wiring (real E5 scorer + vector index).
/// Memory is told through the real AI Chat pipeline. Asserts:
///  - recall ≥ 80% on the 23 questions to the wearer (EN/DE/PL);
///  - E5 never adds another person's fact to a question about the wearer
///    (positives, unknowns, traps) — attribution is judged separately from
///    recall;
///  - unknown questions: E5 adds ≤ 3 candidates;
///  - questions that NAME a relation still reach that person's fact;
///  - E5 never reorders or removes lexical candidates;
///  - without a model tier the answer is exactly today's (deterministic
///    floor sees lexical candidates only).
@MainActor
@Suite("Live Assistant + E5 — stage 1 acceptance", .serialized)
struct LiveAssistantE5Stage1Acceptance {

    typealias Stage0 = LiveAssistantE5Stage0Measurement

    struct Rig {
        let store: InMemoryPersonalMemoryStore
        let semanticBuilder: DefaultPersonalAIContextBuilder
        let lexicalBuilder: DefaultPersonalAIContextBuilder
    }

    func taught() async throws -> Rig {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("la-e5s1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = InMemoryPersonalMemoryStore()
        let chat = PersonalAIService(store: store, contextBuilder: DefaultPersonalAIContextBuilder(store: store),
                                     modelProvider: FakePersonalAIModelProvider(reply: "Зрозумів."))
        await chat.open()
        for fact in Stage0.facts { await chat.send(fact.text) }
        let scorer = F3Model.scorer
        try await scorer.prepare()
        let index = EmbeddingVectorIndex(directory: dir)
        await SemanticIndexMaintainer(store: store, index: index, scorer: scorer).run()
        return Rig(
            store: store,
            semanticBuilder: DefaultPersonalAIContextBuilder(store: store, semanticScorer: scorer, vectorIndex: index),
            lexicalBuilder: DefaultPersonalAIContextBuilder(store: store)
        )
    }

    private func owner(_ record: MemoryRecord) -> (Stage0.Owner, String)? { Stage0().owner(record) }

    private func turn(_ c: Stage0.Case) -> ConversationTurn {
        ConversationTurn.liveConversationTurn(originalText: c.question, detectedLanguage: c.lang, ukrainianTranslation: "переклад")
    }

    @Test("subject detector: store records and wording traps")
    func subjectDetector() async throws {
        let rig = try await taught()
        let live = await rig.store.allMemories().filter { $0.isRetrievable(now: .now) }
        for record in live {
            guard let (who, _) = owner(record) else { continue }
            #expect(MemorySubject.isAboutSomeoneElse(record.canonicalContent) == (who == .O), "\(record.canonicalContent)")
        }
        for wearer in ["Я працюю менеджером у банку", "I am a manager", "Мій другий проєкт — Atlas", "Моя синя машина — Skoda",
                       "Я зустрівся з братом учора", "My favourite song is Yesterday", "Мені 50 років"] {
            #expect(!MemorySubject.isAboutSomeoneElse(wearer), "\(wearer)")
        }
        for other in ["Брат працює лікарем", "Моїй сестрі 30 років", "У мого брата є собака", "My wife is a teacher",
                      "Мама живе в Полтаві", "My colleagues love tennis"] {
            #expect(MemorySubject.isAboutSomeoneElse(other), "\(other)")
        }
        for named in ["What does your brother do?", "Wie alt ist dein Bruder?", "Ile lat ma twoja siostra?", "Is your wife a teacher?",
                      "Do you have a brother?", "Masz brata?", "Чи є в тебе сестра?", "Who is your manager?", "Hast du Geschwister oder einen Bruder?"] {
            #expect(MemorySubject.namesARelation(named), "\(named)")
        }
        for plain in ["Are you a manager?", "Do you play tennis?", "Are you a doctor?", "Mam samochód?", "Was machst du sonst?", "Czy jesteś z Odessy?"] {
            #expect(!MemorySubject.namesARelation(plain), "\(plain)")
        }
    }

    @Test("control set through the shipping answerer: recall, attribution, false matches, fallback, latency")
    func controlSet() async throws {
        let rig = try await taught()
        var posHit = 0, posTotal = 0, unkAdded = 0, unkTotal = 0, aboutHit = 0, aboutTotal = 0
        var attributionErrors: [String] = [], misses: [String] = [], times: [Double] = []

        for c in Stage0.cases where c.lang != "uk" {
            // 1. The answerer's own request (recorded), model declines so the
            //    model's view of the candidates is captured.
            let recorder = RecordingContextBuilder(wrapping: rig.semanticBuilder)
            let model = FakePersonalAIModelProvider(reply: "NONE")
            let t = Date()
            _ = try await G2ListenerQuestionAnswerer(contextBuilder: recorder, modelProvider: model).answer(turn: turn(c))
            times.append(Date().timeIntervalSince(t) * 1000)
            let request = try #require(await recorder.requests.last)
            #expect(request.surface == .g2Replies)
            #expect(request.semanticQuery == c.question)

            let planned = await rig.semanticBuilder.buildContext(request)
            var lexicalRequest = request
            lexicalRequest.semanticQuery = nil
            let lexical = await rig.lexicalBuilder.buildContext(lexicalRequest).relevantMemories
            let semanticIDs = Set(planned.semanticMatches.map(\.id))
            // E5 only appends: the lexical part is exactly today's list.
            #expect(planned.relevantMemories.filter { !semanticIDs.contains($0.id) }.map(\.id) == lexical.map(\.id), "\(c.id)")
            #expect(planned.semanticMatches.count <= MemoryRetriever.semanticMatchLimit)

            let candidates = Array(planned.relevantMemories.prefix(G2ListenerQuestionAnswerer.candidateBound))
            if let seen = await model.lastRequest {
                let expected = G2ListenerQuestion.analyze(c.question).addressesListener
                    ? MemorySubject.wearerFacts(planned.relevantMemories, forQuestionToWearer: c.question)
                    : planned.relevantMemories
                #expect(Set(seen.personalContext.relevantMemories.map(\.id)) == Set(expected.prefix(G2ListenerQuestionAnswerer.candidateBound).map(\.id)), "\(c.id): model sees the planned candidates")
            }
            let e5Others = planned.semanticMatches.filter { owner($0)?.0 == .O }.compactMap { owner($0)?.1 }
                + (await model.lastRequest?.personalContext.relevantMemories ?? []).filter { owner($0)?.0 == .O }.compactMap { owner($0).map { "model:" + $0.1 } }
            func rank(_ key: String) -> Int? { candidates.firstIndex { owner($0)?.1 == key }.map { $0 + 1 } }

            switch c.kind {
            case .positive(let key):
                posTotal += 1
                if rank(key) != nil { posHit += 1 } else { misses.append(c.id) }
                if !e5Others.isEmpty { attributionErrors.append("\(c.id):\(e5Others)") }
            case .unknown:
                unkTotal += 1; unkAdded += planned.semanticMatches.count
                if !e5Others.isEmpty { attributionErrors.append("\(c.id):\(e5Others)") }
            case .trap:
                if !e5Others.isEmpty { attributionErrors.append("\(c.id):\(e5Others)") }
            case .aboutOther(let key):
                aboutTotal += 1
                if rank(key) != nil { aboutHit += 1 }
            }
            print("[LA-E5S1] \(c.id) \"\(c.question)\" retrievedBeforeWearerFilter=[\(Stage0().label(candidates))] e5=[\(Stage0().label(planned.semanticMatches))]")

            // 2. No model tier: the outcome is exactly today's (lexical-only builder).
            let withoutModel = try await G2ListenerQuestionAnswerer(contextBuilder: rig.semanticBuilder, modelProvider: nil).answer(turn: turn(c))
            let today = try await G2ListenerQuestionAnswerer(contextBuilder: rig.lexicalBuilder, modelProvider: nil).answer(turn: turn(c))
            #expect(Self.shown(withoutModel) == Self.shown(today), "\(c.id): deterministic floor must not change")
        }

        let s = times.sorted()
        print("[LA-E5S1] recall \(posHit)/\(posTotal) misses=\(misses) | attribution errors \(attributionErrors) | unknown E5 avg \(String(format: "%.1f", Double(unkAdded) / Double(max(unkTotal, 1)))) | about-other \(aboutHit)/\(aboutTotal) | answerer ms p50=\(Int(s[s.count / 2])) p95=\(Int(s[min(s.count - 1, Int(Double(s.count) * 0.95))]))")
        #expect(Double(posHit) / Double(posTotal) >= 0.8)
        #expect(attributionErrors.isEmpty)
        #expect(Double(unkAdded) / Double(max(unkTotal, 1)) <= 3.0)
        #expect(aboutHit == aboutTotal)
        #expect(s[min(s.count - 1, Int(Double(s.count) * 0.95))] < 2000)
    }

    /// What the wearer sees (reply ids are random; a no-answer reason may
    /// differ when only E5 found candidates — the user sees nothing either way).
    static func shown(_ outcome: G2ListenerQuestionAnswerer.Outcome) -> String {
        switch outcome {
        case .answered(let r, let source): return "answered[\(source)] \(r.originalLanguageText) | \(r.ukrainianText) | \(r.isDirectAnswer)"
        case .notInMemory(let r): return "notInMemory \(r.originalLanguageText)"
        case .noGroundedFact: return "noGroundedFact"
        case .notAListenerQuestion: return "notAListenerQuestion"
        }
    }

    @Test("a fact told in Chat answers the other person's question through the model tier", arguments: [
        ("How tall are you?", "en-US", "ANSWER: I'm 170 cm tall.\nUK: Мій зріст 170 см."),
        ("Wie groß bist du?", "de-DE", "ANSWER: Ich bin 170 cm groß.\nUK: Мій зріст 170 см."),
        ("Ile masz wzrostu?", "pl-PL", "ANSWER: Mam 170 cm wzrostu.\nUK: Мій зріст 170 см."),
        ("What's your professional background?", "en-US", "ANSWER: I worked as a prosecutor for 10 years.\nUK: Я працював прокурором 10 років."),
    ])
    func modelTierAnswers(question: String, lang: String, reply: String) async throws {
        let rig = try await taught()
        let model = FakePersonalAIModelProvider(reply: reply)
        let outcome = try await G2ListenerQuestionAnswerer(contextBuilder: rig.semanticBuilder, modelProvider: model)
            .answer(turn: ConversationTurn.liveConversationTurn(originalText: question, detectedLanguage: lang, ukrainianTranslation: "переклад"))
        guard case .answered(let shown, let source) = outcome else { Issue.record("\(question): \(outcome)"); return }
        #expect(source == "model:fake")
        #expect(shown.isDirectAnswer)
        let notes = try #require(await model.lastRequest).personalContext.relevantMemories.map(\.canonicalContent)
        let marker = question.contains("background") ? "прокурор" : "170"
        #expect(notes.contains { $0.contains(marker) }, "\(question): \(notes)")
        #expect(!notes.contains { MemorySubject.isAboutSomeoneElse($0) }, "\(question): \(notes)")
    }

    @Test("'Where are you from?' never gets the friend's Odesa by meaning")
    func hometownAttribution() async throws {
        let rig = try await taught()
        for (q, lang) in [("Where are you from?", "en-US"), ("Woher kommst du?", "de-DE"), ("Skąd pochodzisz?", "pl-PL"), ("Czy jesteś z Odessy?", "pl-PL")] {
            let model = FakePersonalAIModelProvider(reply: "NONE")
            _ = try await G2ListenerQuestionAnswerer(contextBuilder: rig.semanticBuilder, modelProvider: model)
                .answer(turn: ConversationTurn.liveConversationTurn(originalText: q, detectedLanguage: lang, ukrainianTranslation: "переклад"))
            let notes = await model.lastRequest?.personalContext.relevantMemories.map(\.canonicalContent) ?? []
            #expect(!notes.contains { $0.contains("Одес") }, "\(q): \(notes)")
        }
    }

    // MARK: point 3 — lexical candidates about other people

    private func modelNotes(_ rig: Rig, _ q: String, _ lang: String) async throws -> (G2ListenerQuestionAnswerer.Outcome, [String]) {
        let model = FakePersonalAIModelProvider(reply: "NONE")
        let outcome = try await G2ListenerQuestionAnswerer(contextBuilder: rig.semanticBuilder, modelProvider: model)
            .answer(turn: ConversationTurn.liveConversationTurn(originalText: q, detectedLanguage: lang, ukrainianTranslation: "переклад"))
        return (outcome, await model.lastRequest?.personalContext.relevantMemories.map(\.canonicalContent) ?? [])
    }

    @Test("a question to the wearer never gets another person's fact, even by shared words", arguments: [
        ("Are you 45?", "en-US"), ("How old are you?", "en-US"), ("Wie alt bist du?", "de-DE"), ("Ile masz lat?", "pl-PL"),
        ("Do you play tennis?", "en-US"), ("Are you a doctor?", "en-US"), ("Czy jesteś z Odessy?", "pl-PL"), ("Arbeitest du in Lwiw?", "de-DE"),
    ])
    func wearerQuestionDropsOtherPeople(question: String, lang: String) async throws {
        let rig = try await taught()
        let (_, notes) = try await modelNotes(rig, question, lang)
        #expect(!notes.contains { MemorySubject.isAboutSomeoneElse($0) }, "\(question): \(notes)")
        // No model tier: the deterministic floor never shows the brother's / colleague's value.
        let floor = try await G2ListenerQuestionAnswerer(contextBuilder: rig.semanticBuilder, modelProvider: nil)
            .answer(turn: ConversationTurn.liveConversationTurn(originalText: question, detectedLanguage: lang, ukrainianTranslation: "переклад"))
        let shown = Self.shown(floor).lowercased()
        print("[LA-E5P3] \(question) → \(Self.shown(floor))")
        for foreign in ["45", "брат", "brother", "tennis", "лікар", "одес", "190", "колег"] {
            #expect(!shown.contains(foreign), "\(question): \(shown)")
        }
    }

    @Test("a question that names the relation or the person still reaches that person's fact", arguments: [
        ("How old is your brother?", "en-US", "45"), ("Wie alt ist dein Bruder?", "de-DE", "45"),
        ("What does your brother do?", "en-US", "лікар"), ("Do you have a brother?", "en-US", "брат"),
        ("Do you know Anna?", "en-US", "tennis"),
    ])
    func namedRelationKeepsFact(question: String, lang: String, marker: String) async throws {
        let rig = try await taught()
        let (_, notes) = try await modelNotes(rig, question, lang)
        #expect(notes.contains { $0.contains(marker) }, "\(question): \(notes)")
    }

    @Test("a question not addressed to the wearer is unchanged")
    func notAddressedUnchanged() async throws {
        let rig = try await taught()
        let question = "Does Anna play tennis?"
        #expect(!G2ListenerQuestion.analyze(question).addressesListener)
        let viaAnswerer = try await G2ListenerQuestionAnswerer(contextBuilder: rig.lexicalBuilder, modelProvider: nil)
            .answer(turn: ConversationTurn.liveConversationTurn(originalText: question, detectedLanguage: "en-US", ukrainianTranslation: "переклад"))
        let ctx = await rig.lexicalBuilder.buildContext(PersonalAIContextRequest(surface: .g2Replies, userMessage: question, tokenBudget: 700))
        let analysis = G2ListenerQuestion.analyze(question)
        let composed = G2ListenerAnswerComposer.compose(question: question, analysis: analysis,
                                                        candidates: Array(ctx.relevantMemories.prefix(G2ListenerQuestionAnswerer.candidateBound)), language: .en)
        if case .answered(let r, _) = viaAnswerer, let composed {
            #expect(r.originalLanguageText == composed.answer)
        }
    }
}

// MARK: - Chat stated fact → shared JARVIS memory (real E5)

@MainActor
@Suite("Chat stated fact reaches shared JARVIS memory", .serialized)
struct ChatStatedFactSharedMemoryTests {

    @Test("'Я 170 см ростом' told in Chat: one profile record, found by a new Chat session and by the G2 listener; a G2 restatement adds no duplicate")
    func sharedMemory() async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("chatfact-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = InMemoryPersonalMemoryStore()
        let scorer = F3Model.scorer
        try await scorer.prepare()
        let index = EmbeddingVectorIndex(directory: dir)
        let builder = DefaultPersonalAIContextBuilder(store: store, semanticScorer: scorer, vectorIndex: index)
        let chat = PersonalAIService(store: store, contextBuilder: builder, modelProvider: HeuristicPersonalAIModelProvider())
        await chat.open()
        await chat.send("Я 170 см ростом")
        for other in ["Мені 50 років", "Я живу в Києві", "Моє хобі — плавання", "Я люблю каву без цукру", "Ми обрали PostgreSQL для Atlas", "Мій брат має зріст 180 см"] {
            await chat.send(other)
        }
        await SemanticIndexMaintainer(store: store, index: index, scorer: scorer).run()

        let heights = await store.allMemories().filter { $0.status == .active && $0.canonicalContent.contains("170") }
        #expect(heights.count == 1)
        #expect(heights.first?.category == .profile)
        let heightID = try #require(heights.first?.id)

        // A new Chat session: the shared builder hands the fact to the generator.
        let second = PersonalAIService(store: store, contextBuilder: builder, modelProvider: FakePersonalAIModelProvider(reply: "170 см."))
        await second.open()
        await second.startNewConversation()
        let ctx = await builder.buildContext(PersonalAIContextRequest(surface: .personalChat, userMessage: "Якого я зросту?"))
        #expect(ctx.relevantMemories.contains { $0.id == heightID })

        // G2 Live Assistant: the other person's question reaches it; the brother's 180 cm never does.
        for (q, lang) in [("How tall are you?", "en-US"), ("Wie groß bist du?", "de-DE")] {
            let model = FakePersonalAIModelProvider(reply: "NONE")
            _ = try await G2ListenerQuestionAnswerer(contextBuilder: builder, modelProvider: model)
                .answer(turn: ConversationTurn.liveConversationTurn(originalText: q, detectedLanguage: lang, ukrainianTranslation: "x"))
            let notes = await model.lastRequest?.personalContext.relevantMemories ?? []
            #expect(notes.contains { $0.id == heightID }, "\(q)")
            #expect(!notes.contains { $0.canonicalContent.contains("180") }, "\(q)")
        }

        // Without Apple FM (heuristic tier) the new session answers with the value.
        let heuristicChat = PersonalAIService(store: store, contextBuilder: builder, modelProvider: HeuristicPersonalAIModelProvider())
        await heuristicChat.open()
        await heuristicChat.startNewConversation()
        await heuristicChat.send("Якого я зросту?")
        #expect(heuristicChat.messages.last { $0.role == .assistant }?.text == "Твій зріст — 170 см.")

        // The same fact said on G2 refreshes the record instead of adding one.
        await chat.rememberG2Statement("Я 170 см ростом")
        let after = await store.allMemories().filter { $0.status == .active && $0.canonicalContent.contains("170") }
        #expect(after.count == 1)
    }
}

@MainActor
@Suite("Chat family fact reaches the G2 listener by meaning", .serialized)
struct ChatFamilyFactG2Tests {
    @Test("'У мене двоє дітей' told in Chat → 'Do you have kids?' / 'Hast du Kinder?' / 'Masz dzieci?' reach it; the brother's kids never do")
    func familyByMeaning() async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("family-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = InMemoryPersonalMemoryStore()
        let scorer = F3Model.scorer
        try await scorer.prepare()
        let index = EmbeddingVectorIndex(directory: dir)
        let builder = DefaultPersonalAIContextBuilder(store: store, semanticScorer: scorer, vectorIndex: index)
        let chat = PersonalAIService(store: store, contextBuilder: builder, modelProvider: HeuristicPersonalAIModelProvider())
        await chat.open()
        for s in ["У мене двоє дітей", "Мені 50 років", "Я живу в Києві", "Я юрист", "Моє хобі — плавання", "Я люблю каву без цукру", "У мого брата троє дітей"] {
            await chat.send(s)
        }
        await SemanticIndexMaintainer(store: store, index: index, scorer: scorer).run()
        let kids = try #require(await store.allMemories().first { $0.status == .active && $0.canonicalContent.hasPrefix("У мене двоє") })
        #expect(kids.category == .profile)
        for (q, lang) in [("Do you have kids?", "en-US"), ("Hast du Kinder?", "de-DE"), ("Masz dzieci?", "pl-PL")] {
            let model = FakePersonalAIModelProvider(reply: "NONE")
            _ = try await G2ListenerQuestionAnswerer(contextBuilder: builder, modelProvider: model)
                .answer(turn: ConversationTurn.liveConversationTurn(originalText: q, detectedLanguage: lang, ukrainianTranslation: "x"))
            let notes = await model.lastRequest?.personalContext.relevantMemories ?? []
            print("[FAMILY-G2] \(q) → \(notes.map(\.canonicalContent))")
            #expect(notes.contains { $0.id == kids.id }, "\(q)")
            #expect(!notes.contains { $0.canonicalContent.contains("брата") }, "\(q)")
        }
    }
}

