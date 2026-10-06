import Testing
import Foundation
@testable import EvenAI

@Suite("Personal AI: retrieval relevance")
struct MemoryRetrieverTests {

    private func mem(_ content: String, _ category: MemoryCategory, entities: [String] = [], importance: Double = 0.5, confirmed: Bool = false, updatedAt: Date = .now) -> MemoryRecord {
        MemoryRecord(
            category: category,
            canonicalContent: content,
            entities: entities,
            updatedAt: updatedAt,
            importance: importance,
            userConfirmed: confirmed
        )
    }

    // MARK: Scenario 11 — relevant project memory retrieved

    @Test("an EvenAI question retrieves the EvenAI project memory")
    func projectMemoryRetrieved() {
        let retriever = MemoryRetriever()
        let records = [
            mem("Building EvenAI, a personal AI assistant for Even G2 smart glasses.", .projects, entities: ["evenai", "g2"], importance: 0.8),
            mem("I visited my parents in Lviv last month.", .episodes),
            mem("I prefer espresso to filter coffee.", .preferences),
        ]
        let results = retriever.retrieve(
            RetrievalQuery(text: "I'm having problems with the EvenAI suggested replies", surface: .personalChat),
            from: records
        )
        #expect(results.first?.record.category == .projects)
        #expect(results.contains { $0.record.canonicalContent.contains("EvenAI") })
    }

    // MARK: Scenario 10 & 26 — irrelevant / unrelated memory excluded

    @Test("an unrelated travel memory is excluded from an EvenAI question")
    func irrelevantExcluded() {
        let retriever = MemoryRetriever()
        let records = [
            mem("Building EvenAI for Even G2 smart glasses.", .projects, entities: ["evenai", "g2"], importance: 0.8),
            mem("I'm spending this week in Berlin visiting friends.", .workingContext, importance: 0.9),
        ]
        let results = retriever.retrieve(
            RetrievalQuery(text: "Why are the EvenAI suggested replies failing on device?", surface: .personalChat),
            from: records
        )
        #expect(results.contains { $0.record.canonicalContent.contains("Berlin") } == false)
    }

    @Test("a second, unrelated project does not pollute the first project's retrieval")
    func unrelatedProjectExcluded() {
        let retriever = MemoryRetriever()
        let records = [
            mem("Project EvenAI: an assistant for Even G2 glasses.", .projects, entities: ["evenai", "g2"]),
            mem("Project Garden: rebuilding the back deck and planting beds this spring.", .projects, entities: ["garden", "deck"]),
        ]
        let results = retriever.retrieve(
            RetrievalQuery(text: "What did we decide about the EvenAI launch date?", surface: .personalChat, projectHints: ["evenai"]),
            from: records
        )
        #expect(results.contains { $0.record.canonicalContent.contains("EvenAI") })
        #expect(results.contains { $0.record.canonicalContent.contains("Garden") } == false)
    }

    // MARK: Scenario 12 — relevant person memory retrieved

    @Test("a question mentioning a person retrieves that person's memory")
    func personMemoryRetrieved() {
        let retriever = MemoryRetriever()
        let records = [
            mem("Andrii is my co-founder and handles the backend.", .people, entities: ["andrii"]),
            mem("Marta runs our design work.", .people, entities: ["marta"]),
        ]
        let results = retriever.retrieve(
            RetrievalQuery(text: "Can you draft a message to Andrii about the API change?", surface: .personalChat, personHints: ["andrii"]),
            from: records
        )
        #expect(results.first?.record.canonicalContent.contains("Andrii") == true)
        #expect(results.contains { $0.record.canonicalContent.contains("Marta") } == false)
    }

    // MARK: Scenario 13 — relevant historical conversation retrieved

    @Test("an archived conversation excerpt is retrieved when topically relevant")
    func historicalConversationRetrieved() {
        let retriever = MemoryRetriever()
        let records = [
            mem("Discussed the STT reconnect bug and the bounded-retry fix.", .conversationArchive, entities: ["stt", "reconnect"]),
            mem("Chatted about weekend plans.", .conversationArchive),
        ]
        let results = retriever.retrieve(
            RetrievalQuery(text: "The STT reconnect issue is back — any ideas?", surface: .personalChat),
            from: records
        )
        #expect(results.first?.record.canonicalContent.contains("reconnect") == true)
    }

    @Test("nothing is returned when nothing is topically connected")
    func nothingConnectedReturnsEmpty() {
        let retriever = MemoryRetriever()
        let records = [
            mem("I prefer tea.", .preferences, importance: 1.0, confirmed: true),
            mem("My birthday is in May.", .profile, importance: 1.0, confirmed: true),
        ]
        let results = retriever.retrieve(
            RetrievalQuery(text: "Explain how WebSockets handle backpressure.", surface: .personalChat),
            from: records
        )
        #expect(results.isEmpty)
    }

    // MARK: Slice 1 — the cross-lingual semantic blend (additive)

    @Test("passing `semantic: nil` is byte-identical to the no-argument call")
    func semanticNilIsIdentity() {
        let retriever = MemoryRetriever()
        let records = [
            mem("Building EvenAI for Even G2 smart glasses.", .projects, entities: ["evenai", "g2"], importance: 0.8),
            mem("I visited Lviv last month.", .episodes),
        ]
        let query = RetrievalQuery(text: "How's the EvenAI build going?", surface: .personalChat)
        let a = retriever.retrieve(query, from: records)
        let b = retriever.retrieve(query, from: records, semantic: nil)
        #expect(a.map(\.id) == b.map(\.id))
        #expect(a.map(\.score) == b.map(\.score))
    }

    @Test("a semantic vector match rescues a record with zero lexical overlap")
    func semanticRescuesZeroLexicalOverlap() {
        let retriever = MemoryRetriever()
        let record = mem("Prefers espresso without sugar.", .preferences)
        // No shared tokens → lexically dropped today.
        let query = RetrievalQuery(text: "Яку каву мені замовити?", surface: .personalChat)
        #expect(retriever.retrieve(query, from: [record]).isEmpty)

        // With near-parallel vectors the record is retrieved.
        let sem = MemoryRetriever.SemanticContext(
            queryVector: [1, 0, 0],
            recordVectors: [record.id: [0.98, 0.02, 0]]
        )
        let rescued = retriever.retrieve(query, from: [record], semantic: sem)
        #expect(rescued.contains { $0.record.id == record.id })
    }

    @Test("an orthogonal semantic vector adds nothing — still dropped")
    func orthogonalSemanticIsInert() {
        let retriever = MemoryRetriever()
        let record = mem("Prefers espresso without sugar.", .preferences)
        let query = RetrievalQuery(text: "Яку каву мені замовити?", surface: .personalChat)
        let sem = MemoryRetriever.SemanticContext(
            queryVector: [1, 0, 0],
            recordVectors: [record.id: [0, 1, 0]]
        )
        #expect(retriever.retrieve(query, from: [record], semantic: sem).isEmpty)
    }

    @Test("a near-exact lexical match still outranks a semantic-only match (weight < 1 keeps the ceiling)")
    func lexicalMatchOutranksSemanticOnly() {
        let retriever = MemoryRetriever()
        let queryText = "The suggested replies keep failing on device."
        let strong = mem(queryText, .knowledge)                       // lexically identical to the query
        let weak = mem("Prefers espresso without sugar.", .preferences) // unrelated, but given a perfect vector
        let query = RetrievalQuery(text: queryText, surface: .personalChat)
        let sem = MemoryRetriever.SemanticContext(
            queryVector: [1, 0],
            recordVectors: [weak.id: [1, 0]]
        )
        let results = retriever.retrieve(query, from: [strong, weak], semantic: sem)
        #expect(results.first?.record.id == strong.id)
    }

    // MARK: Physical regression — a weak, stale `connected` match must not
    // block the `.g2Replies` semantic-candidate fallback

    /// **Physical bug, proven on-device**: `candidateCount=11 selectedCount=0`
    /// for "What do you do in your free time?" despite a stored hobby fact.
    /// Root cause: the fallback's old trigger was `connected.isEmpty` —
    /// checked BEFORE `minScore` filtering. A real G2 session accumulates
    /// many turns; `recentContextConnection` (this file's own, unmodified,
    /// pre-existing admission signal) can weakly admit an old, low-value
    /// record into `connected` via nothing more than residual conversational
    /// continuity — enough to make `connected.isEmpty` false, but not enough
    /// to survive `minScore`, so the REAL output was empty and the fallback
    /// never got to run. This reproduces exactly that shape directly (an
    /// old, low-importance, `recentContext`-only-connected record) and
    /// proves the fallback now fires anyway, because the NEW trigger checks
    /// whether anything SURVIVED, not just whether anything connected.
    @Test("a weak, old, recent-context-only connection does not block the semantic fallback from finding a genuinely relevant hobby fact")
    func weakStaleConnectionDoesNotBlockSemanticFallback() {
        let retriever = MemoryRetriever()
        let longAgo = Calendar.current.date(byAdding: .day, value: -200, to: .now)!
        // Weakly connects ONLY via `recentContext` below (shares "meeting"),
        // old enough and low-importance enough that its own score cannot
        // clear `minScore` — simulating a stale, low-value record that
        // nonetheless clears the topical-connection GATE via residual
        // recent-conversation continuity, exactly like physical accumulated
        // G2 session history.
        let staleUnrelated = mem("We should schedule a follow-up meeting about the office move.", .episodes, importance: 0.1, updatedAt: longAgo)
        // Zero lexical/entity overlap with the query OR the recent context —
        // only reachable via the semantic-candidate fallback.
        let hobby = mem("Моє хобі — плавання.", .preferences, importance: 0.5, updatedAt: .now)

        let query = RetrievalQuery(
            text: "What do you do in your free time?",
            recentContext: ["Let's set up a meeting for next week."],
            surface: .g2Replies
        )
        let results = retriever.retrieve(query, from: [staleUnrelated, hobby])
        #expect(results.contains { $0.record.id == hobby.id }, "the semantic fallback did not fire — the physical bug is not fixed")
        #expect(!results.contains { $0.record.id == staleUnrelated.id }, "the stale, sub-minScore record leaked into the result")
    }

    // MARK: Physical regression — real STT transcripts carry no terminal
    // punctuation; the G2 candidate fallback must still fire

    /// **Physical bug, proven on-device (V2 acceptance run)**:
    /// `candidateCount=10 semanticScorer=none semanticAttempted=no
    /// selectedCount=0` for a genuinely listener-directed personal
    /// question, repeated across multiple turns, including "What do you do
    /// in your free time" and "Do you like swimming" — both physically
    /// heard with NO terminal punctuation at all (`finalTranscript=` never
    /// carries a "?"; STT does not produce one). Root cause:
    /// `PersonalQuestionShape.asksAboutTheListener` required
    /// `text.hasSuffix("?")` — a condition every unit test satisfied by
    /// hardcoding a literal `"?"` into its Swift string, and real physical
    /// input NEVER satisfies at all. This is the exact shape that
    /// previously made the production-composition test's claim ("a real
    /// scorer is used") pass while physical retrieval silently returned
    /// nothing: the test's `?`-terminated fixture text never exercised the
    /// one condition production input can't meet.
    ///
    /// This test reproduces the EXACT physical shape — no trailing
    /// punctuation, would have FAILED before the fix (the old `hasSuffix
    /// ("?")` guard made `asksAboutTheListener` return `false`, so the
    /// fallback branch was never reached, so `retrieve` fell through to
    /// `connectedResult`, which was empty here — zero lexical/entity
    /// overlap by construction).
    @Test("PHYSICAL: an unpunctuated WH-question about the listener (the exact shape real STT produces) still triggers the G2 candidate fallback")
    func unpunctuatedListenerQuestionTriggersFallback() {
        let retriever = MemoryRetriever()
        let hobby = mem("Моє хобі — плавання.", .preferences, importance: 0.5, updatedAt: .now)

        // No trailing "?" — matches physical `finalTranscript=` values
        // exactly (STT never appends one; `AIConversationEngine
        // .prepareAndDispatch` only trims whitespace, never adds
        // punctuation).
        let query = RetrievalQuery(text: "What do you do in your free time", surface: .g2Replies)
        let results = retriever.retrieve(query, from: [hobby])

        #expect(results.contains { $0.record.id == hobby.id },
                "unpunctuated WH-question about the listener did not trigger the fallback — the physical bug is not fixed")
    }

    /// **Documented, deliberate boundary — unchanged by the fix above.**
    /// "Do you like swimming" is a yes/no-shaped question, structurally
    /// identical to "Do you think it will rain later?" — the already-
    /// documented false positive `PersonalQuestionShape`'s own doc comment
    /// records as the reason this detector requires a WH-starter, not just
    /// "any second-person question". Widening to yes/no-starters would
    /// reopen that exact, already-rejected false positive (distinguishing
    /// "asks about a personal attribute" from "asks a yes/no opinion about
    /// something else" from starter grammar alone is impossible without a
    /// topic/keyword table). This stays correctly excluded — proven here so
    /// a future change can't silently re-widen it without this test
    /// failing first.
    @Test("PHYSICAL: an unpunctuated yes/no-shaped listener question ('Do you like swimming') is still correctly excluded — a deliberate, documented boundary, not an oversight")
    func unpunctuatedYesNoQuestionStillExcluded() {
        let retriever = MemoryRetriever()
        let hobby = mem("Моє хобі — плавання.", .preferences, importance: 0.5, updatedAt: .now)

        let query = RetrievalQuery(text: "Do you like swimming", surface: .g2Replies)
        let results = retriever.retrieve(query, from: [hobby])

        #expect(results.isEmpty, "a yes/no-shaped question unexpectedly triggered the fallback — this boundary was supposed to stay unchanged")
    }
}

// MARK: - G2 listener questions get the asked-about fact (top-3 starvation regression)

/// Audit finding (physical G2): the `.g2Replies` fallback filled its 3 slots
/// purely by score, so higher-importance `.profile` facts (name, city, job)
/// took every slot for every listener question — "What are your hobbies?"
/// never reached the stored hobby. Retriever-level coverage; end-to-end
/// coverage through the G2 reply decorator lands with the remote-pass
/// knowledge wiring that calls this retrieval.
@Suite("Personal AI: G2 listener-question retrieval prefers the asked-about topic")
struct G2ListenerTopicRetrieverTests {

    private let name = "Мене звати Олег."
    private let city = "Я живу в Києві."
    private let job = "Моя посада — інженер."
    private let hobby = "Моє хобі — плавання."
    private let coffee = "Моя улюблена кава — капучино."

    @Test("retriever: a same-language topic match is selected alone among several facts")
    func retrieverSelectsTheMatchingFact() {
        func record(_ content: String, _ category: MemoryCategory, importance: Double) -> MemoryRecord {
            MemoryRecord(category: category, scope: .global, canonicalContent: content, entities: [], confidence: 0.6, importance: importance, userConfirmed: false)
        }
        let coffee = "My favorite coffee is cappuccino."
        let records = [
            record(name, .profile, importance: 0.65),
            record(city, .profile, importance: 0.65),
            record(job, .profile, importance: 0.65),
            record(coffee, .preferences, importance: 0.5),
        ]
        let result = MemoryRetriever().retrieve(
            RetrievalQuery(text: "What's your favorite coffee?", surface: .g2Replies),
            from: records
        )
        #expect(result.map(\.record.canonicalContent) == [coffee])
    }

    @Test("listenerQuestionTopic names the words after the second-person possessive, nil when there are none")
    func listenerTopicExtraction() {
        #expect(PersonalQuestionShape.listenerQuestionTopic("What are your hobbies?") == ["hobbies"])
        #expect(PersonalQuestionShape.listenerQuestionTopic("What's your favorite coffee?") == ["favorite", "coffee"])
        #expect(PersonalQuestionShape.listenerQuestionTopic("Was ist dein Hobby?") == ["hobby"])
        #expect(PersonalQuestionShape.listenerQuestionTopic("What do you do?") == nil)
        #expect(PersonalQuestionShape.listenerQuestionTopic("What are you working on?") == nil)
    }

    @Test("G2: a listener question naming no matching topic keeps the broad .g2Replies fallback")
    func g2FallbackIsNotTopicFiltered() {
        let records = [
            MemoryRecord(category: .preferences, scope: .global, canonicalContent: hobby, entities: [], confidence: 0.6, importance: 0.5, userConfirmed: false),
            MemoryRecord(category: .preferences, scope: .global, canonicalContent: coffee, entities: [], confidence: 0.6, importance: 0.5, userConfirmed: false),
        ]
        let result = MemoryRetriever().retrieve(
            RetrievalQuery(text: "What do you do in your free time?", surface: .g2Replies),
            from: records
        )
        #expect(Set(result.map(\.record.canonicalContent)) == [hobby, coffee])
    }

    @Test("topic matching is script-level, not a topic list: хобі ↔ hobby/hobbies only")
    func topicMatchIsScriptLevel() {
        #expect(PersonalTopicMatch.factSubject(of: hobby, matches: ["hobby"]))
        #expect(PersonalTopicMatch.factSubject(of: hobby, matches: ["hobbies"]))
        #expect(PersonalTopicMatch.factSubject(of: "My hobby is swimming.", matches: ["hobby"]))
        #expect(PersonalTopicMatch.factSubject(of: "My favorite coffee is cappuccino.", matches: ["favorite", "coffee"]))
        #expect(!PersonalTopicMatch.factSubject(of: hobby, matches: ["job"]))
        #expect(!PersonalTopicMatch.factSubject(of: hobby, matches: ["name"]))
        #expect(!PersonalTopicMatch.factSubject(of: "My favorite coffee is cappuccino.", matches: ["favorite", "color"]))
        #expect(!PersonalTopicMatch.factSubject(of: "Я працюю над проєктом Aurora.", matches: ["project"]))
    }
}

// MARK: - AI Chat self-question retrieval is topic-matched (wrong-fact regression)

/// Audit finding: the `.personalChat` fallback admitted the top-3 records by
/// score (recency-dominated) for ANY "what … my …" question, and the
/// heuristic tier then stated the first extractable value — so "What is my
/// job?" / "What is my name?" were answered with the stored HOBBY
/// ("плавання"), and with two facts, with whichever was stored last. These
/// run the REAL `PersonalAIService` → `DefaultPersonalAIContextBuilder` →
/// `MemoryRetriever` → `HeuristicPersonalAIModelProvider` path, facts stored
/// through the real AI Chat send/extraction path, questions asked in a NEW
/// conversation.
@MainActor
@Suite("Personal AI: AI Chat self-question retrieval is topic-matched")
struct AIChatTopicMatchedRetrievalTests {

    private struct Answer {
        var admitted: [String]
        var reply: String
    }

    private func service(_ store: InMemoryPersonalMemoryStore, _ provider: any PersonalAIModelProviding) -> PersonalAIService {
        PersonalAIService(
            store: store,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            modelProvider: provider,
            conversationStore: InMemoryPersonalAIConversationStore()
        )
    }

    /// What retrieval admits for `question` (captured request) and what the
    /// real heuristic tier finally answers, after `facts` were stated.
    private func ask(_ question: String, after facts: [String]) async throws -> Answer {
        let recorder = FakePersonalAIModelProvider(reply: "ok")
        let capture = service(InMemoryPersonalMemoryStore(), recorder)
        for fact in facts { await capture.send(fact) }
        await capture.startNewConversation()
        await capture.send(question)
        let admitted = try #require(await recorder.lastRequest).personalContext.relevantMemories.map(\.canonicalContent)

        let heuristic = service(InMemoryPersonalMemoryStore(), HeuristicPersonalAIModelProvider())
        for fact in facts { await heuristic.send(fact) }
        await heuristic.startNewConversation()
        await heuristic.send(question)
        let reply = heuristic.messages.last { $0.role == .assistant }?.text ?? ""
        return Answer(admitted: admitted, reply: reply)
    }

    private let hobby = "Моє хобі — плавання."
    private let coffee = "Моя улюблена кава — капучино."
    private let job = "Моя посада — інженер."
    private let name = "Мене звати Олег."

    // A — the plural form of the topic still reaches the right fact
    // (singular "What is my hobby?" is covered by the persistence suite).
    @Test("A: 'What are my hobbies?' still finds the Ukrainian hobby fact")
    func pluralTopicStillMatches() async throws {
        let answer = try await ask("What are my hobbies?", after: [hobby])
        #expect(answer.admitted == [hobby])
        #expect(answer.reply.contains("плавання"))
    }

    @Test("B: hobby stored → 'What is my job?' never gets the hobby")
    func jobQuestionDoesNotGetHobby() async throws {
        let answer = try await ask("What is my job?", after: [hobby])
        #expect(!answer.admitted.contains(hobby))
        #expect(!answer.reply.contains("плавання"), "reply was: \(answer.reply)")
    }

    @Test("C: hobby stored → 'What is my name?' never gets the hobby")
    func nameQuestionDoesNotGetHobby() async throws {
        let answer = try await ask("What is my name?", after: [hobby])
        #expect(!answer.admitted.contains(hobby))
        #expect(!answer.reply.contains("плавання"), "reply was: \(answer.reply)")
    }

    @Test("D: hobby + job + name stored → each question gets its own fact")
    func eachQuestionGetsItsOwnFact() async throws {
        let facts = [hobby, job, name]

        let hobbyAnswer = try await ask("What is my hobby?", after: facts)
        #expect(hobbyAnswer.reply.contains("плавання"), "reply was: \(hobbyAnswer.reply)")
        #expect(!hobbyAnswer.reply.contains("інженер") && !hobbyAnswer.reply.contains("Олег"))

        let jobAnswer = try await ask("What is my job?", after: facts)
        #expect(jobAnswer.reply.contains("інженер"), "reply was: \(jobAnswer.reply)")
        #expect(!jobAnswer.reply.contains("плавання"))

        let nameAnswer = try await ask("What is my name?", after: facts)
        #expect(nameAnswer.reply.contains("Олег"), "reply was: \(nameAnswer.reply)")
        #expect(!nameAnswer.reply.contains("плавання"))
    }

    @Test("D: with two 'my X — Y' facts, the hobby question admits only the hobby — not whichever was stored last")
    func twoCopulaFactsSelectByTopicNotRecency() async throws {
        let answer = try await ask("What is my hobby?", after: [hobby, coffee])   // coffee is newer
        #expect(answer.admitted == [hobby])
        #expect(answer.reply.contains("плавання"))
        #expect(!answer.reply.contains("капучино"))
    }

    @Test("E: no fact about the asked topic → no unrelated fact is admitted or stated")
    func missingFactYieldsNothingUnrelated() async throws {
        let jobAnswer = try await ask("What is my job?", after: [hobby, coffee])
        #expect(jobAnswer.admitted.isEmpty)
        #expect(!jobAnswer.reply.contains("плавання") && !jobAnswer.reply.contains("капучино"), "reply was: \(jobAnswer.reply)")

        // A question that names no specific topic cannot be matched to one fact.
        let vague = try await ask("What did I tell you about myself?", after: [hobby, coffee])
        #expect(vague.admitted.isEmpty)
        #expect(!vague.reply.contains("плавання") && !vague.reply.contains("капучино"))
    }

    @Test("F: WH-starters match whole first words only — no prefix false positives")
    func whStarterIsAWholeWord() {
        for text in ["Could my flight be delayed?", "Would my plan work?", "However my day went fine",
                     "Wasn't my order shipped?", "Wow my hobby is great", "Cool my hobby"] {
            #expect(!PersonalQuestionShape.asksAboutOneself(text), "\(text)")
            #expect(PersonalQuestionShape.selfQuestionTopic(text) == nil, "\(text)")
        }
        #expect(PersonalQuestionShape.asksAboutOneself("What is my hobby?"))
        #expect(PersonalQuestionShape.asksAboutOneself("Was ist mein Hobby?"))
        #expect(PersonalQuestionShape.selfQuestionTopic("What is my hobby?") == ["hobby"])
        #expect(PersonalQuestionShape.selfQuestionTopic("Was ist mein Hobby?") == ["hobby"])
        #expect(PersonalQuestionShape.selfQuestionTopic("What did I tell you about myself?") == nil)
    }
}

// MARK: - G2 listener questions get the asked-about fact, end to end through the reply decorator

/// Audit finding (physical G2): the `.g2Replies` fallback filled its 3 slots
/// purely by score, so the three higher-importance `.profile` facts (name,
/// city, job) were injected into the remote reply generation for EVERY
/// listener question — "What are your hobbies?" never reached the stored
/// hobby. These drive the REAL G2 decorator with the REAL
/// `PersonalAIKnowledgeAdapter` (the device's remote-pass shape), facts
/// stored through the real AI Chat send/extraction path, and read what the
/// remote generator actually receives.
@MainActor
@Suite("Personal AI: G2 listener questions get the asked-about fact")
struct G2ListenerTopicRetrievalTests {

    private let name = "Мене звати Олег."
    private let city = "Я живу в Києві."
    private let job = "Моя посада — інженер."
    private let hobby = "Моє хобі — плавання."

    private func storedFacts(_ facts: [String]) async -> InMemoryPersonalMemoryStore {
        let store = InMemoryPersonalMemoryStore()
        let chat = PersonalAIService(
            store: store,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            modelProvider: FakePersonalAIModelProvider(reply: "ok"),
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        for fact in facts { await chat.send(fact) }
        return store
    }

    /// The facts the remote G2 generator receives for one listener turn.
    private func injectedFacts(for question: String, store: InMemoryPersonalMemoryStore, among facts: [String]) async throws -> Set<String> {
        let builder = DefaultPersonalAIContextBuilder(store: store)
        let base = FakeSuggestedReplyGenerator(defaultReplies: [SuggestedReply(originalLanguageText: "ok", ukrainianText: "ok", ordering: 0)])
        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: base,
            contextBuilder: builder,
            ownerID: { "owner" },
            conversationProfile: { .conversation },
            knowledgeAdapter: PersonalAIKnowledgeAdapter(contextBuilder: builder)
        )
        let turn = ConversationTurn.liveConversationTurn(originalText: question, detectedLanguage: "en-US", ukrainianTranslation: nil)
        _ = try await sut.generateReplies(for: turn, context: SuggestedReplyContext())
        let block = try #require(await base.calls.last).context.personalAIContext ?? ""
        return Set(facts.filter { block.contains($0.replacingOccurrences(of: ".", with: "")) })
    }

    @Test("'What are your hobbies?' with name, city and job also stored → the hobby reaches generation, the profile facts don't crowd it out")
    func hobbyQuestionGetsHobbyDespiteProfileFacts() async throws {
        let facts = [name, city, job, hobby]
        let store = await storedFacts(facts)
        let injected = try await injectedFacts(for: "What are your hobbies?", store: store, among: facts)
        #expect(injected == [hobby], "injected: \(injected)")
    }

    @Test("the same store, asked the hobby question twice — the hobby still wins (no recency lock-in by previously used facts)")
    func hobbyStillWinsAfterOtherFactsWereUsed() async throws {
        let facts = [name, city, job, hobby]
        let store = await storedFacts(facts)
        _ = try await injectedFacts(for: "What's your name?", store: store, among: facts)    // marks profile facts as used
        let injected = try await injectedFacts(for: "What are your hobbies?", store: store, among: facts)
        #expect(injected == [hobby], "injected: \(injected)")
    }

    @Test("unchanged: a listener question naming NO topic keeps the broad selection (documented limitation — profile facts fill the bound)")
    func noTopicQuestionKeepsBroadSelection() async throws {
        let facts = [name, city, job, hobby]
        let store = await storedFacts(facts)
        let injected = try await injectedFacts(for: "What do you do in your free time?", store: store, among: facts)
        #expect(injected == [name, city, job], "injected: \(injected)")
    }

    @Test("unchanged: a named topic with no matching record keeps the broad selection ('job' ≠ 'посада' across languages)")
    func unmatchedTopicKeepsBroadSelection() async throws {
        let facts = [name, city, job, hobby]
        let store = await storedFacts(facts)
        let injected = try await injectedFacts(for: "What is your job?", store: store, among: facts)
        #expect(injected == [name, city, job], "injected: \(injected)")
    }

    @Test("unchanged: a yes/no listener question still injects nothing")
    func yesNoQuestionStillInjectsNothing() async throws {
        let facts = [name, city, job, hobby]
        let store = await storedFacts(facts)
        let injected = try await injectedFacts(for: "Do you like swimming?", store: store, among: facts)
        #expect(injected.isEmpty, "injected: \(injected)")
    }
}
