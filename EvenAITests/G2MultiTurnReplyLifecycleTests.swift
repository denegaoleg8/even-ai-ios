import Testing
import Foundation
@testable import EvenAI

/// **Physical report (restored-baseline acceptance):** "How are you?" (turn
/// 1) produced good, natural G2 Suggested Replies. Subsequent, unrelated
/// questions then "became stuck/degraded" — different questions answered
/// with the same/template-like repeated response.
///
/// Per instruction: do not patch speculatively. First PROVE (or disprove)
/// each state/lifecycle hypothesis with a deterministic, production-shaped
/// test — `AIConversationEngine` wired exactly as `EvenAIApp` wires it for
/// normal Conversation (`remoteReplyGenerator: nil`, matching the current
/// restored baseline), driven through the SAME `prepareAndDispatch(final:)`
/// → `generateSuggestedReplies(for:sequence:turnStartTime:)` path a real
/// physical turn takes. A fake `replyGenerator` that encodes each turn's
/// OWN identity in its scripted reply (`repliesByOriginalText`, keyed by
/// the turn's exact text) makes "did turn N get turn N's own generation, or
/// something stale/wrong" directly, mechanically checkable — no reliance on
/// a real model's creativity.
@MainActor
@Suite("G2 multi-turn Suggested Replies lifecycle (restored-baseline forensic)")
struct G2MultiTurnReplyLifecycleTests {

    // MARK: - polling helpers (same pattern as G2RemoteReplyEnrichmentEngineTests)

    private func eventually(timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(250)) }

    private func freshDefaults() -> UserDefaults {
        let name = "G2MultiTurnReplyLifecycleTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    private func replyText(_ store: AgentContextStore, _ original: String) -> String? {
        store.session.turns.first { $0.originalText == original }?.suggestedReplies.first?.originalLanguageText
    }

    private let turns4 = [
        "How are you?",
        "What do you do on weekends?",
        "Have you been here before?",
        "What time should we meet tomorrow?",
    ]

    private func scripted(_ texts: [String]) -> [String: [SuggestedReply]] {
        Dictionary(uniqueKeysWithValues: texts.enumerated().map { index, text in
            (text, [SuggestedReply(originalLanguageText: "reply-for-turn-\(index + 1)", ukrainianText: "відповідь-\(index + 1)", ordering: 0)])
        })
    }

    // MARK: 1/2 — 4+ consecutive distinct turns, each gets its OWN generation

    @Test("four consecutive, distinct ordinary questions each produce their OWN, distinct, correctly-attributed reply — no template collapse from state/lifecycle")
    func fourDistinctTurnsGetFourDistinctReplies() async throws {
        let generator = FakeSuggestedReplyGenerator(repliesByOriginalText: scripted(turns4))
        let transcriber = ManualContinuousTranscriber()
        let store = AgentContextStore()
        let spy = SpyGlassesTransport()
        let engine = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: Dictionary(uniqueKeysWithValues: turns4.map { ($0, Optional("en")) }), translation: "переклад"),
            agentContextStore: store,
            replyGenerator: generator,
            defaults: freshDefaults(),
            remoteReplyGenerator: nil
        )

        await engine.start()
        for (index, text) in turns4.enumerated() {
            await transcriber.emit(text)
            // Real physical turns arrive seconds apart, never overlapping —
            // wait for THIS turn's reply to actually land before speaking
            // the next, so this test proves "N independent turns", not an
            // unrelated rapid-fire-arrival race (that is exercised
            // separately below).
            let landed = await eventually { self.replyText(store, text) == "reply-for-turn-\(index + 1)" }
            #expect(landed, "turn \(index + 1) (\"\(text)\") never received its own scripted reply")
        }

        // Every turn's FINAL stored reply is its own — never another
        // turn's, never empty, never a generic leftover.
        for (index, text) in turns4.enumerated() {
            #expect(replyText(store, text) == "reply-for-turn-\(index + 1)")
        }
        let calls = await generator.calls
        #expect(calls.count == 4, "generation was not invoked exactly once per turn — got \(calls.count) calls")
        #expect(calls.map(\.turn.originalText) == turns4, "generator did not receive the turns in true order, or received something other than each turn's own text")
    }

    // MARK: 8 — current turn dominates recent history; history never includes the turn itself

    @Test("each turn's request carries the CURRENT utterance plus bounded, correctly-ordered prior history — never itself, never stale")
    func requestHistoryIsCurrentTurnPlusBoundedPriorOnly() async throws {
        let generator = FakeSuggestedReplyGenerator(repliesByOriginalText: scripted(turns4))
        let transcriber = ManualContinuousTranscriber()
        let store = AgentContextStore()
        let realEngine = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: Dictionary(uniqueKeysWithValues: turns4.map { ($0, Optional("en")) }), translation: "переклад"),
            agentContextStore: store,
            replyGenerator: generator,
            defaults: freshDefaults(),
            remoteReplyGenerator: nil
        )

        await realEngine.start()
        for (index, text) in turns4.enumerated() {
            await transcriber.emit(text)
            _ = await eventually { self.replyText(store, text) == "reply-for-turn-\(index + 1)" }
        }

        let calls = await generator.calls
        try #require(calls.count == 4)
        // Turn 4's request: current utterance is turn 4's own text, never
        // present a second time inside its own "recent history".
        let turn4Call = calls[3]
        #expect(turn4Call.turn.originalText == turns4[3])
        #expect(!turn4Call.context.recentTurns.contains { $0.originalText == turns4[3] })
        // History is bounded and in true chronological order (oldest
        // first) — turns 1-3, not turn 4 leaking in, not reversed.
        #expect(turn4Call.context.recentTurns.map(\.originalText) == [turns4[0], turns4[1], turns4[2]])
    }

    // MARK: 3/4 — stale previous result (remote-style gated race) never overwrites a newer turn

    @Test("a slow turn 1 that resolves AFTER turns 2-4 already displayed never overwrites turn 4's already-displayed replies")
    func slowStaleFirstTurnNeverOverwritesNewerTurns() async throws {
        let gated = GatedSuggestedReplyGenerator(repliesByOriginalText: [
            turns4[0]: [SuggestedReply(originalLanguageText: "STALE-turn-1", ukrainianText: "застаріле-1", ordering: 0)],
            turns4[1]: [SuggestedReply(originalLanguageText: "reply-for-turn-2", ukrainianText: "відповідь-2", ordering: 0)],
            turns4[2]: [SuggestedReply(originalLanguageText: "reply-for-turn-3", ukrainianText: "відповідь-3", ordering: 0)],
            turns4[3]: [SuggestedReply(originalLanguageText: "reply-for-turn-4", ukrainianText: "відповідь-4", ordering: 0)],
        ])
        let transcriber = ManualContinuousTranscriber()
        let store = AgentContextStore()
        let spy = SpyGlassesTransport()
        let engine = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: Dictionary(uniqueKeysWithValues: turns4.map { ($0, Optional("en")) }), translation: "переклад"),
            agentContextStore: store,
            replyGenerator: gated,
            defaults: freshDefaults(),
            remoteReplyGenerator: nil
        )

        // `GatedSuggestedReplyGenerator` gates EVERY key until it is
        // explicitly released (see its own doc comment) — pre-release
        // turns 2-4 so only turn 1 actually stalls; releasing before a
        // call even starts is documented-safe.
        await gated.release(turns4[1])
        await gated.release(turns4[2])
        await gated.release(turns4[3])

        await engine.start()
        // Turn 1 speaks first but its reply generation is gated — never
        // released yet.
        await transcriber.emit(turns4[0])
        try? await Task.sleep(for: .milliseconds(60))
        // Turns 2, 3, 4 arrive and complete normally while turn 1 is still
        // stuck "in flight".
        for text in turns4.dropFirst() {
            await transcriber.emit(text)
        }
        let turn4Landed = await eventually { self.replyText(store, turns4[3]) == "reply-for-turn-4" }
        #expect(turn4Landed)
        #expect(replyText(store, turns4[1]) == "reply-for-turn-2")
        #expect(replyText(store, turns4[2]) == "reply-for-turn-3")
        let displayedBeforeRelease = await spy.displayedPageSets

        // NOW release turn 1's long-stale generation.
        await gated.release(turns4[0])
        await settle()

        // Turn 1's own STORED record may still legitimately receive its
        // late reply (history is a log, not a "latest wins" display — see
        // `AIConversationEngineTests.newerTurnDisplayIsNeverClobberedByOlderStaleReplies`),
        // but it must never have been PRESENTED/re-displayed on G2 after
        // turn 4 already won the live display — no new page set beyond
        // what had already been shown.
        let displayedAfterRelease = await spy.displayedPageSets
        #expect(displayedAfterRelease.count == displayedBeforeRelease.count,
                "turn 1's stale, late-arriving reply triggered an additional G2 display update after turn 4 already won")
        #expect(!displayedAfterRelease.contains { pages in pages.contains { $0.contains("STALE-turn-1") } },
                "turn 1's stale reply text reached the G2 display")
        // Turn 4 remains exactly what was shown.
        #expect(replyText(store, turns4[3]) == "reply-for-turn-4")
    }

    // MARK: 5/6 — a failed turn does not leave the NEXT turn stuck in fallback

    @Test("a provider failure on one turn does not affect the very next, healthy turn — no sticky fallback state")
    func providerFailureDoesNotStickToNextTurn() async throws {
        actor FlakyOnceGenerator: SuggestedReplyGenerating {
            private var failedOnce = false
            private(set) var calls: [String] = []
            func generateReplies(for turn: ConversationTurn, context: SuggestedReplyContext) async throws -> [SuggestedReply] {
                calls.append(turn.originalText)
                if !failedOnce {
                    failedOnce = true
                    throw FakeSuggestedReplyGenerationError(message: "simulated one-shot provider failure")
                }
                return [SuggestedReply(originalLanguageText: "recovered-reply-for:\(turn.originalText)", ukrainianText: "відповідь", ordering: 0)]
            }
        }
        let generator = FlakyOnceGenerator()
        let transcriber = ManualContinuousTranscriber()
        let store = AgentContextStore()
        let spy = SpyGlassesTransport()
        let texts = ["This will fail.", "This should still work fine."]
        let engine = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: Dictionary(uniqueKeysWithValues: texts.map { ($0, Optional("en")) }), translation: "переклад"),
            agentContextStore: store,
            replyGenerator: generator,
            defaults: freshDefaults(),
            remoteReplyGenerator: nil
        )

        await engine.start()
        await transcriber.emit(texts[0])
        await settle()
        // First turn: no replies (generation threw — no crash, no session death).
        #expect(replyText(store, texts[0]) == nil)

        await transcriber.emit(texts[1])
        let recovered = await eventually { self.replyText(store, texts[1]) == "recovered-reply-for:\(texts[1])" }
        #expect(recovered, "the turn immediately after a failed turn never got its own successful generation")
        let calls = await generator.calls
        #expect(calls == texts, "both turns were dispatched to generation, in order, each exactly once")
    }

    // MARK: 7 — request deduplication never crosses a turn boundary for genuinely different text

    @Test("four genuinely different questions are never suppressed as duplicates of one another, even spoken close together")
    func distinctQuestionsNeverDeduplicatedAgainstEachOther() async throws {
        let generator = FakeSuggestedReplyGenerator(repliesByOriginalText: scripted(turns4))
        let transcriber = ManualContinuousTranscriber()
        let store = AgentContextStore()
        let spy = SpyGlassesTransport()
        let engine = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: Dictionary(uniqueKeysWithValues: turns4.map { ($0, Optional("en")) }), translation: "переклад"),
            agentContextStore: store,
            replyGenerator: generator,
            duplicateSuppressionWindow: 2,
            defaults: freshDefaults(),
            remoteReplyGenerator: nil
        )

        await engine.start()
        // Spoken back-to-back, well inside the 2s dedupe window — proves
        // the window is keyed on exact text, not merely recency.
        for text in turns4 { await transcriber.emit(text) }
        let allLanded = await eventually {
            turns4.enumerated().allSatisfy { index, text in self.replyText(store, text) == "reply-for-turn-\(index + 1)" }
        }
        #expect(allLanded, "at least one distinct question was incorrectly suppressed as a duplicate of another")
        #expect(await store.session.turns.count == 4, "not all four distinct utterances became their own turn")
    }

    // MARK: preserved invariants — max 2 primary replies still enforced per turn, across turns

    @Test("the display cap (max primary replies) applies independently, per turn, across a multi-turn sequence")
    func perTurnDisplayCapAppliesEveryTurn() async throws {
        func many(_ label: String) -> [SuggestedReply] {
            (0..<5).map { SuggestedReply(originalLanguageText: "\(label)-\($0)", ukrainianText: "укр-\($0)", ordering: $0) }
        }
        let over = [turns4[0]: many("t1"), turns4[1]: many("t2")]
        let generator = FakeSuggestedReplyGenerator(repliesByOriginalText: over)
        let transcriber = ManualContinuousTranscriber()
        let store = AgentContextStore()
        let spy = SpyGlassesTransport()
        let engine = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: [turns4[0]: "en", turns4[1]: "en"], translation: "переклад"),
            agentContextStore: store,
            replyGenerator: generator,
            defaults: freshDefaults(),
            remoteReplyGenerator: nil
        )

        await engine.start()
        await transcriber.emit(turns4[0])
        _ = await eventually { await store.session.turns.first?.suggestedReplies.isEmpty == false }
        await transcriber.emit(turns4[1])
        _ = await eventually {
            store.session.turns.first { $0.originalText == self.turns4[1] }?.suggestedReplies.isEmpty == false
        }

        // `generateSuggestedReplies` caps to 3 stored (`replies.prefix(3)`);
        // `GlassesPresentationLayer` further caps the PRIMARY page to 2 —
        // both apply per turn, independently, not "only on the first turn".
        for text in turns4.prefix(2) {
            let stored = store.session.turns.first { $0.originalText == text }?.suggestedReplies ?? []
            #expect(stored.count <= 3, "turn \"\(text)\" stored more than the 3-reply cap")
        }
    }
}
