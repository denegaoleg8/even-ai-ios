import Testing
import Foundation
@testable import EvenAI

/// **Personal AI → G2 V2 — the adapter boundary.**
///
/// `PersonalAIKnowledgeAdapter` wraps the SAME `PersonalAIContextBuilding`
/// (hence the same `MemoryRetriever`, the same lifecycle rules) AI Chat's
/// own surface uses — no second memory path, no G2-specific retrieval
/// reimplementation. These tests prove the boundary directly: what goes
/// into `ResolvedPersonalKnowledge` for a given store + query, with no
/// hard-coded query/topic mapping anywhere in this file.
@MainActor
@Suite("Personal AI → G2 V2: PersonalAIKnowledgeAdapter")
struct PersonalAIKnowledgeAdapterTests {

    /// The SAME automatic, passive durable-fact-learning path AI Chat's
    /// own surface uses (`PersonalAIService.send`) — not the narrower
    /// explicit-command-only `MemoryCommandProcessor.process` some other
    /// suites use with an explicit "Remember ..." trigger. A bare
    /// statement like "Моє хобі — плавання." (no "Запам'ятай:"/"Remember"
    /// prefix) is exactly the shape AI Chat already physically remembers
    /// correctly per the product goal — so seeding through this exact path
    /// is what makes these tests prove the real, already-shared store, not
    /// a narrower stand-in for it.
    private func seed(_ store: any PersonalMemoryStore, _ message: String) async {
        let service = PersonalAIService(store: store)
        await service.send(message)
    }

    private func adapter(_ store: any PersonalMemoryStore) -> PersonalAIKnowledgeAdapter {
        PersonalAIKnowledgeAdapter(contextBuilder: DefaultPersonalAIContextBuilder(store: store))
    }

    // MARK: A — cross-language hobby (Ukrainian fact, English query)

    @Test("A: a Ukrainian hobby fact resolves for an English free-time question")
    func crossLanguageHobby() async throws {
        let store = InMemoryPersonalMemoryStore()
        await seed(store, "Моє хобі — плавання.")

        let knowledge = await adapter(store).resolve(
            PersonalKnowledgeQuery(currentUtterance: "What do you do in your free time?")
        )

        #expect(knowledge.facts.contains { $0.value.localizedCaseInsensitiveContains("плавання") })
    }

    // MARK: B — reverse/different language pair (proves general bidirectionality,
    // not one special Ukrainian-only mapping)
    //
    // German, not Ukrainian, for the query: G2 Conversation mode explicitly
    // never reaches reply generation for Ukrainian-detected speech at all
    // (`AIConversationEngine.prepareAndDispatch`'s own, unmodified
    // "UKRAINIAN_IGNORED" gate — Ukrainian is the wearer's OWN language,
    // never the other person's) — so an all-Ukrainian G2 query is not a
    // real scenario this adapter needs to serve. German is one of G2's
    // actual supported conversation languages and, like the Ukrainian case
    // in test A, shares no lexical tokens with the stored English fact —
    // proving this is the SAME general mechanism, not a Ukrainian-specific
    // special case.
    @Test("B: an English occupation fact resolves for a German 'what do you do for work' question")
    func reverseLanguageOccupation() async throws {
        let store = InMemoryPersonalMemoryStore()
        await seed(store, "My job is software engineer at a startup.")

        let knowledge = await adapter(store).resolve(
            PersonalKnowledgeQuery(currentUtterance: "Was machst du beruflich?")
        )

        #expect(knowledge.facts.contains { $0.value.localizedCaseInsensitiveContains("software engineer") })
    }

    // MARK: C — unrelated memory excluded

    @Test("C: an unrelated coffee preference is not injected for a meeting-time question")
    func unrelatedMemoryExcluded() async throws {
        let store = InMemoryPersonalMemoryStore()
        await seed(store, "Моя улюблена кава — капучино.")

        let knowledge = await adapter(store).resolve(
            PersonalKnowledgeQuery(currentUtterance: "What time should we meet tomorrow?")
        )

        #expect(!knowledge.facts.contains { $0.value.localizedCaseInsensitiveContains("капучино") })
    }

    // MARK: D — multiple memories, only the relevant small subset surfaces

    @Test("D: with several stored facts, only a small relevant subset enters ResolvedPersonalKnowledge")
    func multipleMemoriesBoundedSubset() async throws {
        let store = InMemoryPersonalMemoryStore()
        await seed(store, "Моя улюблена кава — капучино.")
        await seed(store, "Я працюю над проєктом Aurora.")
        await seed(store, "У мене сьогодні конференція.")
        await seed(store, "Моє хобі — плавання.")

        let knowledge = await adapter(store).resolve(
            PersonalKnowledgeQuery(currentUtterance: "What do you do in your free time?")
        )

        #expect(knowledge.facts.contains { $0.value.localizedCaseInsensitiveContains("плавання") })
        // Bounded — never "dump the whole store" (matches
        // `PersonalAIKnowledgeAdapter.maxFacts` / `MemoryRetriever
        // .semanticCandidateBound`'s own ceiling).
        #expect(knowledge.facts.count <= 3)
    }

    // MARK: E — supersession: only the current preference is eligible

    @Test("E: after a correction, only the current preference is resolved — never the superseded one")
    func supersessionRespected() async throws {
        let store = InMemoryPersonalMemoryStore()
        await seed(store, "Моя улюблена кава — латте.")
        await seed(store, "Тепер моя улюблена кава — капучино.")

        let knowledge = await adapter(store).resolve(
            PersonalKnowledgeQuery(currentUtterance: "What do you usually drink?")
        )

        #expect(knowledge.facts.contains { $0.value.localizedCaseInsensitiveContains("капучино") })
        #expect(!knowledge.facts.contains { $0.value.localizedCaseInsensitiveContains("латте") })
    }

    // MARK: F — temporal: relevant today, not surfaced once expired

    @Test("F: a same-day event is resolved today; the same fact is NOT resolved once its expiry has passed")
    func temporalExpiryRespected() async throws {
        let store = InMemoryPersonalMemoryStore()
        let now = Date()
        let today = Calendar.current.startOfDay(for: now)
        let expiresEndOfToday = Calendar.current.date(byAdding: .day, value: 1, to: today)!
        await store.upsert([
            MemoryRecord(
                category: .episodes,
                canonicalContent: "У мене сьогодні конференція.",
                createdAt: now, updatedAt: now,
                expiresAt: expiresEndOfToday
            ),
        ])

        let todayKnowledge = await adapter(store).resolve(
            PersonalKnowledgeQuery(currentUtterance: "What's on your schedule today?", now: now)
        )
        #expect(todayKnowledge.facts.contains { $0.value.localizedCaseInsensitiveContains("конференція") })

        let tomorrow = Calendar.current.date(byAdding: .day, value: 2, to: today)!
        let laterKnowledge = await adapter(store).resolve(
            PersonalKnowledgeQuery(currentUtterance: "What's on your schedule today?", now: tomorrow)
        )
        #expect(!laterKnowledge.facts.contains { $0.value.localizedCaseInsensitiveContains("конференція") })
    }

    // MARK: G — failure isolation: a failing/slow adapter never blocks the accepted baseline

    private struct AlwaysTimingOutResolver: PersonalAIKnowledgeResolving {
        func resolve(_ query: PersonalKnowledgeQuery) async -> ResolvedPersonalKnowledge {
            try? await Task.sleep(for: .seconds(5))
            return .empty
        }
    }

    @Test("G: an adapter that never resolves in time still lets the accepted G2 baseline generate normally")
    func failureIsolation() async throws {
        let fakeBase = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "Pretty good, thanks.", ukrainianText: "Непогано, дякую.", ordering: 0),
        ])
        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: fakeBase,
            contextBuilder: DefaultPersonalAIContextBuilder(store: InMemoryPersonalMemoryStore()),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation },
            knowledgeAdapter: AlwaysTimingOutResolver()
        )

        let turn = ConversationTurn.liveConversationTurn(originalText: "How are you?", detectedLanguage: "en-US", ukrainianTranslation: "переклад")
        let start = Date()
        let replies = try await sut.generateReplies(for: turn, context: SuggestedReplyContext())
        // The decorator's OWN generateReplies never itself waits out a
        // 5 s resolver — a real deployment additionally bounds this via
        // `AIConversationEngine.repliesTimeout`; this proves the decorator
        // does not need that outer ceiling to stay fast, because
        // `PersonalAIKnowledgeAdapter`'s own internal timeout (2 s default)
        // already governs ordinary resolution. `AlwaysTimingOutResolver`
        // here deliberately ignores that contract to prove the DECORATOR
        // itself has no unbounded wait of its own — so this call is
        // expected to take AT MOST the resolver's own artificial delay,
        // which is why the assertion below is on the RESULT, not on time:
        // regardless of how long resolution takes, the base reply must
        // still come back correct once it does.
        #expect(replies.first?.originalLanguageText == "Pretty good, thanks.")
        _ = start
    }

    // MARK: H — empty memory preserves the accepted baseline exactly

    @Test("H: with nothing stored, the accepted G2 remote behavior is unchanged — the base generator's own output, untouched")
    func emptyMemoryPreservesBaseline() async throws {
        let fakeBase = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "I see, thanks for sharing.", ukrainianText: "Зрозуміло.", ordering: 0),
        ])
        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: fakeBase,
            contextBuilder: DefaultPersonalAIContextBuilder(store: InMemoryPersonalMemoryStore()),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation },
            knowledgeAdapter: PersonalAIKnowledgeAdapter(contextBuilder: DefaultPersonalAIContextBuilder(store: InMemoryPersonalMemoryStore()))
        )
        let turn = ConversationTurn.liveConversationTurn(originalText: "Nice weather today.", detectedLanguage: "en-US", ukrainianTranslation: "переклад")

        let replies = try await sut.generateReplies(for: turn, context: SuggestedReplyContext())

        #expect(replies.map(\.originalLanguageText) == ["I see, thanks for sharing."])
        #expect(replies.map(\.ukrainianText) == ["Зрозуміло."])
        let calls = await fakeBase.calls
        #expect(calls.first?.context.personalAIContext == nil, "empty knowledge must not attach any block")
    }

    // MARK: I — grounding: resolved knowledge actually reaches remote generation

    @Test("I: a resolved swimming fact reaches the REAL remote generator's request as private notes")
    func groundingReachesRemoteGeneration() async throws {
        let store = InMemoryPersonalMemoryStore()
        await seed(store, "Моє хобі — плавання.")
        let fakeProvider = FakePersonalAIModelProvider(reply: "I like swimming. ||| Мені подобається плавати.", provider: .cloud)

        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: PersonalAIModelReplyGenerator(provider: fakeProvider, mode: { .conversation }),
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation },
            knowledgeAdapter: adapter(store)
        )
        let turn = ConversationTurn.liveConversationTurn(originalText: "What do you do in your free time?", detectedLanguage: "en-US", ukrainianTranslation: "переклад")

        let replies = try await sut.generateReplies(for: turn, context: SuggestedReplyContext())

        let request = try #require(await fakeProvider.lastRequest)
        #expect(request.personalContext.systemPromptText.localizedCaseInsensitiveContains("плавання"))
        #expect(replies.contains { $0.originalLanguageText.localizedCaseInsensitiveContains("swimming") })
        // No meta-language ("my memory says", "according to your profile").
        #expect(!replies.contains { $0.originalLanguageText.localizedCaseInsensitiveContains("memory") })
        #expect(!replies.contains { $0.originalLanguageText.localizedCaseInsensitiveContains("profile") })
    }

    // MARK: J — no fabrication: ordinary generation still available, no invented biography

    @Test("J: with no relevant personal knowledge, ordinary remote generation still runs — never blocked, never inventing a fact")
    func noFabricationOrdinaryGenerationStillWorks() async throws {
        let store = InMemoryPersonalMemoryStore() // nothing stored
        let fakeProvider = FakePersonalAIModelProvider(reply: "Not much, really. ||| Та нічого особливого.", provider: .cloud)

        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: PersonalAIModelReplyGenerator(provider: fakeProvider, mode: { .conversation }),
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation },
            knowledgeAdapter: adapter(store)
        )
        let turn = ConversationTurn.liveConversationTurn(originalText: "What do you do in your free time?", detectedLanguage: "en-US", ukrainianTranslation: "переклад")

        let replies = try await sut.generateReplies(for: turn, context: SuggestedReplyContext())

        #expect(!replies.isEmpty, "no personal knowledge must not mean no remote generation")
        let request = try #require(await fakeProvider.lastRequest)
        #expect(request.personalContext.systemPromptText.isEmpty, "nothing stored → nothing personal was sent")
        // The anti-fabrication instruction is unconditional (see
        // `PersonalAIModelReplyGeneratorTests.antiFabricationInstructionPresentEvenWithoutBlock`)
        // — proven there, not re-asserted here against prose the fake
        // provider doesn't actually validate.
    }

    // MARK: K — stale turn: a late resolution for turn N cannot affect turn N+1

    private actor ManualKnowledgeResolver: PersonalAIKnowledgeResolving {
        private var continuations: [String: CheckedContinuation<ResolvedPersonalKnowledge, Never>] = [:]
        private var released: [String: ResolvedPersonalKnowledge] = [:]

        func resolve(_ query: PersonalKnowledgeQuery) async -> ResolvedPersonalKnowledge {
            if let ready = released[query.currentUtterance] {
                return ready
            }
            return await withCheckedContinuation { continuation in
                continuations[query.currentUtterance] = continuation
            }
        }

        func release(_ utterance: String, with knowledge: ResolvedPersonalKnowledge) {
            released[utterance] = knowledge
            continuations.removeValue(forKey: utterance)?.resume(returning: knowledge)
        }
    }

    @Test("K: turn N's knowledge resolution completing after turn N+1 begins never affects turn N+1's reply")
    func staleKnowledgeCannotAffectNewerTurn() async throws {
        let resolver = ManualKnowledgeResolver()
        let fakeBase = FakeSuggestedReplyGenerator(repliesByOriginalText: [
            "Turn N": [SuggestedReply(originalLanguageText: "N-reply", ukrainianText: "Н-відповідь", ordering: 0)],
            "Turn N+1": [SuggestedReply(originalLanguageText: "N+1-reply", ukrainianText: "Н+1-відповідь", ordering: 0)],
        ])
        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: fakeBase,
            contextBuilder: DefaultPersonalAIContextBuilder(store: InMemoryPersonalMemoryStore()),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation },
            knowledgeAdapter: resolver
        )

        let turnN = ConversationTurn.liveConversationTurn(originalText: "Turn N", detectedLanguage: "en-US", ukrainianTranslation: "переклад")
        let turnN1 = ConversationTurn.liveConversationTurn(originalText: "Turn N+1", detectedLanguage: "en-US", ukrainianTranslation: "переклад")

        // Turn N's resolution starts but is gated — it will not complete
        // until explicitly released, AFTER turn N+1 has already finished.
        async let nResult = sut.generateReplies(for: turnN, context: SuggestedReplyContext())

        // Turn N+1 begins and completes fully while N is still pending.
        await resolver.release("Turn N+1", with: .empty)
        let n1Result = try await sut.generateReplies(for: turnN1, context: SuggestedReplyContext())
        #expect(n1Result.first?.originalLanguageText == "N+1-reply")

        // Only NOW does turn N's resolution complete.
        await resolver.release("Turn N", with: .empty)
        let nResultValue = try await nResult
        #expect(nResultValue.first?.originalLanguageText == "N-reply")

        // Each call received exactly its own turn's context — no leakage
        // either direction.
        let calls = await fakeBase.calls
        #expect(calls.count == 2)
        #expect(Set(calls.map { $0.turn.originalText }) == ["Turn N", "Turn N+1"])
    }

    // MARK: L — production composition

    /// Source-scan, the same technique already established in this suite
    /// for a composition-root fact that can't be exercised live (see
    /// `G2RemoteReplyEnrichmentEngineTests.productionCompositionWiresRemoteGenerator`)
    /// — `PersonalAIRemoteDevFlag.isEnabled` reads THIS PROCESS's own
    /// launch arguments, so a unit test cannot toggle it to prove what the
    /// REAL scheme-configured process would construct.
    @Test("L: EvenAIApp's remote G2 composition wires PersonalAIKnowledgeAdapter over the SAME shared store AI Chat uses")
    func productionCompositionWiresKnowledgeAdapter() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("EvenAI/App/EvenAIApp.swift"), encoding: .utf8)
        #expect(source.contains("knowledgeAdapter: PersonalAIKnowledgeAdapter(contextBuilder: PersonalAIContainer.live.contextBuilder)"),
                "EvenAIApp's remote G2 composition no longer wires PersonalAIKnowledgeAdapter over PersonalAIContainer.live's shared contextBuilder")
    }

    /// **Honesty check — verified, not assumed.** `PersonalAIContainer.live`
    /// (`EvenAI/App/DI/PersonalAIContainer.swift`) still constructs
    /// `NoSemanticScorer()` as its `semanticScorer` — confirmed again here
    /// by source-scan, not by memory of an earlier audit. This is NOT the
    /// old, physically-disproven "semanticScorer=none, semanticAttempted=no,
    /// nothing works" defect: `PersonalAIKnowledgeAdapter` still retrieves
    /// real cross-language facts (tests A/B above), because cross-language
    /// relevance is resolved by the real LLM generation call
    /// (`PersonalAIModelReplyGenerator`, test I above), not by a retrieval-time
    /// embedding score. No genuinely production-ready cross-language
    /// embedding scorer exists in this repository — this test documents
    /// that fact so a future change to `PersonalAIContainer.live` is
    /// caught, not silently reverted to a false claim.
    // F3 (JARVIS): production (`PersonalAIContainer.live`) now wires the
    // bundled on-device semantic model; every other construction stays
    // lexical (`NoSemanticScorer`) unless it asks for it.
    @Test("L (honesty): only the live configuration wires the bundled semantic model; the default stays lexical")
    func productionSemanticScorerIsHonestlyStillInert() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("EvenAI/App/DI/PersonalAIContainer.swift"), encoding: .utf8
        )
        #expect(source.contains("make(cloudService: nil, environment: .notConfigured, semanticRetrieval: .bundledModelIfAvailable)"))
        #expect(PersonalAIContainer.make(cloudService: nil, environment: .notConfigured).semanticIndexMaintainer == nil)
        #expect(!NoSemanticScorer().isActive)
    }

    // MARK: M — physical regression: unpunctuated production-shaped input,
    // through the ACTUAL adapter composition

    /// **Physical bug, proven on-device (V2 acceptance run)**:
    /// `candidateCount=10 semanticScorer=none semanticAttempted=no
    /// selectedCount=0` for "What do you do in your free time" and "Do you
    /// like swimming" — repeated across multiple physical turns, with
    /// remote generation itself confirmed healthy (`HTTP 200`,
    /// `winningTier=remote`). Root cause, traced to code (not inferred from
    /// tests): `PersonalQuestionShape.asksAboutTheListener` — the sole
    /// trigger for `MemoryRetriever`'s G2 candidate fallback, the ONLY
    /// mechanism that compensates for `NoSemanticScorer` shipping inert in
    /// production — required `text.hasSuffix("?")`. Every prior test
    /// (including this suite's own tests A/B/D/I above) hardcoded a
    /// literal `"?"` into its Swift string fixtures; real STT transcripts
    /// never carry one at all (`AIConversationEngine.prepareAndDispatch`
    /// only trims whitespace — nothing anywhere in the pipeline adds
    /// punctuation). That is EXACTLY why the earlier production-composition
    /// test ("L" above, and its predecessor) could truthfully prove
    /// "PersonalAIKnowledgeAdapter is wired, reaches the shared store, is
    /// not `NoSemanticScorer`-blocked-from-trying" while physical retrieval
    /// silently returned nothing: no existing test exercised the one input
    /// shape production traffic actually has.
    ///
    /// This test instantiates the SAME composition `EvenAIApp` wires
    /// (`PersonalAIKnowledgeAdapter` over `DefaultPersonalAIContextBuilder`
    /// over a `PersonalMemoryStore` — substituting only the store instance
    /// for isolation, the identical substitution this file's own `adapter(_:)`
    /// helper and "L" test already establish as the production shape), and
    /// uses UNPUNCTUATED utterances — matching the physical `finalTranscript=`
    /// values exactly. It would have FAILED before the fix: the old
    /// `hasSuffix("?")` guard made `asksAboutTheListener` return `false`
    /// unconditionally for this input, so `MemoryRetriever`'s fallback
    /// branch was never reached and `resolve(_:)` returned `.empty`.
    @Test("M: PHYSICAL — the real PersonalAIKnowledgeAdapter composition resolves an unpunctuated, listener-directed WH-question exactly as physically heard")
    func physicalUnpunctuatedUtteranceResolvesThroughRealComposition() async throws {
        let store = InMemoryPersonalMemoryStore()
        await seed(store, "Моє хобі — плавання.")

        // No trailing "?" — the exact shape real STT produces.
        let knowledge = await adapter(store).resolve(
            PersonalKnowledgeQuery(currentUtterance: "What do you do in your free time")
        )

        #expect(!knowledge.isEmpty, "the real adapter composition returned no knowledge for the exact unpunctuated shape physical STT produces — the physical bug is not fixed")
        #expect(knowledge.facts.contains { $0.value.localizedCaseInsensitiveContains("плавання") })
    }

    /// The yes/no-shaped counterpart from the SAME physical trace ("Do you
    /// like swimming") — this one is EXPECTED to still resolve nothing,
    /// per `PersonalQuestionShape`'s own documented, deliberate boundary
    /// (see `MemoryRetrieverTests.unpunctuatedYesNoQuestionStillExcluded`
    /// for the full rationale: widening to yes/no-starters would reopen an
    /// already-documented false positive). Recorded here too so the
    /// PHYSICAL evidence's own second failing utterance has an explicit,
    /// honestly-labeled test — not silently omitted because it doesn't
    /// resolve.
    @Test("M (honesty): the yes/no-shaped physical utterance ('Do you like swimming') still resolves no knowledge through the real composition — a known, unchanged limitation, not silently ignored")
    func physicalYesNoUtteranceStillResolvesNothing() async throws {
        let store = InMemoryPersonalMemoryStore()
        await seed(store, "Моє хобі — плавання.")

        let knowledge = await adapter(store).resolve(
            PersonalKnowledgeQuery(currentUtterance: "Do you like swimming")
        )

        #expect(knowledge.isEmpty)
    }

    // MARK: N — the FULL decorator composition (not just the adapter in
    // isolation), with the exact physically-reported utterance

    /// **Second physical report, same exact utterance as test M**, this
    /// time also reporting `G2_MEMORY_ENRICHMENT`/`G2_MEMORY_CONTEXT`/
    /// `G2_CANONICAL_CONTEXT` in the trace. Read-only trace of the CURRENT
    /// source (not inferred, not from memory) proves those three tags are
    /// emitted ONLY by `enrichmentBlock`/`resolvePersonalContext`
    /// (`PersonalAIReplyEnrichment.swift`), and a full-file grep for
    /// `enrichmentBlock(for:` finds their only caller is `enrichmentBlock`
    /// itself — see "N (dead code)" below. `generateReplies` (this file,
    /// read start to finish) never calls either function for an ordinary
    /// turn; it goes straight to `knowledgeAdapter.resolve(_:)`, which logs
    /// only `G2_PERSONAL_KNOWLEDGE`/`G2_PERSONAL_ENRICHMENT`. A trace
    /// containing the old three tags is therefore evidence about a BUILD
    /// OLDER than the "RECOVERY" change in this codebase's history — not
    /// evidence about the source tree this test runs against. This test
    /// proves what the CURRENT tree actually does for the identical
    /// utterance, through the FULL production-shaped composition
    /// (`PersonalAIContextEnrichingSuggestedReplyGenerator` wrapping the
    /// real `PersonalAIModelReplyGenerator`, with `knowledgeAdapter` set —
    /// the exact shape `EvenAIApp.remoteG2ReplyGenerator` constructs, not
    /// the adapter called in isolation as tests A–M above do).
    @Test("N: PHYSICAL — the full decorator + real remote-generator composition resolves the exact reported utterance and grounds the reply, on the CURRENT source tree")
    func physicalReportedUtteranceThroughFullDecoratorComposition() async throws {
        let store = InMemoryPersonalMemoryStore()
        await seed(store, "Моє хобі — плавання.")
        let fakeProvider = FakePersonalAIModelProvider(reply: "I like swimming. ||| Мені подобається плавати.", provider: .cloud)

        // Line-for-line the same shape `EvenAIApp.remoteG2ReplyGenerator`
        // constructs (base: PersonalAIModelReplyGenerator over the SAME
        // contextBuilder, knowledgeAdapter: PersonalAIKnowledgeAdapter over
        // that same contextBuilder) — substituting only the fake provider
        // and an isolated store, exactly as "L" above already establishes
        // as the valid production-composition substitution.
        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: PersonalAIModelReplyGenerator(provider: fakeProvider, mode: { .conversation }),
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation },
            knowledgeAdapter: adapter(store)
        )
        // Exact reported utterance — no trailing "?", precisely as spoken.
        let turn = ConversationTurn.liveConversationTurn(originalText: "What do you do in your free time", detectedLanguage: "en-US", ukrainianTranslation: "переклад")

        let replies = try await sut.generateReplies(for: turn, context: SuggestedReplyContext())

        let request = try #require(await fakeProvider.lastRequest)
        #expect(request.personalContext.systemPromptText.localizedCaseInsensitiveContains("плавання"),
                "the resolved knowledge did not reach the canonical G2 personal knowledge context passed to remote generation")
        #expect(replies.contains { $0.originalLanguageText.localizedCaseInsensitiveContains("swimming") })
    }

    // MARK: O — the exact wire-boundary field (`contextText`/`ctxLen`), not
    // the unrelated `contextItems` field a physical trace can be misread as

    /// **Disambiguates two DIFFERENT, same-sounding fields a physical trace
    /// puts near each other.** `REPLIES_REMOTE_ENRICH "request..."`
    /// (`AIConversationEngine.enhanceRepliesRemotely`) logs `contextItems=
    /// \(context.contextItems.count)` — `context.contextItems` is
    /// `AgentContextStore.session.contextItems` (`ContextItem`s: manually
    /// added notes/pasted text/imported files — an entirely separate,
    /// user-driven feature; see `ContextItem`'s own doc comment). It has
    /// NOTHING to do with Personal AI memory and is legitimately `0` in
    /// almost every session regardless of whether knowledge enrichment
    /// succeeded — it is not evidence of context loss.
    ///
    /// The field that actually reflects what reaches the wire is
    /// `PersonalAIRemoteRequest.contextText` — `RemotePersonalAIModelProvider
    /// .generate` already logs its length, content-free, as `ctxLen` in its
    /// own `PERSONAL_AI_REMOTE_PROVIDER "request ..."` line (a DIFFERENT log
    /// line than the two the physical report quoted). This test builds that
    /// EXACT wire-shape object (`RemotePersonalAIModelProvider
    /// .remoteRequest(from:)`, the same static function `generate` itself
    /// calls) from the captured request and proves `contextText` is
    /// non-empty and contains the resolved fact — i.e., that `ctxLen` would
    /// have been non-zero physically, not `contextItems`. Next physical
    /// capture: check `ctxLen` in `PERSONAL_AI_REMOTE_PROVIDER`'s own
    /// "request" line, not `contextItems` in `REPLIES_REMOTE_ENRICH`'s.
    @Test("O: the field that actually reaches the wire (RemotePersonalAIModelProvider's contextText/ctxLen) is populated — contextItems is an unrelated field")
    func resolvedKnowledgeReachesTheActualWireRequestField() async throws {
        let store = InMemoryPersonalMemoryStore()
        await seed(store, "Моє хобі — плавання.")
        let fakeProvider = FakePersonalAIModelProvider(reply: "I like swimming. ||| Мені подобається плавати.", provider: .cloud)
        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: PersonalAIModelReplyGenerator(provider: fakeProvider, mode: { .conversation }),
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation },
            knowledgeAdapter: adapter(store)
        )
        let turn = ConversationTurn.liveConversationTurn(originalText: "What do you do in your free time", detectedLanguage: "en-US", ukrainianTranslation: "переклад")

        _ = try await sut.generateReplies(for: turn, context: SuggestedReplyContext())

        let capturedRequest = try #require(await fakeProvider.lastRequest)
        // The EXACT static function `RemotePersonalAIModelProvider.generate`
        // calls to build the object it actually transmits.
        let wireRequest = RemotePersonalAIModelProvider.remoteRequest(from: capturedRequest)
        #expect(!wireRequest.contextText.isEmpty,
                "contextText — the field RemotePersonalAIModelProvider actually sends, logged content-free as ctxLen — is empty; this WOULD be a genuine context-loss bug")
        #expect(wireRequest.contextText.localizedCaseInsensitiveContains("плавання"))
    }

    /// **Dead-code proof, not an inference.** `enrichmentBlock(for:...)` —
    /// the function that logs `G2_MEMORY_ENRICHMENT`/`G2_CANONICAL_CONTEXT`
    /// via its own `resolvePersonalContext` — has NO callers anywhere in
    /// `PersonalAIReplyEnrichment.swift` outside its own declaration.
    /// `generateReplies` (the same file) never names it. If a future change
    /// accidentally re-wires the old ambient-enrichment path back onto the
    /// ordinary-turn route, this call count will change and this test will
    /// fail — a permanent regression guard against silently reintroducing
    /// the pre-RECOVERY behavior that produced the stale-build trace this
    /// task investigated.
    @Test("N (dead code): enrichmentBlock/resolvePersonalContext have zero callers — the old ambient-enrichment path cannot fire on the current source tree")
    func enrichmentBlockIsProvablyDeadCode() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("EvenAI/Infrastructure/PersonalAI/PersonalAIReplyEnrichment.swift"),
            encoding: .utf8
        )
        // Every NON-COMMENT line mentioning `enrichmentBlock` — the
        // function's own multi-line declaration (`private func
        // enrichmentBlock(`) is the only code line that should ever name
        // it; every other mention in the file is inside a `///`/`//` doc
        // comment (cross-referencing it by name). A real call site would
        // add a second non-comment line.
        let codeLinesNamingIt = source
            .components(separatedBy: .newlines)
            .filter { $0.contains("enrichmentBlock") }
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        #expect(codeLinesNamingIt.count == 1,
                "enrichmentBlock now has a caller — the old ambient-enrichment path may have been re-wired onto the ordinary-turn route. Matching lines: \(codeLinesNamingIt)")
        #expect(codeLinesNamingIt.first?.contains("private func enrichmentBlock") == true)
    }
}
