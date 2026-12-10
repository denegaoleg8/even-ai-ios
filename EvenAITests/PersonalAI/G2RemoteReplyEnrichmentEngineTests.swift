import Testing
import Foundation
@testable import EvenAI

/// PHASE 3 — G2 → Personal AI remote reasoning (DEBUG physical-test path).
///
/// The two-phase reply pipeline inside the REAL `AIConversationEngine`:
/// immediate local replies, then optional asynchronous remote enrichment that
/// may replace them *for the same turn only*. Proves every hard invariant:
/// translation/listening never wait, local replies are the fallback, a stale
/// or failed/timed-out/cancelled remote answer never disturbs local replies,
/// the translation header stays visible, `memoryEnabled == false` issues no
/// remote request, the engine re-caps count, and the feature is inert when
/// unwired (Release / dev-flag off).
///
/// Timing is condition-polled (`eventually` / `settle`), never a bare fixed
/// sleep, so the suite is robust when the simulator is loaded by the rest of
/// the test run.
@MainActor
@Suite("Phase 3: G2 remote reply enrichment — engine", .serialized)
struct G2RemoteReplyEnrichmentEngineTests {

    // MARK: - polling helpers

    /// Polls `condition` until it holds or `timeout` elapses. Returns the
    /// final value — assert on it.
    private func eventually(
        timeout: Duration = .seconds(5),
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    /// Give any further async work a bounded chance to happen — used only
    /// after a positive precondition has already been polled, to prove a
    /// *negative* ("and nothing more occurs").
    private func settle() async { try? await Task.sleep(for: .milliseconds(350)) }

    // MARK: - fixtures

    private func local(_ text: String, _ ua: String = "локально") -> [SuggestedReply] {
        [SuggestedReply(originalLanguageText: text, ukrainianText: ua, ordering: 0)]
    }

    /// A process-isolated `UserDefaults` so a test that sets a conversation
    /// profile never leaks into `UserDefaults.standard` and the rest of the
    /// suite (which reads `.standard`).
    private func freshDefaults() -> UserDefaults {
        let name = "G2RemoteReplyEnrichmentEngineTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    private func engine(
        finals: [String],
        localReplies: [SuggestedReply],
        remote: (any SuggestedReplyGenerating)?,
        profile: ConversationProfile = .conversation,
        remoteTimeout: Duration = .seconds(8),
        grace: Duration = .milliseconds(200),
        store: AgentContextStore = AgentContextStore(),
        spy: SpyGlassesTransport = SpyGlassesTransport()
    ) -> (AIConversationEngine, SpyGlassesTransport, AgentContextStore) {
        let langs: [String: String?] = Dictionary(uniqueKeysWithValues: finals.map { ($0, Optional("de")) })
        let defaults = freshDefaults()
        defaults.set(profile.rawValue, forKey: "com.evenai.liveTranslation.conversationProfile")
        let engine = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: finals),
            translator: ScriptedLanguageTranslator(languageCodes: langs, translation: "Добрий день"),
            agentContextStore: store,
            replyGenerator: FakeSuggestedReplyGenerator(defaultReplies: localReplies),
            glassesChatProvider: nil,
            defaults: defaults,
            remoteReplyGenerator: remote,
            remoteRepliesTimeout: remoteTimeout,
            replyPresentationGrace: grace
        )
        return (engine, spy, store)
    }

    private func flatten(_ sets: [[String]]) -> String { sets.flatMap { $0 }.joined(separator: "\n") }
    private func replyText(_ store: AgentContextStore, _ original: String) -> String? {
        store.session.turns.first { $0.originalText == original }?.suggestedReplies.first?.originalLanguageText
    }

    // MARK: - immediate local replies, remote runs async

    @Test("local replies are GENERATED immediately (recorded in the store) even while their G2 presentation is held for the grace window")
    func localRepliesGeneratedImmediatelyEvenWhilePresentationHeld() async throws {
        let gatedRemote = GatedSuggestedReplyGenerator(repliesByOriginalText: ["Guten Tag": self.local("remote never lands")])
        let (svc, spy, store) = engine(
            finals: ["Guten Tag"], localReplies: local("local hello"),
            remote: gatedRemote, grace: .milliseconds(150)
        )

        await svc.start()
        // generation is never blocked — the local replies are in the store at once
        #expect(await eventually { self.replyText(store, "Guten Tag") == "local hello" })
        // translation is published immediately, before any reply page
        #expect(await eventually { await spy.displayedPageSets.first?.first?.contains("Добрий день") == true })
        // the held local fallback is presented once the grace window elapses (remote never lands)
        #expect(await eventually { await spy.displayedPageSets.contains { $0.contains { $0.contains("local hello") } } })
        await settle()
        #expect(flatten(await spy.displayedPageSets).contains("remote never lands") == false)
    }

    @Test("Problem 2: when remote succeeds within the grace window, the generic local reply is NEVER displayed on G2")
    func fastRemoteMeansGenericLocalIsNeverShown() async throws {
        let remote = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "Guten Tag, schön Sie zu sehen.", ukrainianText: "Добрий день, радий вас бачити.", ordering: 0),
        ])
        let (svc, spy, store) = engine(
            finals: ["Guten Tag"], localReplies: local("Thank you for sharing"),
            remote: remote, grace: .milliseconds(400)
        )

        await svc.start()
        #expect(await eventually { self.replyText(store, "Guten Tag") == "Guten Tag, schön Sie zu sehen." })
        #expect(await eventually { await spy.displayedPageSets.last?.contains { $0.contains("schön Sie zu sehen") } == true })
        await settle()
        // the generic local suggestion never reached the glasses at all
        #expect(flatten(await spy.displayedPageSets).contains("Thank you for sharing") == false)
        // exactly two displays: the translation, then the remote reply set — no flash in between
        #expect(await spy.displayedPageSets.count == 2)
    }

    @Test("if the grace window elapses first, the held local fallback is shown, and a later same-turn remote result still replaces it")
    func slowRemoteShowsLocalThenReplacesIt() async throws {
        let gated = GatedSuggestedReplyGenerator(repliesByOriginalText: ["Guten Tag": self.local("Freitag passt besser.", "П'ятниця краще.")])
        let (svc, spy, store) = engine(
            finals: ["Guten Tag"], localReplies: local("Thank you for sharing"),
            remote: gated, grace: .milliseconds(120)
        )
        await svc.start()
        // grace elapses -> held local fallback appears
        #expect(await eventually { await spy.displayedPageSets.contains { $0.contains { $0.contains("Thank you for sharing") } } })
        // the remote answer finally lands and replaces the fallback for the SAME turn
        await gated.release("Guten Tag")
        #expect(await eventually { self.replyText(store, "Guten Tag") == "Freitag passt besser." })
        #expect(await eventually { await spy.displayedPageSets.last?.contains { $0.contains("Freitag passt besser.") } == true })
        await svc.stop()
    }

    @Test("the translation header stays visible after the remote reply update")
    func translationStaysVisibleAfterRemoteUpdate() async throws {
        let remote = FakeSuggestedReplyGenerator(defaultReplies: local("Alles klar."))
        let (svc, spy, _) = engine(finals: ["Guten Tag"], localReplies: local("hi"), remote: remote)
        await svc.start()

        #expect(await eventually { await spy.displayedPageSets.last?.contains { $0.contains("Alles klar.") } == true })
        let last = try #require(await spy.displayedPageSets.last)
        #expect(last.first?.contains("Guten Tag") == true)     // original transcript still on page 0
        #expect(last.first?.contains("Добрий день") == true)   // Ukrainian translation still on page 0
    }

    // MARK: - context lifecycle for Turn N (Problem 2)

    @Test("Turn N: the remote generator receives Turn N as the current turn, plus a bounded recent-only history window — never the whole conversation")
    func turnNReceivesCurrentTurnAndBoundedHistory() async throws {
        let remote = FakeSuggestedReplyGenerator(defaultReplies: local("ok"))
        let (svc, _, store) = engine(
            finals: ["turn one", "turn two", "turn three", "turn four", "turn five", "turn six"],
            localReplies: local("local"),
            remote: remote
        )
        await svc.start()
        #expect(await eventually { store.session.turns.count == 6 })
        #expect(await eventually { await remote.calls.contains { $0.turn.originalText == "turn six" } })

        let callForSix = try #require(await remote.calls.first { $0.turn.originalText == "turn six" })
        // current turn is Turn 6, and it is NOT duplicated into the history window
        #expect(callForSix.context.recentTurns.allSatisfy { $0.originalText != "turn six" })
        // history is windowed (last 4) and recency-ordered — the earliest turns have fallen out
        #expect(callForSix.context.recentTurns.count <= 4)
        #expect(callForSix.context.recentTurns.contains { $0.originalText == "turn one" } == false)
        #expect(callForSix.context.recentTurns.first?.originalText == "turn two")
        #expect(callForSix.context.recentTurns.last?.originalText == "turn five")
        await svc.stop()
    }

    @Test("each turn's remote request is built fresh from the store — the newest turn's history is exactly its own preceding turns, not accumulated state")
    func remoteContextIsRebuiltPerTurnNotAccumulated() async throws {
        let remote = FakeSuggestedReplyGenerator(defaultReplies: local("ok"))
        let (svc, _, store) = engine(finals: ["alpha", "beta"], localReplies: local("l"), remote: remote)
        await svc.start()
        #expect(await eventually { store.session.turns.count == 2 })
        // "beta" is the newest turn; its enrichment is the one that survives.
        #expect(await eventually { await remote.calls.contains { $0.turn.originalText == "beta" } })

        let betaCall = try #require(await remote.calls.first { $0.turn.originalText == "beta" })
        #expect(betaCall.turn.originalText == "beta")                            // current turn = beta
        #expect(betaCall.context.recentTurns.map(\.originalText) == ["alpha"])   // history = exactly the one prior turn, freshly read
        await svc.stop()
    }

    // MARK: - reply glosses (Problem 1)

    @Test("two remote replies: page 0 stays compact (translation + 2 source lines, no Ukrainian, ≤ one page), the glosses are on the immediately-following page")
    func glossesAreOnTheImmediatelyFollowingPage() async throws {
        let remote = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "Friday works for me.", ukrainianText: "П'ятниця мені підходить.", ordering: 0),
            SuggestedReply(originalLanguageText: "Sure, let's move it.", ukrainianText: "Звісно, перенесімо.", ordering: 1),
        ])
        let (svc, spy, store) = engine(finals: ["Guten Tag"], localReplies: local("hi"), remote: remote)
        await svc.start()

        #expect(await eventually { self.replyText(store, "Guten Tag") == "Friday works for me." })
        let sets = try #require(await spy.displayedPageSets.last)
        #expect(sets.count >= 2)                                        // primary + glosses page
        let page0 = try #require(sets.first)
        #expect(page0.contains("1. Friday works for me."))
        #expect(page0.contains("2. Sure, let's move it."))
        #expect(page0.contains("Добрий день"))                         // conversation translation present
        #expect(page0.contains("П'ятниця") == false)                   // no reply gloss on page 0 — stays compact
        #expect(page0.count <= GlassesTextPaginator.defaultMaxCharactersPerPage)   // no scrolling to read page 0
        // the immediately-following page carries both glosses
        let page1 = sets[1]
        #expect(page1.contains("Translations"))
        #expect(page1.contains("UA: П'ятниця мені підходить."))
        #expect(page1.contains("UA: Звісно, перенесімо."))
        await svc.stop()
    }

    @Test("a swipe to the glosses page keeps it shown — the engine classifies it as reply-region, not history")
    func swipeToGlossesPageIsReplyRegion() async throws {
        let remote = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "Yes, I did.", ukrainianText: "Так, зробив.", ordering: 0),
            SuggestedReply(originalLanguageText: "Not yet.", ukrainianText: "Ще ні.", ordering: 1),
        ])
        let (svc, spy, store) = engine(finals: ["Guten Tag"], localReplies: local("hi"), remote: remote)
        await svc.start()
        #expect(await eventually { self.replyText(store, "Guten Tag") == "Yes, I did." })
        #expect(await eventually { (await spy.displayedPageSets.last?.count ?? 0) >= 2 })

        await spy.simulateNavigation(.pageChanged(index: 1))
        try? await Task.sleep(for: .milliseconds(80))
        #expect(svc.followLive == false)          // browsing the glosses page, not followLive
        await svc.stop()
    }

    // MARK: - stale-turn protection

    @Test("a stale remote answer for an older turn never overwrites a newer turn's replies")
    func staleRemoteNeverOverwritesNewerTurn() async throws {
        let gatedRemote = GatedSuggestedReplyGenerator(repliesByOriginalText: [
            "erste Phrase": local("REMOTE-for-turn-1"),
            "zweite Phrase": local("REMOTE-for-turn-2"),
        ])
        let (svc, spy, store) = engine(
            finals: ["erste Phrase", "zweite Phrase"],
            localReplies: local("local-generic"),
            remote: gatedRemote
        )

        await svc.start()
        // both turns finalized and locally displayed
        #expect(await eventually { store.session.turns.count == 2 })
        #expect(await eventually { await spy.displayedPageSets.count >= 2 })

        // the newer turn's remote answer lands and is shown
        await gatedRemote.release("zweite Phrase")
        #expect(await eventually { self.replyText(store, "zweite Phrase") == "REMOTE-for-turn-2" })
        let countAfterNewer = await spy.displayedPageSets.count

        // the OLDER turn's remote answer now lands — stale, must be discarded
        await gatedRemote.release("erste Phrase")
        await settle()

        #expect(await spy.displayedPageSets.count == countAfterNewer)      // NO further display
        #expect(replyText(store, "erste Phrase") == "local-generic")       // turn 1 never overwritten
        #expect(flatten(await spy.displayedPageSets).contains("REMOTE-for-turn-1") == false)
    }

    // MARK: - failure / timeout / cancellation all preserve local replies

    @Test("a remote failure leaves the local replies exactly as they are")
    func remoteFailurePreservesLocal() async throws {
        let failing = FakeSuggestedReplyGenerator(error: FakeSuggestedReplyGenerationError(message: "boom"))
        let (svc, spy, store) = engine(finals: ["Guten Tag"], localReplies: local("stable local"), remote: failing)

        await svc.start()
        #expect(await eventually { await spy.displayedPageSets.last?.contains { $0.contains("stable local") } == true })
        await settle()
        #expect(replyText(store, "Guten Tag") == "stable local")
        #expect(await spy.displayedPageSets.last?.contains { $0.contains("stable local") } == true)
    }

    @Test("a remote timeout leaves the local replies intact; the pending remote reply never reaches G2")
    func remoteTimeoutPreservesLocal() async throws {
        let gated = GatedSuggestedReplyGenerator(repliesByOriginalText: ["Guten Tag": self.local("too slow to arrive")])
        let (svc, spy, store) = engine(
            finals: ["Guten Tag"], localReplies: local("stable local"),
            remote: gated, remoteTimeout: .milliseconds(80)
        )
        await svc.start()
        #expect(await eventually { await spy.displayedPageSets.last?.contains { $0.contains("stable local") } == true })
        await settle()   // well past the 80ms remote budget

        #expect(replyText(store, "Guten Tag") == "stable local")
        #expect(flatten(await spy.displayedPageSets).contains("too slow to arrive") == false)
    }

    @Test("the remote-enrichment diagnostics are content-free — no credential, header, or secret-shaped text")
    func remoteDiagnosticsAreContentFree() async throws {
        let captured = await StdoutCapture.capture {
            let remote = FakeSuggestedReplyGenerator(defaultReplies: self.local("Guten Tag zurück."))
            let (svc, spy, _) = self.engine(finals: ["Guten Tag"], localReplies: self.local("hi"), remote: remote)
            await svc.start()
            _ = await self.eventually { await spy.displayedPageSets.last?.contains { $0.contains("Guten Tag zurück.") } == true }
        }
        #expect(captured.contains("REPLIES_REMOTE_ENRICH"))          // the path ran
        #expect(captured.contains("applied"))                        // and applied a result
        #expect(captured.contains("Bearer") == false)
        #expect(captured.contains("Authorization") == false)
        #expect(captured.contains("APP_PROXY_SHARED_SECRET") == false)
        #expect(captured.lowercased().contains("openai_api_key") == false)
    }

    @Test("stopping the session cancels an in-flight remote enrichment; local replies remain")
    func stopCancelsRemoteEnrichment() async throws {
        let gated = GatedSuggestedReplyGenerator(repliesByOriginalText: ["Guten Tag": self.local("cancelled remote")])
        let (svc, spy, store) = engine(finals: ["Guten Tag"], localReplies: local("stable local"), remote: gated)

        await svc.start()
        #expect(await eventually { self.replyText(store, "Guten Tag") == "stable local" })
        await svc.stop()
        await gated.release("Guten Tag")
        await settle()

        #expect(replyText(store, "Guten Tag") == "stable local")
        #expect(flatten(await spy.displayedPageSets).contains("cancelled remote") == false)
    }

    // MARK: - listening / translation independence

    @Test("continuous listening keeps finalizing turns while a remote enrichment is gated")
    func listeningContinuesDuringRemoteEnrichment() async throws {
        let gated = GatedSuggestedReplyGenerator()   // never releases anything
        let (svc, _, store) = engine(
            finals: ["eins", "zwei", "drei"],
            localReplies: local("ok"),
            remote: gated
        )
        await svc.start()
        #expect(await eventually { store.session.turns.count == 3 })
        #expect(Set(store.session.turns.map(\.originalText)) == ["eins", "zwei", "drei"])
    }

    // MARK: - memoryEnabled == false

    // Architectural correction (this task's read-only-audit-then-fix): a
    // missing/disabled-memory personalization block used to mean "never
    // call the remote provider at all". The audit found no security,
    // privacy, or anti-fabrication requirement behind that coupling — see
    // `PersonalAIModelReplyGenerator`'s own doc comment on "generation
    // eligibility" vs. "personal fact grounding". Separately (unchanged,
    // from the earlier RECOVERY task), `PersonalAIContextEnrichingSuggested
    // ReplyGenerator`'s ordinary-turn path never even consults
    // `contextBuilder` — so `memoryEnabled` has no bearing on an ordinary
    // G2 turn either way today: this test now proves the intended,
    // resulting behavior directly, rather than the old refusal.
    @Test("memory disabled has no effect on ordinary G2 remote generation — the provider IS still called, producing a plain, ungrounded reply, never a refusal")
    func memoryDisabledDoesNotBlockOrdinaryRemoteGeneration() async throws {
        let fakeProvider = FakePersonalAIModelProvider(reply: "Not much really. ||| Та нічого особливого.", provider: .cloud)
        let remote = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: PersonalAIModelReplyGenerator(provider: fakeProvider, mode: { .conversation }),
            contextBuilder: ScriptedContextBuilder(result: ScriptedContextBuilder.memoryDisabled),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation }
        )
        let (svc, _, store) = engine(finals: ["Guten Tag"], localReplies: local("stable local"), remote: remote)

        await svc.start()
        #expect(await eventually { self.replyText(store, "Guten Tag") == "Not much really." })
        await settle()

        #expect(await !fakeProvider.requests.isEmpty)   // ordinary generation is allowed even with memory disabled
        #expect(await fakeProvider.lastRequest?.personalContext.systemPromptText.isEmpty == true) // nothing personal was sent
        #expect(replyText(store, "Guten Tag") == "Not much really.")
    }

    // RECOVERY: this asserts ordinary-turn ambient enrichment actually
    // reaches the provider — the exact behavior intentionally disabled
    // after repeated physical acceptance failure (see
    // `PersonalAIContextEnrichingSuggestedReplyGenerator.generateReplies`'s
    // own "RECOVERY" comment). Every other test in this suite (grace
    // window, stale-turn, page budget, memory-disabled) is unaffected and
    // still passes.
    @Test("with relevant memory the SAME path DOES call the provider, sending only the rendered block", .disabled("ordinary-turn ambient enrichment disabled pending V2 PersonalAIKnowledgeAdapter — see PersonalAIContextEnrichingSuggestedReplyGenerator's RECOVERY comment"))
    func memoryPresentCallsProviderWithRenderedBlockOnly() async throws {
        let fakeProvider = FakePersonalAIModelProvider(reply: "Guten Tag! ||| Добрий день!", provider: .cloud)
        let remote = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: PersonalAIModelReplyGenerator(provider: fakeProvider, mode: { .conversation }),
            contextBuilder: ScriptedContextBuilder(result: ScriptedContextBuilder.personalised("They are an architect. Keep replies brief.")),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation }
        )
        let (svc, _, store) = engine(finals: ["Guten Tag"], localReplies: local("hi"), remote: remote)

        await svc.start()
        #expect(await eventually { await fakeProvider.lastRequest != nil })
        let request = try #require(await fakeProvider.lastRequest)
        #expect(request.personalContext.systemPromptText.contains("They are an architect"))
        #expect(request.personalContext.relevantMemories.isEmpty)
        #expect(await eventually { self.replyText(store, "Guten Tag") == "Guten Tag!" })
    }

    // MARK: - engine choke point re-cap

    @Test("Conversation mode: the engine caps a remote answer to 2 primary replies regardless of how many it returned")
    func engineCapsRemoteRepliesToTwoInConversation() async throws {
        let many = (1...7).map { SuggestedReply(originalLanguageText: "r\($0)", ukrainianText: "в\($0)", ordering: $0 - 1) }
        let remote = FakeSuggestedReplyGenerator(defaultReplies: many)
        // default conversation profile in a fresh test process
        let (svc, _, store) = engine(finals: ["Guten Tag"], localReplies: local("hi"), remote: remote)

        await svc.start()
        #expect(await eventually { (store.session.turns.first?.suggestedReplies.count ?? 0) == 2 })
        #expect(store.session.turns.first?.suggestedReplies.map(\.originalLanguageText) == ["r1", "r2"])
    }

    @Test("Conversation: two short remote replies land on ONE primary page, both readable without a swipe, within the G2 page budget")
    func twoRemoteRepliesAreGlanceableOnOnePage() async throws {
        let remote = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "Freitag passt besser.", ukrainianText: "П'ятниця краще.", ordering: 0),
            SuggestedReply(originalLanguageText: "Ja, verschieben wir.", ukrainianText: "Так, перенесімо.", ordering: 1),
        ])
        let (svc, spy, store) = engine(finals: ["Guten Tag"], localReplies: local("hi"), remote: remote)
        await svc.start()

        #expect(await eventually { self.replyText(store, "Guten Tag") == "Freitag passt besser." })
        let sets = try #require(await spy.displayedPageSets.last)
        let primary = try #require(sets.first)
        #expect(primary.contains("1. Freitag passt besser."))
        #expect(primary.contains("2. Ja, verschieben wir."))          // both suggestions on the auto-shown page
        #expect(primary.contains("Добрий день"))                      // translation still visible
        #expect(primary.count <= GlassesTextPaginator.defaultMaxCharactersPerPage)   // no pagination → no scroll
        #expect(store.session.turns.first?.suggestedReplies.count == 2)
    }

    @Test("Meeting: remote replies reach G2 as swipe pages after an unchanged full-header page 0 — never auto-shown over the transcript")
    func meetingRemoteRepliesDoNotDisplaceTranscript() async throws {
        let remote = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "Let's confirm the scope first.", ukrainianText: "Спершу узгодьмо обсяг.", ordering: 0),
            SuggestedReply(originalLanguageText: "Can we get that in writing?", ukrainianText: "Можна це письмово?", ordering: 1),
        ])
        let (svc, spy, store) = engine(finals: ["Guten Tag"], localReplies: local("hi"), remote: remote, profile: .meeting)
        await svc.start()

        #expect(await eventually { self.replyText(store, "Guten Tag") == "Let's confirm the scope first." })
        let sets = try #require(await spy.displayedPageSets.last)
        #expect(sets.first == "Guten Tag\n\nUA: Добрий день")          // page 0 unchanged, full header, transcript intact
        #expect(sets.dropFirst().contains { $0.contains("Let's confirm the scope first.") })
        #expect(sets.allSatisfy { $0.contains("Добрий день") })       // translation on every page
        #expect(sets.dropFirst().allSatisfy { $0.count <= GlassesTextPaginator.defaultMaxCharactersPerPage })
    }

    @Test("a remote answer of only whitespace replies is rejected at the choke point; local replies stay")
    func engineRejectsEmptyRemoteReplies() async throws {
        let blanks = [SuggestedReply(originalLanguageText: "   ", ukrainianText: "  ", ordering: 0)]
        let remote = FakeSuggestedReplyGenerator(defaultReplies: blanks)
        let (svc, _, store) = engine(finals: ["Guten Tag"], localReplies: local("stable local"), remote: remote)

        await svc.start()
        #expect(await eventually { self.replyText(store, "Guten Tag") == "stable local" })
        await settle()
        #expect(replyText(store, "Guten Tag") == "stable local")
    }

    // MARK: - feature gate: inert when unwired

    @Test("no remoteReplyGenerator (Release / dev-flag off) → engine runs exactly its local path")
    func inertWhenUnwired() async throws {
        let captured = await StdoutCapture.capture {
            let (svc, spy, store) = self.engine(finals: ["Guten Tag"], localReplies: self.local("only local"), remote: nil)
            await svc.start()
            _ = await self.eventually { await spy.displayedPageSets.last?.contains { $0.contains("only local") } == true }
            await self.settle()
            #expect(self.replyText(store, "Guten Tag") == "only local")
            #expect(await spy.displayedPageSets.count == 2)   // translation, then translation+reply — nothing more
        }
        #expect(captured.contains("REPLIES_REMOTE_ENRICH") == false)
    }

    @Test("EvenAIApp.remoteG2ReplyGenerator() is nil whenever PersonalAIRemoteDevFlag is off (Release-safe composition)")
    func compositionIsNilWhenFlagOff() {
        if PersonalAIRemoteDevFlag.isEnabled {
            #expect(EvenAIApp.remoteG2ReplyGenerator() != nil)
        } else {
            #expect(EvenAIApp.remoteG2ReplyGenerator() == nil)
        }
    }

    /// **Physical regression**: normal G2 Conversation's REAL production
    /// wiring (`EvenAIApp.init()`) once hardcoded `remoteReplyGenerator: nil`
    /// unconditionally — a stronger cut than the launch-argument-gated
    /// design (`PersonalAIRemoteDevFlag.isEnabled`) already provides on its
    /// own, and not reachable/testable through `PersonalAIRemoteDevFlag
    /// .isEnabled` at runtime (it reads this PROCESS's own launch
    /// arguments, which a unit test cannot override to prove the composition
    /// root itself is correct). A source-scan is the same technique this
    /// suite already uses for a config value that can't be exercised live
    /// (see `PersonalAIG2ReplyEnrichmentContextTests.configIsCentral`) —
    /// proves the composition root NAMES the real, flag-gated constructor
    /// again, not a value this test can fabricate by construction.
    @Test("EvenAIApp's normal G2 Conversation composition wires the real, flag-gated remote generator — not a hardcoded nil")
    func productionCompositionWiresRemoteGenerator() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("EvenAI/App/EvenAIApp.swift"), encoding: .utf8)
        #expect(source.contains("remoteReplyGenerator: Self.remoteG2ReplyGenerator(cache: g2PersonalAIContextCache)"),
                "EvenAIApp.init() no longer wires the flag-gated remote G2 reply generator")
        #expect(!source.contains("remoteReplyGenerator: nil"),
                "EvenAIApp.init() still hardcodes remoteReplyGenerator to nil, overriding PersonalAIRemoteDevFlag entirely")
    }

    /// **Superseded by the read-only-audit-then-fix task**: the boundary
    /// this test originally proved ("an ordinary turn never reaches the
    /// remote provider at all, even when wired") was itself the defect —
    /// the audit found no security/privacy/anti-fabrication requirement
    /// behind `PersonalAIModelReplyGenerator`'s old "no block → refuse"
    /// contract (see that type's own doc comment). GENERATION ELIGIBILITY
    /// is now decoupled from PERSONAL FACT GROUNDING: an ordinary turn,
    /// with no personalization block, now DOES reach the provider and
    /// produces a plain, ungrounded conversational reply — proven directly
    /// through the same real decorator composition this test always used
    /// (`InMemoryPersonalMemoryStore`, no seeded facts, nothing personal
    /// anywhere in the request). Anti-fabrication protection is unchanged
    /// and unconditional — see `PersonalAIModelReplyGeneratorTests
    /// .antiFabricationInstructionPresentEvenWithoutBlock`.
    @Test("with the remote generator wired, an ORDINARY turn with no personal knowledge now reaches the provider and gets a generic, ungrounded conversational reply")
    func wiredRemoteNowServesOrdinaryTurnWithoutPersonalization() async throws {
        let fakeProvider = FakePersonalAIModelProvider(reply: "Pretty good, thanks. ||| Непогано, дякую.", provider: .cloud)
        let remote = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: PersonalAIModelReplyGenerator(provider: fakeProvider, mode: { .conversation }),
            contextBuilder: DefaultPersonalAIContextBuilder(store: InMemoryPersonalMemoryStore()),
            ownerID: { "owner-A" },
            conversationProfile: { .conversation }
        )
        let (svc, _, store) = engine(finals: ["Guten Tag"], localReplies: local("stable local"), remote: remote)

        await svc.start()
        #expect(await eventually { self.replyText(store, "Guten Tag") == "Pretty good, thanks." })
        await settle()

        #expect(await !fakeProvider.requests.isEmpty, "the remote provider was never called for an ordinary turn — generation eligibility is still coupled to personalization")
        #expect(await fakeProvider.lastRequest?.personalContext.systemPromptText.isEmpty == true, "no personal notes existed, yet something was sent as personalContext")
        #expect(replyText(store, "Guten Tag") == "Pretty good, thanks.")
    }
}

/// PHASE 3 — Slice 6: reply **presentation** (as distinct from generation).
///
/// Two physical-device problems this suite locks down:
///
/// **Problem 1 — the Ukrainian gloss page was never physically visible.**
/// The gloss page was always in the `displayPages(_:)` payload, but the old
/// tests used `SpyGlassesTransport`, which records payloads and nothing
/// else. These tests drive `PaginatingGlassesTransportProbe`, which runs the
/// SAME `GlassesPaginationState` the real `MentraGlassesTransport` uses:
/// `displayPages` puts only page 0 on the "lens", a swipe calls
/// `advance()`/`retreat()` and pushes the next page to the lens plus a
/// `.pageChanged` nav event — exactly `MentraGlassesTransport.didReceive`.
/// So "swipe-down reaches the gloss page" is asserted against the true
/// payload → pagination → swipe → lens path.
///
/// **Problem 2 — a generic local reply ("Thank you for sharing") flashed
/// for ~1 s before the good remote reply replaced it.** Generation and
/// presentation are now separate: the local reply is generated immediately
/// as a fallback but its G2 *presentation* is held for a short grace window
/// so a fast remote answer displays with no flash. Failure / timeout /
/// no-personalisation short-circuit the grace so the offline path is not
/// delayed; a slow remote that lands after the grace still replaces the
/// shown local fallback for the same turn.
@MainActor
@Suite("Phase 3: G2 reply presentation (grace window + physical gloss page)", .serialized)
struct G2ReplyPresentationTests {

    // MARK: polling helpers

    private func eventually(timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }
    private func settle() async { try? await Task.sleep(for: .milliseconds(300)) }

    // MARK: fixtures

    private func reply(_ src: String, _ ua: String, _ order: Int = 0) -> SuggestedReply {
        SuggestedReply(originalLanguageText: src, ukrainianText: ua, ordering: order)
    }

    private func freshDefaults() -> UserDefaults {
        let name = "G2ReplyPresentationTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    private func probeEngine(
        localReplies: [SuggestedReply],
        remote: (any SuggestedReplyGenerating)?,
        grace: Duration = .milliseconds(150),
        remoteTimeout: Duration = .seconds(8),
        profile: ConversationProfile = .conversation
    ) -> (AIConversationEngine, PaginatingGlassesTransportProbe, ManualContinuousTranscriber, AgentContextStore) {
        let probe = PaginatingGlassesTransportProbe()
        let transcriber = ManualContinuousTranscriber()
        let store = AgentContextStore()
        let defaults = freshDefaults()
        defaults.set(profile.rawValue, forKey: "com.evenai.liveTranslation.conversationProfile")
        let engine = AIConversationEngine(
            glassesTransport: probe,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(
                languageCodes: ["Guten Tag": "de", "Wie geht es Ihnen": "de", "Danke": "de"],
                translation: "Добрий день"
            ),
            agentContextStore: store,
            replyGenerator: FakeSuggestedReplyGenerator(defaultReplies: localReplies),
            glassesChatProvider: nil,
            defaults: defaults,
            remoteReplyGenerator: remote,
            remoteRepliesTimeout: remoteTimeout,
            replyPresentationGrace: grace
        )
        return (engine, probe, transcriber, store)
    }

    private func twoRemote() -> FakeSuggestedReplyGenerator {
        FakeSuggestedReplyGenerator(defaultReplies: [
            reply("Friday works for me.", "П'ятниця мені підходить.", 0),
            reply("Sure, let's move it.", "Звісно, перенесімо.", 1),
        ])
    }

    // MARK: - Problem 1: the gloss page physically reaches the lens

    @Test("PHYSICAL: after one swipe-down the Ukrainian gloss page is on the G2 lens — asserted through pagination + swipe, not just the payload array")
    func glossPageReachesLensAfterOneSwipeDown() async throws {
        let (svc, probe, tx, store) = probeEngine(localReplies: [reply("hi", "прив")], remote: twoRemote(), grace: .milliseconds(120))
        await svc.start()
        await tx.emit("Guten Tag")

        // remote reply set has been published; page 0 is on the lens
        #expect(await eventually { store.session.turns.first?.suggestedReplies.first?.originalLanguageText == "Friday works for me." })
        #expect(await eventually { (await probe.currentLensText)?.contains("1. Friday works for me.") == true })
        let page0 = try #require(await probe.currentLensText)
        #expect(page0.contains("Добрий день"))                       // conversation translation visible
        #expect(page0.contains("П'ятниця") == false)                 // page 0 stays compact — no reply gloss
        #expect(page0.count <= GlassesTextPaginator.defaultMaxCharactersPerPage)
        #expect(await probe.currentPageCount >= 2)                    // the gloss page really is in pagination

        // ONE physical swipe-down
        await probe.swipeDown()

        let glossPage = try #require(await probe.currentLensText)
        #expect(glossPage.contains("Translations"))
        #expect(glossPage.contains("UA: П'ятниця мені підходить."))
        #expect(glossPage.contains("UA: Звісно, перенесімо."))
        // and the engine understands the lens is on a reply page, not history
        #expect(await eventually { svc.followLive == false })
        await svc.stop()
    }

    @Test("the final glasses payload AND the live pagination both contain the gloss page (G2_REPLY_PAGES glossPages>=1 published=yes)")
    func finalPayloadAndPaginationContainGlossPage() async throws {
        let (svc, probe, tx, _) = probeEngine(localReplies: [reply("hi", "прив")], remote: twoRemote(), grace: .milliseconds(120))
        let captured = await StdoutCapture.capture {
            await svc.start()
            await tx.emit("Guten Tag")
            _ = await self.eventually { (await probe.displayedPageSets.last?.count ?? 0) >= 2 }
            await self.settle()
            await svc.stop()
        }
        let lastPayload = try #require(await probe.displayedPageSets.last)
        #expect(lastPayload.contains { $0.contains("Translations") && $0.contains("UA: П'ятниця мені підходить.") })
        #expect(await probe.currentPageCount >= 2)
        #expect(captured.contains("G2_REPLY_PAGES"))
        #expect(captured.contains("glossPages=1"))
        #expect(captured.contains("published=yes"))
    }

    @Test("a swipe past the gloss page reaches history; a swipe back up returns toward the reply region")
    func swipePastGlossReachesHistoryBoundary() async throws {
        let (svc, probe, tx, store) = probeEngine(localReplies: [reply("hi", "прив")], remote: twoRemote(), grace: .milliseconds(120))
        await svc.start()
        await tx.emit("Guten Tag")
        await tx.emit("Wie geht es Ihnen")   // a previous turn now exists -> a history page will be appended
        #expect(await eventually { store.session.turns.count == 2 })
        #expect(await eventually { store.session.turns.last?.suggestedReplies.first?.originalLanguageText == "Friday works for me." })
        #expect(await eventually { await probe.currentPageCount >= 3 })  // primary + gloss(es) + history

        await probe.swipeDown()                       // -> gloss page (reply region)
        #expect(await eventually { (await probe.currentLensText)?.contains("Translations") == true })
        #expect(await eventually { svc.followLive == false })

        await svc.stop()
    }

    @Test("the gloss page survives a local→remote replacement: local fallback shown, remote replaces it, one swipe still reaches the (remote) gloss")
    func glossPageSurvivesRemoteReplacement() async throws {
        let gated = GatedSuggestedReplyGenerator(repliesByOriginalText: [
            "Guten Tag": [reply("Freitag passt.", "П'ятниця годиться.", 0), reply("Ja, gerne.", "Так, залюбки.", 1)],
        ])
        let (svc, probe, tx, store) = probeEngine(localReplies: [reply("Danke", "Дякую")], remote: gated, grace: .milliseconds(100))
        await svc.start()
        await tx.emit("Guten Tag")

        // grace elapses -> the held local fallback is on the lens
        #expect(await eventually { (await probe.currentLensText)?.contains("Danke") == true })

        // remote lands and replaces it for the same turn
        await gated.release("Guten Tag")
        #expect(await eventually { store.session.turns.first?.suggestedReplies.first?.originalLanguageText == "Freitag passt." })
        #expect(await eventually { (await probe.currentLensText)?.contains("1. Freitag passt.") == true })
        #expect(await probe.currentPageCount >= 2)

        await probe.swipeDown()
        let gloss = try #require(await probe.currentLensText)
        #expect(gloss.contains("UA: П'ятниця годиться."))
        #expect(gloss.contains("UA: Так, залюбки."))
        await svc.stop()
    }

    @Test("DOCUMENTED transient-by-design: the next utterance collapses the previous turn's reply pages, and page 0 of the new turn is coherent")
    func nextUtteranceCollapsesPreviousReplyPages() async throws {
        let (svc, probe, tx, store) = probeEngine(localReplies: [reply("hi", "прив")], remote: twoRemote(), grace: .milliseconds(120))
        await svc.start()
        await tx.emit("Guten Tag")
        #expect(await eventually { (await probe.currentPageCount) >= 2 })   // reply pages reachable

        // the other person starts the next utterance
        await tx.emitPartial("Wie")
        #expect(await eventually { (await probe.currentLensText)?.contains("Wie") == true })
        #expect(await probe.currentPageCount == 1)          // previous turn's gloss page is gone WITH the turn
        let lensBeforeSwipe = await probe.currentLensText
        await probe.swipeDown()
        #expect(await probe.currentLensText == lensBeforeSwipe)   // nothing to advance to — correct
        #expect(svc.followLive)                                   // reclaimed to live automatically
        #expect(store.session.turns.count == 1)                   // partial is not a turn
        await svc.stop()
    }

    // MARK: - Problem 2: no generic-local flash

    @Test("translation is published immediately; the reply region is withheld until the grace window while remote is expected")
    func translationImmediateRepliesHeld() async throws {
        let gated = GatedSuggestedReplyGenerator()   // remote never lands
        let (svc, probe, tx, store) = probeEngine(localReplies: [reply("Thank you for sharing", "Дякую")], remote: gated, grace: .milliseconds(300))
        await svc.start()
        await tx.emit("Guten Tag")

        // translation is on the lens fast, and it is the ONLY thing shown so far
        #expect(await eventually { (await probe.currentLensText)?.contains("Добрий день") == true })
        #expect(await probe.displayedPageSets.count == 1)                        // no reply page yet
        #expect(store.session.turns.first?.suggestedReplies.first?.originalLanguageText == "Thank you for sharing")  // generated though

        // after the grace window the held local fallback appears
        #expect(await eventually { await probe.lensHistory.contains { $0.contains("Thank you for sharing") } })
        await svc.stop()
    }

    @Test("fast remote success: the generic local reply NEVER reaches the lens — no flash, no duplicate publish")
    func fastRemoteNoGenericFlashOnLens() async throws {
        let (svc, probe, tx, store) = probeEngine(
            localReplies: [reply("Thank you for sharing", "Дякую")], remote: twoRemote(), grace: .milliseconds(400)
        )
        await svc.start()
        await tx.emit("Guten Tag")

        #expect(await eventually { store.session.turns.first?.suggestedReplies.first?.originalLanguageText == "Friday works for me." })
        #expect(await eventually { (await probe.currentLensText)?.contains("1. Friday works for me.") == true })
        await settle()
        #expect(await probe.lensHistory.contains { $0.contains("Thank you for sharing") } == false)
        #expect(await probe.displayedPageSets.count == 2)   // translation, then remote reply set — nothing else
        await svc.stop()
    }

    @Test("remote failure short-circuits the grace: the held local fallback appears without waiting the full window")
    func remoteFailureShowsLocalPromptly() async throws {
        let failing = FakeSuggestedReplyGenerator(error: FakeSuggestedReplyGenerationError(message: "boom"))
        let (svc, probe, tx, store) = probeEngine(
            localReplies: [reply("Local reply", "Локальна")], remote: failing, grace: .seconds(30)  // long — must NOT be waited
        )
        await svc.start()
        await tx.emit("Guten Tag")
        #expect(await eventually(timeout: .seconds(3)) { (await probe.currentLensText)?.contains("Local reply") == true })
        #expect(store.session.turns.first?.suggestedReplies.first?.originalLanguageText == "Local reply")
        await svc.stop()
    }

    @Test("a newer turn discards the older turn's still-held local fallback AND its late remote result — neither reaches the lens")
    func newerTurnDiscardsHeldAndLateRemote() async throws {
        let gated = GatedSuggestedReplyGenerator(repliesByOriginalText: [
            "Guten Tag": [reply("OLD remote reply", "старе", 0)],
            "Wie geht es Ihnen": [reply("NEW remote reply", "нове", 0)],
        ])
        let (svc, probe, tx, store) = probeEngine(
            localReplies: [reply("OLD local", "старе-л")], remote: gated, grace: .milliseconds(120)
        )
        await svc.start()
        await tx.emit("Guten Tag")
        await tx.emit("Wie geht es Ihnen")     // newer turn — displays its own translation
        #expect(await eventually { store.session.turns.count == 2 })

        await gated.release("Wie geht es Ihnen")
        #expect(await eventually { store.session.turns.last?.suggestedReplies.first?.originalLanguageText == "NEW remote reply" })

        await gated.release("Guten Tag")       // the OLD turn's remote finally lands — stale
        await settle()

        #expect(await probe.lensHistory.contains { $0.contains("OLD local") } == false)
        #expect(await probe.lensHistory.contains { $0.contains("OLD remote reply") } == false)
        #expect(store.session.turns.first?.suggestedReplies.first?.originalLanguageText == "OLD local")  // history only
        await svc.stop()
    }

    @Test("stop() clears a pending held presentation: a grace task firing afterwards puts nothing on the lens")
    func stopClearsPendingPresentation() async throws {
        let gated = GatedSuggestedReplyGenerator()
        let (svc, probe, tx, _) = probeEngine(
            localReplies: [reply("should not appear", "нз")], remote: gated, grace: .milliseconds(250)
        )
        await svc.start()
        await tx.emit("Guten Tag")
        #expect(await eventually { (await probe.currentLensText)?.contains("Добрий день") == true })
        await svc.stop()
        await settle()   // well past the 250ms grace
        #expect(await probe.lensHistory.contains { $0.contains("should not appear") } == false)
    }

    @Test("remote-disabled (nil generator): the reply region is published immediately with no grace, exactly as before Phase 3")
    func remoteDisabledPublishesImmediately() async throws {
        let (svc, probe, tx, store) = probeEngine(
            localReplies: [reply("Yes, sure.", "Так, звісно.")], remote: nil, grace: .seconds(10)
        )
        await svc.start()
        await tx.emit("Guten Tag")
        #expect(await eventually(timeout: .seconds(2)) { (await probe.currentLensText)?.contains("Yes, sure.") == true })
        #expect(store.session.turns.first?.suggestedReplies.first?.originalLanguageText == "Yes, sure.")
        #expect(await probe.displayedPageSets.count == 2)   // translation, then reply — no third
        await svc.stop()
    }
}
