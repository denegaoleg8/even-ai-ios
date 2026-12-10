import Testing
import Foundation
import SwiftData
@testable import EvenAI

/// A brand-new, isolated in-memory SwiftData container — backs
/// `LocalGlassesChatStore` in every test below that exercises the
/// (local-first, no-network) Glasses Chat append path, so tests never
/// share persisted state with each other or the real app.
private func freshGlassesChatStore() -> LocalGlassesChatStore {
    let schema = Schema([ChatEntity.self, MessageEntity.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try! ModelContainer(for: schema, configurations: [configuration])
    return LocalGlassesChatStore(modelContainer: container)
}

/// Ambient G2-mic translation — the only Voice feature ("Dictate to Chat"
/// was removed) — app-level, not owned by any screen (see
/// `AIConversationEngine`'s doc comment). These tests exercise its
/// decision pipeline (dedupe, empty/uncertain/Ukrainian filtering,
/// translation dispatch, cleanup) and its app-level lifecycle (surviving
/// construction independent of any view, stopping only on an explicit
/// `stop()` or connection loss — never on navigation or `scenePhase`)
/// entirely through fakes — no real `Speech`/`Translation`/PCM involved.
@MainActor
@Suite("AIConversationEngine")
struct AIConversationEngineTests {
    // Widened from 30ms: this suite now has ~30 tests, several running
    // real (fake-backed) async work concurrently under Swift Testing's
    // parallel scheduler — a 30ms budget was intermittently too tight
    // under that contention (confirmed non-deterministic across reruns:
    // a different, unrelated test/word failed each time, never the same
    // one twice — the signature of a scheduling margin issue, not a
    // logic bug). Test-only constant; does not reflect or affect any
    // production timing.
    private static let propagationDelay: Duration = .milliseconds(250)

    @Test("a foreign-language final phrase is translated and sent to the glasses")
    func foreignPhraseIsTranslatedAndSent() async throws {
        let spy = SpyGlassesTransport()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["hello there"]),
            translator: ScriptedLanguageTranslator(languageCodes: ["hello there": "en"], translation: "привіт")
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        // Milestone 6: the translation now reaches G2 via
        // `displayPages(_:)` (through `GlassesPresentationLayer`), not a
        // direct `sendText(_:)` call — `sentTexts` legitimately stays
        // empty; this is what actually carries the translation now.
        #expect(await spy.displayedPageSets == [["hello there\n\nUA: привіт"]])
    }

    @Test("Ukrainian speech is never translated or displayed")
    func ukrainianSpeechIsIgnored() async throws {
        let spy = SpyGlassesTransport()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["привіт, як справи"]),
            translator: ScriptedLanguageTranslator(languageCodes: ["привіт, як справи": "uk"])
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(await spy.sentTexts.isEmpty)
    }

    @Test("uncertain language detection displays nothing rather than a guess")
    func uncertainDetectionDisplaysNothing() async throws {
        let spy = SpyGlassesTransport()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["mmm uh"]),
            translator: ScriptedLanguageTranslator(languageCodes: ["mmm uh": nil])
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(await spy.sentTexts.isEmpty)
    }

    @Test("a duplicate final transcript is not translated or sent twice")
    func duplicateFinalTranscriptIsIgnored() async throws {
        let spy = SpyGlassesTransport()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["hello", "hello"]),
            translator: ScriptedLanguageTranslator(languageCodes: ["hello": "en"], translation: "привіт")
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        // Milestone 6: see `foreignPhraseIsTranslatedAndSent`'s comment —
        // `displayPages(_:)` is what actually carries this now.
        #expect(await spy.displayedPageSets == [["hello\n\nUA: привіт"]])
    }

    @Test("a translation failure leaves the session alive — no turn/display for that phrase, and a later phrase still works")
    func translationFailureLeavesSessionAlive() async throws {
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["Guten Tag", "hello there"], autoFinish: false),
            translator: ThrowingLanguageTranslator(failingTexts: ["Guten Tag"], translation: "привіт"),
            agentContextStore: store
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        // The failed phrase produced no turn and nothing was displayed —
        // `handle(final:)` returns as soon as `translated == nil` — but
        // the session stayed healthy enough to process the next, distinct
        // phrase normally: exactly one turn, for "hello there" alone.
        #expect(store.session.turns.map(\.originalText) == ["hello there"])
        #expect(await spy.displayedPageSets == [["hello there\n\nUA: привіт"]])
        // `state` never became `.error`, unlike a microphone-enable failure.
        #expect(service.state == .listening)
    }

    /// Regression guard for a real physical-device hang (not merely
    /// theorized): `AppleLanguageTranslator.translateToUkrainian` can
    /// block forever if the on-device `Translation` framework needs to
    /// present its own system UI at a moment another `.sheet` is already
    /// covering the view that hosts its `TranslationSession` — see
    /// `AIConversationEngine.translateWithTimeout`'s doc comment. Before
    /// the timeout existed, a stuck translation call would silently wedge
    /// `consume(_:)`'s sequential loop forever — every phrase after the
    /// stuck one would simply never be processed, with no error, no
    /// display update, and no visible sign anything had gone wrong.
    @Test("a translation call that never returns times out — the session stays alive and a later phrase still works")
    func translationTimeoutLeavesSessionAlive() async throws {
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["Guten Tag", "hello there"], autoFinish: false),
            translator: HangingLanguageTranslator(
                languageCodes: ["Guten Tag": "de", "hello there": "en"],
                hangingTexts: ["Guten Tag"],
                translation: "привіт"
            ),
            agentContextStore: store,
            translationTimeout: .milliseconds(30)
        )

        await service.start()
        try? await Task.sleep(for: .milliseconds(200)) // comfortably past the 30ms timeout

        // The hung phrase produced no turn and nothing was displayed for
        // it, but the session recovered and processed the next, distinct
        // phrase completely normally.
        #expect(store.session.turns.map(\.originalText) == ["hello there"])
        #expect(await spy.displayedPageSets == [["hello there\n\nUA: привіт"]])
        #expect(service.state == .listening)
    }

    @Test("an empty (or whitespace-only) final transcript is ignored")
    func emptyFinalTranscriptIsIgnored() async throws {
        let spy = SpyGlassesTransport()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["   ", ""]),
            translator: ScriptedLanguageTranslator(languageCodes: [:])
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(await spy.sentTexts.isEmpty)
    }

    @Test("a recognized final phrase and its translation are exposed as observable state, for Chat to read")
    func recognizedPhraseAndTranslationAreObservable() async throws {
        let spy = SpyGlassesTransport()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["hello there"]),
            translator: ScriptedLanguageTranslator(languageCodes: ["hello there": "en"], translation: "привіт")
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(service.lastRecognizedPhrase == "hello there")
        #expect(service.lastTranslation == "привіт")
    }

    @Test("stopping cleans up the microphone and recognition state")
    func stopCleansUpMicrophoneAndRecognitionState() async throws {
        let spy = SpyGlassesTransport()
        let transcriber = ScriptedContinuousTranscriber(finals: [])
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: [:])
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)
        await service.stop()

        #expect(await transcriber.stopCallCount == 1)
        #expect(await spy.microphoneEnabledCalls == [true, false])
        #expect(service.state == .idle)
    }

    @Test("a failure enabling the microphone surfaces a visible error, never a silent no-op")
    func microphoneFailureSurfacesError() async {
        let service = AIConversationEngine(
            glassesTransport: PairFailureGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: []),
            translator: ScriptedLanguageTranslator(languageCodes: [:])
        )

        await service.start()

        guard case .error = service.state else {
            Issue.record("Expected .error, got \(service.state)")
            return
        }
    }

    @Test("losing the G2 connection while listening stops the microphone and recognition, safely")
    func connectionLossStopsListening() async throws {
        let transport = ControllableGlassesTransport(initialState: .connected)
        let transcriber = ScriptedContinuousTranscriber(finals: [], autoFinish: false)
        let service = AIConversationEngine(
            glassesTransport: transport,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: [:])
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)
        #expect(service.state == .listening)

        await transport.simulateConnectionChange(.disconnected)
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(service.state == .idle)
        #expect(await transcriber.stopCallCount == 1)
        #expect(await transport.microphoneEnabledCalls == [true, false])
    }

    @Test("a connection change before Live Translation was ever started is a no-op")
    func connectionChangeBeforeStartIsIgnored() async throws {
        let transport = ControllableGlassesTransport(initialState: .connected)
        let service = AIConversationEngine(
            glassesTransport: transport,
            transcriber: ScriptedContinuousTranscriber(finals: []),
            translator: ScriptedLanguageTranslator(languageCodes: [:])
        )

        try? await Task.sleep(for: Self.propagationDelay)
        await transport.simulateConnectionChange(.disconnected)
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(service.state == .idle)
        #expect(await transport.microphoneEnabledCalls.isEmpty)
    }

    /// Regression guard for the earlier foreground-only design:
    /// `AIConversationEngine` has no `scenePhase`-reactive method at all
    /// (`handleScenePhaseChange` was removed along with `RootView`'s
    /// `.onChange(of: scenePhase)` wiring) — there is no external signal
    /// for navigation or backgrounding to send it, so listening simply
    /// continues through the passage of time with nothing else happening,
    /// exactly as it would across a Voice → Chat navigation or the screen
    /// locking. Only an explicit `stop()` or a lost G2 connection (both
    /// covered by other tests in this suite) end a session.
    @Test("Live Translation keeps listening with nothing else happening — no navigation/scenePhase signal exists to stop it")
    func keepsListeningWithNoExternalStopSignal() async throws {
        let spy = SpyGlassesTransport()
        let transcriber = ScriptedContinuousTranscriber(finals: [], autoFinish: false)
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: [:])
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)
        #expect(service.state == .listening)

        // Stands in for "time passes while the user navigates Voice → Chat
        // → Settings, or the screen locks" — nothing in this window should
        // touch the service.
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(service.state == .listening)
        #expect(await transcriber.stopCallCount == 0)
        #expect(await spy.microphoneEnabledCalls == [true])
    }

    // MARK: - Short-utterance handling

    /// Regression guard for the physically-confirmed "hello often dropped"
    /// bug's *pipeline* half (the other half — real language-detection
    /// confidence — is `AppleLanguageTranslatorTests`). Before the fix,
    /// `lastRecognizedPhrase` was set unconditionally the moment any
    /// non-empty final arrived, with no time bound — so a short phrase
    /// that failed anywhere downstream still permanently "used up" that
    /// exact text for deduping purposes, and every later retry of the
    /// same word was silently treated as a duplicate forever. This proves
    /// each of the exact words from the physical report is accepted and
    /// reaches G2 given a translator that *can* identify its language —
    /// isolating the pipeline's own dedupe logic from NLLanguageRecognizer
    /// specifically.
    @Test(
        "each short valid utterance from the physical report is accepted and reaches G2",
        arguments: ["hello", "hi", "yes", "no", "thanks", "okay", "goodbye"]
    )
    func shortValidUtterancesAreAccepted(word: String) async throws {
        let spy = SpyGlassesTransport()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: [word]),
            translator: ScriptedLanguageTranslator(languageCodes: [word: "en"], translation: "переклад")
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(await spy.displayedPageSets == [["\(word)\n\nUA: переклад"]])
    }

    @Test("a short phrase repeated after the dedupe window elapses is accepted again as a new, distinct turn")
    func shortPhraseRepeatedAfterWindowIsAcceptedAgain() async throws {
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: ["hello": "en"], translation: "привіт"),
            agentContextStore: store,
            duplicateSuppressionWindow: 0.05
        )

        await service.start()
        await transcriber.emit("hello")
        try? await Task.sleep(for: .milliseconds(30))
        #expect(store.session.turns.count == 1)

        // Past the 50ms window — a second, genuinely new "hello" utterance.
        try? await Task.sleep(for: .milliseconds(60))
        await transcriber.emit("hello")
        try? await Task.sleep(for: .milliseconds(30))

        #expect(store.session.turns.count == 2)
        // The second "hello" now also carries one page of look-back
        // context (the first "hello" turn) — see
        // GlassesPresentationLayer.conversationPages(for:previousTurn:).
        #expect(await spy.displayedPageSets == [
            ["hello\n\nUA: привіт"],
            ["hello\n\nUA: привіт", "Previous:\nhello\n\nUA: привіт"],
        ])
    }

    @Test("the same phrase repeated within the dedupe window is still rejected as a duplicate")
    func shortPhraseRepeatedWithinWindowIsRejected() async throws {
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: ["hello": "en"], translation: "привіт"),
            agentContextStore: store,
            duplicateSuppressionWindow: 5
        )

        await service.start()
        await transcriber.emit("hello")
        try? await Task.sleep(for: .milliseconds(20))
        await transcriber.emit("hello") // well within the 5s window
        try? await Task.sleep(for: .milliseconds(20))

        #expect(store.session.turns.count == 1)
        #expect(await spy.displayedPageSets == [["hello\n\nUA: привіт"]])
    }

    // MARK: - "Glasses Chat" persistence

    @Test("a finalized turn is appended to the Glasses Chat as a real, LOCALLY persisted message — no network/ChatServicing involved")
    func turnIsAppendedToGlassesChat() async throws {
        let spy = SpyGlassesTransport()
        let store = freshGlassesChatStore()
        let provider = GlassesChatProvider(localStore: store, defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["hello there"]),
            translator: ScriptedLanguageTranslator(languageCodes: ["hello there": "en"], translation: "привіт"),
            glassesChatProvider: provider
        )

        await service.start()
        try? await Task.sleep(for: .milliseconds(60))

        let chat = try await provider.findOrCreateGlassesChat()
        let appended = await store.fetchMessages(chatID: chat.id)
        #expect(appended.count == 1)
        #expect(appended.first?.role == .user)
        #expect(appended.first?.content.contains("hello there") == true)
        #expect(appended.first?.content.contains("привіт") == true)
    }

    @Test("when no ChatServicing/GlassesChatProvider is configured, Live Translation still works normally — Chat persistence is simply skipped")
    func noChatServiceConfiguredIsHarmless() async throws {
        let spy = SpyGlassesTransport()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["hello there"]),
            translator: ScriptedLanguageTranslator(languageCodes: ["hello there": "en"], translation: "привіт")
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(await spy.displayedPageSets == [["hello there\n\nUA: привіт"]])
    }

    // MARK: - Turn ordering / stale-async-task races

    /// Regression guard: phrase A's Glasses Chat append and suggested-reply
    /// generation are both slow (network-bound); phrase B finalizes before
    /// either completes. Neither of A's late-arriving side effects may
    /// disturb what's now on screen for B — A's chat message still gets
    /// appended (history is preserved, per the product requirement — the
    /// message itself is independent of "what's currently displayed"), but
    /// A's suggested replies must never redisplay over B's translation.
    @Test("phrase B's display is never clobbered by phrase A's slow, late-arriving suggested replies")
    func newerTurnDisplayIsNeverClobberedByOlderStaleReplies() async throws {
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let generator = GatedSuggestedReplyGenerator(repliesByOriginalText: [
            "phrase A": [SuggestedReply(originalLanguageText: "A-reply", ukrainianText: "А-відповідь", ordering: 0)],
        ])
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["phrase A", "phrase B"]),
            translator: ScriptedLanguageTranslator(
                languageCodes: ["phrase A": "en", "phrase B": "en"],
                translation: "переклад"
            ),
            agentContextStore: store,
            replyGenerator: generator
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)
        // Both translations displayed; A's replies still gated (never released).
        #expect(await spy.displayedPageSets.count == 2)

        // Release A's replies now, well after B is already the active turn.
        await generator.release("phrase A")
        try? await Task.sleep(for: Self.propagationDelay)

        let final = await spy.displayedPageSets
        #expect(final.count == 2) // no third, stale display update from A
        #expect(!final.contains { pages in pages.contains { $0.contains("A-reply") } })
        #expect(store.session.latestTurn?.originalText == "phrase B")
    }

    /// Same race, one level up: A's *Chat* append (a real, awaited network
    /// call in production) is slow enough to still be in flight when B
    /// finalizes and B's own append starts. Both must complete and land in
    /// history — chat history is a log, not a "latest wins" display — in
    /// the order they actually reach the backend, without either call
    /// corrupting or dropping the other.
    @Test("phrase A's Glasses Chat append and phrase B's append never interfere with each other")
    func concurrentGlassesChatAppendsDoNotInterfere() async throws {
        let spy = SpyGlassesTransport()
        let store = freshGlassesChatStore()
        let provider = GlassesChatProvider(localStore: store, defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["phrase A", "phrase B"]),
            translator: ScriptedLanguageTranslator(
                languageCodes: ["phrase A": "en", "phrase B": "en"],
                translation: "переклад"
            ),
            glassesChatProvider: provider
        )

        await service.start()
        try? await Task.sleep(for: .milliseconds(200))

        let chat = try await provider.findOrCreateGlassesChat()
        let appended = await store.fetchMessages(chatID: chat.id)
        #expect(appended.count == 2)
        #expect(appended.contains { $0.content.contains("phrase A") })
        #expect(appended.contains { $0.content.contains("phrase B") })
    }

    // MARK: - Explicit source-language selection

    /// Isolated `UserDefaults` for every test in this section — `sourceLanguageMode`
    /// persists to `UserDefaults`, and these tests actively call
    /// `setSourceLanguageMode(_:)`; sharing `.standard` across the whole
    /// test target would leak a selection from one test into every other
    /// test in this file (including ones that never touch language mode
    /// at all and assume the `.auto` default).
    private func freshDefaults() -> UserDefaults {
        UserDefaults(suiteName: "AIConversationEngineTests.\(UUID().uuidString)")!
    }

    @Test("explicit English mode bypasses auto language detection entirely — a translator that can never detect anything still succeeds")
    func explicitEnglishBypassesDetection() async throws {
        let spy = SpyGlassesTransport()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["some phrase"]),
            translator: ScriptedLanguageTranslator(languageCodes: [:], translation: "переклад"),
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.en)

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(await spy.displayedPageSets == [["some phrase\n\nUA: переклад"]])
    }

    @Test("explicit German mode bypasses auto language detection entirely — a translator that can never detect anything still succeeds")
    func explicitGermanBypassesDetection() async throws {
        let spy = SpyGlassesTransport()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["ein Satz"]),
            translator: ScriptedLanguageTranslator(languageCodes: [:], translation: "переклад"),
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.de)

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(await spy.displayedPageSets == [["ein Satz\n\nUA: переклад"]])
    }

    @Test("explicit Polish mode bypasses auto language detection entirely — a translator that can never detect anything still succeeds")
    func explicitPolishBypassesDetection() async throws {
        let spy = SpyGlassesTransport()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["jakieś zdanie"]),
            translator: ScriptedLanguageTranslator(languageCodes: [:], translation: "переклад"),
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.pl)

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(await spy.displayedPageSets == [["jakieś zdanie\n\nUA: переклад"]])
    }

    @Test("the selected source language mode persists across AIConversationEngine instances, simulating an app relaunch")
    func sourceLanguageModePersists() async throws {
        let defaults = freshDefaults()
        let service1 = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: []),
            translator: ScriptedLanguageTranslator(languageCodes: [:]),
            defaults: defaults
        )
        #expect(service1.sourceLanguageMode == .auto) // nothing persisted yet
        service1.setSourceLanguageMode(.de)

        // A fresh instance reading the SAME defaults — stands in for the
        // app relaunching, since AIConversationEngine is constructed
        // once at app level in production.
        let service2 = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: []),
            translator: ScriptedLanguageTranslator(languageCodes: [:]),
            defaults: defaults
        )
        #expect(service2.sourceLanguageMode == .de)
    }

    // MARK: - Auto mode detection, locking, and hysteresis

    @Test("Auto detects and locks English from the first confidently-detected utterance")
    func autoLocksEnglish() async throws {
        let store = AgentContextStore()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: ["hello there"]),
            translator: ScriptedLanguageTranslator(languageCodes: ["hello there": "en"], translation: "переклад"),
            agentContextStore: store,
            defaults: freshDefaults()
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(store.session.turns.last?.detectedLanguage == "en")
    }

    @Test("Auto detects and locks German from the first confidently-detected utterance")
    func autoLocksGerman() async throws {
        let store = AgentContextStore()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: ["Guten Tag"]),
            translator: ScriptedLanguageTranslator(languageCodes: ["Guten Tag": "de"], translation: "переклад"),
            agentContextStore: store,
            defaults: freshDefaults()
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(store.session.turns.last?.detectedLanguage == "de")
    }

    @Test("Auto detects and locks Polish from the first confidently-detected utterance")
    func autoLocksPolish() async throws {
        let store = AgentContextStore()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: ["Dzień dobry"]),
            translator: ScriptedLanguageTranslator(languageCodes: ["Dzień dobry": "pl"], translation: "переклад"),
            agentContextStore: store,
            defaults: freshDefaults()
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(store.session.turns.last?.detectedLanguage == "pl")
    }

    /// The core hysteresis regression guard: the translator is scripted so
    /// that if detection were consulted for "okay", it would say English —
    /// the WRONG answer once the session is locked to German. A correctly
    /// implemented lock reuses German instead of trusting that detection,
    /// exactly matching "short ambiguous phrases... must not cause
    /// unnecessary language switching."
    @Test("Auto reuses the locked language for a short ambiguous phrase, even when detection alone would disagree")
    func autoReusesLockForShortAmbiguousPhraseDespiteConflictingDetection() async throws {
        let store = AgentContextStore()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: ["Guten Tag", "okay"], autoFinish: false),
            translator: ScriptedLanguageTranslator(
                languageCodes: ["Guten Tag": "de", "okay": "en"],
                translation: "переклад"
            ),
            agentContextStore: store,
            defaults: freshDefaults()
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(store.session.turns.map(\.detectedLanguage) == ["de", "de"])
    }

    @Test("Auto does not oscillate away from a locked language when a later, longer phrase confidently agrees with it")
    func autoDoesNotOscillateWhenDetectionAgrees() async throws {
        let store = AgentContextStore()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: ["Guten Tag", "Wie geht es dir heute"], autoFinish: false),
            translator: ScriptedLanguageTranslator(
                languageCodes: ["Guten Tag": "de", "Wie geht es dir heute": "de"],
                translation: "переклад"
            ),
            agentContextStore: store,
            defaults: freshDefaults()
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(store.session.turns.map(\.detectedLanguage) == ["de", "de"])
    }

    @Test("Auto switches the lock when a longer, later phrase confidently detects a genuinely different primary language")
    func autoSwitchesOnStrongEvidence() async throws {
        let store = AgentContextStore()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: ["Guten Tag", "How are you doing today"], autoFinish: false),
            translator: ScriptedLanguageTranslator(
                languageCodes: ["Guten Tag": "de", "How are you doing today": "en"],
                translation: "переклад"
            ),
            agentContextStore: store,
            defaults: freshDefaults()
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(store.session.turns.map(\.detectedLanguage) == ["de", "en"])
    }

    // MARK: - Physical G2 trace fix (STEP 1): Cyrillic script vs. a stale Auto lock
    //
    // Physical retest found "Як мене звати?" (Ukrainian, spoken through G2)
    // mis-transcribed by on-device STT as "Как тебе звати" — a SEPARATE,
    // already-analyzed STT bug, not what these tests are about. Tracing that
    // exact pipeline surfaced a second, independent bug: when
    // `NLLanguageRecognizer`'s confidence for a short Cyrillic phrase falls
    // under `AppleLanguageTranslator.confidenceThreshold`, `detectedLanguageCode`
    // legitimately returns `nil` ("undetectable") — and the OLD
    // `computeSourceLanguage` blindly reused whatever language Auto was
    // already locked to, mislabeling an obviously-Cyrillic utterance as
    // English/German/Polish. These tests prove the fix: `CyrillicScript
    // .isPresent(in:)` is checked before ever falling back to a stale lock.

    @Test("Auto: a previously-locked English session does not mislabel a clearly Cyrillic Ukrainian utterance as English")
    func autoDoesNotMislabelCyrillicAsEnglishAfterEnglishLock() async throws {
        let store = AgentContextStore()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            // "nil" for the Cyrillic phrase simulates the proven physical
            // failure mode: NLLanguageRecognizer's own confidence fell
            // under threshold, so detection itself is genuinely uncertain
            // — the bug was in how that uncertainty got resolved, not in
            // pretending detection was confident here.
            transcriber: ScriptedContinuousTranscriber(finals: ["hello there", "Як мене звати"], autoFinish: false),
            translator: ScriptedLanguageTranslator(
                languageCodes: ["hello there": "en", "Як мене звати": nil],
                translation: "переклад"
            ),
            agentContextStore: store,
            defaults: freshDefaults()
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        // Only the English-locking turn is recorded — the Cyrillic phrase
        // must be correctly filtered as Ukrainian (the SAME gate
        // `ukrainianSpeechIsIgnored` proves), never silently processed
        // under the stale English lock.
        #expect(store.session.turns.count == 1)
        #expect(store.session.turns.first?.detectedLanguage == "en")
    }

    @Test("Auto: a previously-locked German session does not mislabel a clearly Cyrillic Ukrainian utterance as German")
    func autoDoesNotMislabelCyrillicAsGermanAfterGermanLock() async throws {
        let store = AgentContextStore()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: ["Guten Tag", "Як мене звати"], autoFinish: false),
            translator: ScriptedLanguageTranslator(
                languageCodes: ["Guten Tag": "de", "Як мене звати": nil],
                translation: "переклад"
            ),
            agentContextStore: store,
            defaults: freshDefaults()
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(store.session.turns.count == 1)
        #expect(store.session.turns.first?.detectedLanguage == "de")
    }

    @Test("Auto: ordinary English reuse after an English lock is unaffected by the Cyrillic-script check")
    func autoOrdinaryEnglishAfterEnglishLockUnchanged() async throws {
        let store = AgentContextStore()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: ["hello there", "How are you doing today"], autoFinish: false),
            translator: ScriptedLanguageTranslator(
                languageCodes: ["hello there": "en", "How are you doing today": "en"],
                translation: "переклад"
            ),
            agentContextStore: store,
            defaults: freshDefaults()
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(store.session.turns.map(\.detectedLanguage) == ["en", "en"])
    }

    @Test("Auto: ordinary Polish reuse after a Polish lock is unaffected by the Cyrillic-script check")
    func autoOrdinaryPolishAfterPolishLockUnchanged() async throws {
        let store = AgentContextStore()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: ["Dzień dobry", "Jak się masz dzisiaj"], autoFinish: false),
            translator: ScriptedLanguageTranslator(
                languageCodes: ["Dzień dobry": "pl", "Jak się masz dzisiaj": "pl"],
                translation: "переклад"
            ),
            agentContextStore: store,
            defaults: freshDefaults()
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(store.session.turns.map(\.detectedLanguage) == ["pl", "pl"])
    }

    /// `autoReusesLockForShortAmbiguousPhraseDespiteConflictingDetection`,
    /// `autoDoesNotOscillateWhenDetectionAgrees`, and
    /// `autoSwitchesOnStrongEvidence` above already prove, and continue to
    /// prove unmodified by this fix: short EN/DE/PL lock reuse despite
    /// conflicting weak detection, no oscillation on agreeing detection,
    /// and strong-evidence switching between primary languages.

    @Test("a new Live Translation session resets the Auto lock — a stale lock from a previous session never survives stop()/start()")
    func newSessionResetsAutoLock() async throws {
        let store = AgentContextStore()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: ["Guten Tag": "de", "okay": "en"], translation: "переклад"),
            agentContextStore: store,
            defaults: freshDefaults()
        )

        await service.start()
        await transcriber.emit("Guten Tag")
        try? await Task.sleep(for: Self.propagationDelay)
        #expect(store.session.turns.last?.detectedLanguage == "de")

        await service.stop()
        await service.start() // a new session — the Auto lock must reset

        // "okay" is short/ambiguous. If the German lock had survived,
        // it would be reused as "de"; a correctly reset lock runs
        // detection fresh instead and gets "en".
        await transcriber.emit("okay")
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(store.session.turns.last?.detectedLanguage == "en")
    }

    // MARK: - Single-tap "Ask Personal AI"
    //
    // Physical G2 audit: an explicit `single_tap` (parsed by the SDK,
    // unused anywhere in this app before this feature) arms exactly ONE
    // Personal AI turn — the answer-generation logic itself lives in
    // `PersonalAIContextEnrichingSuggestedReplyGenerator` (see
    // `PersonalAIAskAIDecoratorTests`); these prove the ENGINE's own
    // arm/consume/lifecycle mechanics: one-shot semantics, partial
    // immunity, and every disarm boundary.

    @Test("Ask AI: a single-tap arms the next finalized utterance for Personal AI")
    func singleTapArmsNextUtterance() async throws {
        let store = AgentContextStore()
        let spy = SpyGlassesTransport()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: [:]),
            agentContextStore: store,
            defaults: freshDefaults()
        )
        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        await spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: Self.propagationDelay)
        await transcriber.emit("Який мій пріоритет у проєкті Aurora?")
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(store.session.turns.last?.isAskPersonalAIQuery == true)
        #expect(store.session.turns.last?.originalText == "Який мій пріоритет у проєкті Aurora?")
    }

    @Test("Ask AI: a partial transcript does not consume the armed state — only the finalized utterance does")
    func partialDoesNotConsumeArmedState() async throws {
        let store = AgentContextStore()
        let spy = SpyGlassesTransport()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: [:]),
            agentContextStore: store,
            defaults: freshDefaults()
        )
        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)
        await spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: Self.propagationDelay)

        await transcriber.emitPartial("Який мій")
        try? await Task.sleep(for: Self.propagationDelay)
        await transcriber.emit("Який мій пріоритет у Aurora?")
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(store.session.turns.last?.isAskPersonalAIQuery == true)
    }

    @Test("Ask AI: exactly one finalized utterance consumes the armed state — the following ordinary utterance returns to normal Conversation routing")
    func consumesExactlyOnceThenReturnsToNormalConversation() async throws {
        let store = AgentContextStore()
        let spy = SpyGlassesTransport()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: ["hello there": "en"], translation: "переклад"),
            agentContextStore: store,
            defaults: freshDefaults()
        )
        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)
        await spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: Self.propagationDelay)

        await transcriber.emit("Який мій пріоритет у Aurora?")
        try? await Task.sleep(for: Self.propagationDelay)
        await transcriber.emit("hello there")
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(store.session.turns.count == 2)
        #expect(store.session.turns.first?.isAskPersonalAIQuery == true)
        // Back to ordinary Conversation routing — normal Auto-mode language
        // resolution runs again, unaffected by the Ask AI turn before it.
        #expect(store.session.turns.last?.isAskPersonalAIQuery == false)
        #expect(store.session.turns.last?.detectedLanguage == "en")
    }

    @Test("Ask AI: a single-tap does not trigger return-to-live — double-tap and page navigation remain independently functional")
    func singleTapDoesNotCollideWithDoubleTapOrSwipe() async throws {
        let spy = SpyGlassesTransport()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: ["first phrase": "en", "second phrase": "en"], translation: "переклад"),
            defaults: freshDefaults()
        )
        await service.start()
        await transcriber.emit("first phrase")
        await transcriber.emit("second phrase")
        try? await Task.sleep(for: .milliseconds(100))

        // Browse away from live via page navigation — proves swipe-driven
        // navigation still works exactly as before.
        await spy.simulateNavigation(.pageChanged(index: 3))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!service.followLive)

        // A single-tap (Ask AI arm) must not itself act as return-to-live.
        await spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!service.followLive, "single-tap must not trigger return-to-live")

        // double-tap still works, unaffected by single-tap handling existing.
        await spy.simulateNavigation(.returnToLiveRequested)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(service.followLive, "double-tap must still return to live")
    }

    @Test("Ask AI: a G2 disconnect clears an armed-but-unconsumed tap — a new session never inherits it")
    func disconnectClearsArmedState() async throws {
        let store = AgentContextStore()
        let transport = ControllableGlassesTransport(initialState: .connected)
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: transport,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: ["hello there": "en"], translation: "переклад"),
            agentContextStore: store,
            defaults: freshDefaults()
        )
        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)
        await transport.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: Self.propagationDelay)

        await transport.simulateConnectionChange(.disconnected)
        try? await Task.sleep(for: Self.propagationDelay)
        #expect(service.state == .idle)

        // A brand-new session must not inherit the stale arm — mirrors
        // `newSessionResetsAutoLock`'s exact pattern for `autoLockedLanguage`.
        await transport.simulateConnectionChange(.connected)
        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)
        await transcriber.emit("hello there")
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(store.session.turns.last?.isAskPersonalAIQuery == false)
    }

    @Test("Ask AI: stop()/start() clears an armed-but-unconsumed tap")
    func stopResetClearsArmedState() async throws {
        let store = AgentContextStore()
        let spy = SpyGlassesTransport()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: ["hello there": "en"], translation: "переклад"),
            agentContextStore: store,
            defaults: freshDefaults()
        )
        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)
        await spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: Self.propagationDelay)

        await service.stop()
        await service.start() // a new session — the arm must not survive

        await transcriber.emit("hello there")
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(store.session.turns.last?.isAskPersonalAIQuery == false)
    }

    @Test("Ask AI: with no tap at all, ordinary Conversation behavior is completely unchanged")
    func noTapMeansOrdinaryConversationUnchanged() async throws {
        let store = AgentContextStore()
        let spy = SpyGlassesTransport()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["hello there"]),
            translator: ScriptedLanguageTranslator(languageCodes: ["hello there": "en"], translation: "переклад"),
            agentContextStore: store,
            defaults: freshDefaults()
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        #expect(store.session.turns.last?.isAskPersonalAIQuery == false)
        #expect(store.session.turns.last?.detectedLanguage == "en")
    }

    // MARK: - Per-turn concurrency / "hangs on one phrase" regression guards

    /// The core regression guard for the actual reported bug: before the
    /// per-turn task split, `consume(_:)`'s loop awaited the ENTIRE
    /// pipeline (including translation) for one phrase before it could
    /// even read the next final transcript — a translation that never
    /// returns meant phrase B was never processed AT ALL, no matter how
    /// long the test waits. `translationTimeout` is set far longer than
    /// this test's own wait so it can't be timeout recovery masking the
    /// real fix: B must complete while A's translation task is still
    /// genuinely, unboundedly pending.
    @Test("translation A never returns — phrase B still processes independently, without waiting for A")
    func stuckTranslationDoesNotBlockLaterPhrase() async throws {
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["phrase A", "phrase B"], autoFinish: false),
            translator: HangingLanguageTranslator(
                languageCodes: ["phrase A": "en", "phrase B": "en"],
                hangingTexts: ["phrase A"],
                translation: "переклад"
            ),
            agentContextStore: store,
            translationTimeout: .seconds(3600) // effectively unbounded for this test's lifetime
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        // B completed and displayed even though A's translation task is
        // still (and will remain, for this test's duration) pending. A
        // itself is present in history as an early-appended draft (still
        // `ukrainianTranslation == nil` — the early-append design needed
        // for correct arrival-order history), but was never displayed.
        #expect(store.session.turns.map(\.originalText) == ["phrase A", "phrase B"])
        #expect(store.session.turns.first(where: { $0.originalText == "phrase A" })?.ukrainianTranslation == nil)
        #expect(await spy.displayedPageSets == [["phrase B\n\nUA: переклад"]])
    }

    /// Same guard, one stage later: replies A never return, but that must
    /// never delay or block phrase B's own translation/display — replies
    /// were already decoupled via their own `Task` before this milestone,
    /// but this proves it explicitly, with the new per-turn architecture.
    @Test("replies A never return — phrase B still processes independently, translation is never blocked by stuck reply generation")
    func stuckReplyGenerationDoesNotBlockLaterPhrase() async throws {
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let generator = GatedSuggestedReplyGenerator() // "phrase A" is never release()d
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["phrase A", "phrase B"], autoFinish: false),
            translator: ScriptedLanguageTranslator(
                languageCodes: ["phrase A": "en", "phrase B": "en"],
                translation: "переклад"
            ),
            agentContextStore: store,
            replyGenerator: generator,
            repliesTimeout: .seconds(3600) // effectively unbounded for this test's lifetime
        )

        await service.start()
        try? await Task.sleep(for: Self.propagationDelay)

        // Both phrases translated and displayed normally; A's reply
        // generation is still (and will remain) pending the whole time.
        #expect(store.session.turns.map(\.originalText) == ["phrase A", "phrase B"])
        #expect(await spy.displayedPageSets.count == 2)
    }

    @Test("a translation that times out cleans up after itself — no turn left behind, session stays alive, later phrases still work")
    func translationTimeoutCleansUpCleanly() async throws {
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["phrase A", "phrase B"], autoFinish: false),
            translator: HangingLanguageTranslator(
                languageCodes: ["phrase A": "en", "phrase B": "en"],
                hangingTexts: ["phrase A"],
                translation: "переклад"
            ),
            agentContextStore: store,
            translationTimeout: .milliseconds(50)
        )

        await service.start()
        try? await Task.sleep(for: .milliseconds(300))

        // A timed out: no lingering draft turn, nothing displayed for it.
        // B: entirely normal.
        #expect(store.session.turns.map(\.originalText) == ["phrase B"])
        #expect(await spy.displayedPageSets == [["phrase B\n\nUA: переклад"]])
        #expect(service.state == .listening)
    }

    @Test("suggested-reply generation that times out cleans up after itself — no replies shown, translation for that turn is unaffected")
    func repliesTimeoutCleansUpCleanly() async throws {
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let generator = GatedSuggestedReplyGenerator(repliesByOriginalText: [
            "phrase A": [SuggestedReply(originalLanguageText: "A-reply", ukrainianText: "А-відповідь", ordering: 0)],
        ]) // never release()d — the generator call itself never returns
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["phrase A"], autoFinish: false),
            translator: ScriptedLanguageTranslator(languageCodes: ["phrase A": "en"], translation: "переклад"),
            agentContextStore: store,
            replyGenerator: generator,
            repliesTimeout: .milliseconds(50)
        )

        await service.start()
        try? await Task.sleep(for: .milliseconds(300))

        // Translation displayed normally; replies never arrived (timed
        // out), so no second display call and no replies recorded.
        #expect(await spy.displayedPageSets == [["phrase A\n\nUA: переклад"]])
        #expect(store.session.turns.first?.suggestedReplies.isEmpty == true)
        #expect(service.state == .listening)
    }

    /// Direct regression guard for the sequence-based staleness fix,
    /// exercised at the *translation* level (existing tests already cover
    /// this for replies) — phrase A is spoken first but its translation
    /// is deliberately slower than phrase B's, so B displays first; when
    /// A's translation finally resolves, it must never overwrite B's
    /// already-shown, newer content. Before this fix, the staleness check
    /// compared against "has a newer turn been *spoken*" rather than "has
    /// a newer turn already *displayed*" — which could suppress a turn's
    /// translation entirely even when nothing newer had displayed yet;
    /// this test's shape (A slower, B faster) is exactly the case that
    /// requires the corrected "newest-displayed-wins" comparison to get
    /// right in both directions.
    @Test("phrase A's slower translation, arriving after phrase B's faster one already displayed, never overwrites B on G2")
    func slowerOlderTranslationNeverOverwritesFasterNewerOne() async throws {
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let translator = DelayedLanguageTranslator(
            languageCodes: ["phrase A": "en", "phrase B": "en"],
            delays: ["phrase A": .milliseconds(120)],
            translations: ["phrase A": "А-переклад", "phrase B": "Б-переклад"]
        )
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["phrase A", "phrase B"], autoFinish: false),
            translator: translator,
            agentContextStore: store
        )

        await service.start()
        try? await Task.sleep(for: .milliseconds(220))

        // B displayed (it was faster); A's later-arriving translation was
        // correctly discarded from display — but both turns still exist
        // in history (a log, not "latest wins").
        let displayed = await spy.displayedPageSets
        #expect(displayed.contains(["phrase B\n\nUA: Б-переклад"]))
        #expect(!displayed.contains(["phrase A\n\nUA: А-переклад"]))
        #expect(store.session.turns.map(\.originalText).sorted() == ["phrase A", "phrase B"])
    }

    // MARK: - Streaming translation (major performance pass)

    /// The core streaming behavior: a partial transcript, on its own,
    /// produces a provisional translation and updates G2 in place — no
    /// need to wait for a final. `ScriptedContinuousTranscriber` (no
    /// partials) can't express this; `ManualContinuousTranscriber
    /// .emitPartial(_:)` can.
    @Test("a partial transcript triggers a provisional translation and updates G2 in place")
    func partialTranscriptTriggersProvisionalTranslation() async throws {
        let spy = SpyGlassesTransport()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: ["Where are": "en"], translation: "Куди ви"),
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.en)

        await service.start()
        await transcriber.emitPartial("Where are")
        // Past AdaptiveStreamingTranslationBuffer's 350ms stability
        // window (plus tick granularity/translate/display overhead) —
        // no punctuation here, so stability (a pause) is what fires it.
        try? await Task.sleep(for: .milliseconds(600))

        #expect(service.currentPartialTranscript == "Where are")
        #expect(service.currentPartialTranslation == "Куди ви")
        #expect(await spy.displayedPageSets == [["Where are\n\nUA: Куди ви"]])
    }

    /// A second, later partial for the same utterance supersedes the
    /// first before its debounce ever fires — only the newest partial's
    /// translation is ever requested, matching "only newest partial
    /// matters, never queue dozens of old requests."
    @Test("a newer partial supersedes an older one before its debounce fires — only the latest text is ever translated/displayed")
    func newerPartialSupersedesOlderBeforeDebounce() async throws {
        let spy = SpyGlassesTransport()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(
                languageCodes: ["Where": "en", "Where are you going": "en"],
                translation: "Куди ви йдете?"
            ),
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.en)

        await service.start()
        await transcriber.emitPartial("Where")
        try? await Task.sleep(for: .milliseconds(40)) // well under the 350ms stability window
        await transcriber.emitPartial("Where are you going")
        try? await Task.sleep(for: .milliseconds(600)) // past the 350ms stability window from here

        #expect(service.currentPartialTranscript == "Where are you going")
        let displayed = await spy.displayedPageSets
        // Exactly one display call — "Where" never got far enough to
        // translate or display anything at all.
        #expect(displayed.count == 1)
        #expect(displayed == [["Where are you going\n\nUA: Куди ви йдете?"]])
    }

    /// The harder case: "Where"'s chunk becomes ready and its (very slow)
    /// translation call is genuinely in flight when "Where are you going"
    /// arrives — its own (fast, undelayed) translation settles first.
    /// "Where"'s stale response, whenever it eventually resolves, must
    /// never overwrite what's already on screen. "Where"'s artificial
    /// delay (1200ms) is deliberately much longer than the ~450ms it
    /// takes "Where are you going" to become ready and resolve, so the
    /// two results are never a close enough race to make this test flaky
    /// — the point is proving correctness with a comfortable margin, not
    /// finding the exact timing boundary.
    @Test("a stale, slower partial translation response can never overwrite a newer, faster-settling partial's result")
    func stalePartialTranslationNeverOverwritesNewer() async throws {
        let spy = SpyGlassesTransport()
        let transcriber = ManualContinuousTranscriber()
        let translator = DelayedLanguageTranslator(
            languageCodes: ["Where": "en", "Where are you going": "en"],
            delays: ["Where": .milliseconds(1200)],
            translations: ["Where": "Де", "Where are you going": "Куди ви йдете?"]
        )
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: translator,
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.en)

        await service.start()
        await transcriber.emitPartial("Where")
        // Past the 350ms stability window (plus tick granularity) —
        // "Where"'s slow (1200ms) translate call is now genuinely in
        // flight, not merely scheduled or still buffered.
        try? await Task.sleep(for: .milliseconds(500))
        await transcriber.emitPartial("Where are you going")
        // Long enough for "Where are you going" to become ready, translate
        // (instantly — no delay scripted for it) and display, AND for
        // "Where"'s full 1200ms delay (started around the 500ms mark) to
        // have elapsed too — proving its stale result never landed.
        try? await Task.sleep(for: .milliseconds(1400))

        #expect(service.currentPartialTranscript == "Where are you going")
        #expect(service.currentPartialTranslation == "Куди ви йдете?")
        let displayed = await spy.displayedPageSets
        #expect(!displayed.contains { pages in pages.contains { $0.contains("Де") } })
        #expect(displayed.last == ["Where are you going\n\nUA: Куди ви йдете?"])
    }

    /// Once the utterance's final arrives, it supersedes ALL provisional
    /// (partial) state — the authoritative final translation is what
    /// remains, and the streaming state is cleared for the next
    /// utterance.
    @Test("the final translation supersedes provisional partial state and clears it for the next utterance")
    func finalTranslationSupersedesProvisionalState() async throws {
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(
                languageCodes: ["Where are": "en", "Where are you going": "en"],
                translation: "Куди ви йдете?"
            ),
            agentContextStore: store,
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.en)

        await service.start()
        await transcriber.emitPartial("Where are")
        try? await Task.sleep(for: .milliseconds(250))
        #expect(service.currentPartialTranscript != nil)

        await transcriber.emit("Where are you going")
        try? await Task.sleep(for: .milliseconds(100))

        #expect(service.currentPartialTranscript == nil)
        #expect(service.currentPartialTranslation == nil)
        #expect(service.finalTranscript == "Where are you going")
        #expect(service.finalTranslation == "Куди ви йдете?")
        #expect(store.session.turns.map(\.originalText) == ["Where are you going"])
    }

    /// The explicit "no ConversationTurn history for every partial"
    /// requirement — several partials for one utterance must never
    /// accumulate into `agentContextStore.session.turns`; only the final
    /// does, and exactly once.
    @Test("partials never create ConversationTurn history entries — only the final does, exactly once")
    func partialsNeverCreateHistoryEntries() async throws {
        let store = AgentContextStore()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(
                languageCodes: ["W": "en", "Wh": "en", "Whe": "en", "Where are you going": "en"],
                translation: "Куди ви йдете?"
            ),
            agentContextStore: store,
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.en)

        await service.start()
        await transcriber.emitPartial("W")
        await transcriber.emitPartial("Wh")
        await transcriber.emitPartial("Whe")
        try? await Task.sleep(for: .milliseconds(250))
        #expect(store.session.turns.isEmpty) // still nothing — all partials so far

        await transcriber.emit("Where are you going")
        try? await Task.sleep(for: .milliseconds(100))

        #expect(store.session.turns.count == 1)
        #expect(store.session.turns.first?.originalText == "Where are you going")
    }

    /// The Glasses Chat side of the same requirement: partials must never
    /// reach Chat persistence at all — only the final's own append call
    /// does, exactly once.
    @Test("partials are never persisted to Glasses Chat — only the final turn is, exactly once")
    func partialsNeverReachGlassesChat() async throws {
        let store = freshGlassesChatStore()
        let provider = GlassesChatProvider(localStore: store, defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(
                languageCodes: ["Where are": "en", "Where are you going": "en"],
                translation: "Куди ви йдете?"
            ),
            glassesChatProvider: provider,
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.en)

        await service.start()
        await transcriber.emitPartial("Where are")
        try? await Task.sleep(for: .milliseconds(250))
        let chat = try await provider.findOrCreateGlassesChat()
        #expect(await store.fetchMessages(chatID: chat.id).isEmpty) // partial alone: nothing persisted yet

        await transcriber.emit("Where are you going")
        try? await Task.sleep(for: .milliseconds(100))

        let appended = await store.fetchMessages(chatID: chat.id)
        #expect(appended.count == 1)
        #expect(appended.first?.content.contains("Where are you going") == true)
    }

    /// Reply generation for an OLDER, already-finalized turn must never
    /// delay or block a NEWER utterance's streaming partial translation
    /// — translation has absolute priority over replies (Section C).
    @Test("suggested-reply generation for an older turn never blocks or delays a newer utterance's streaming partial translation")
    func repliesForOlderTurnNeverBlockNewerPartial() async throws {
        let spy = SpyGlassesTransport()
        let generator = GatedSuggestedReplyGenerator() // never released — replies for "Guten Tag" hang forever
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(
                languageCodes: ["Guten Tag": "de", "Wie geht": "de"],
                translation: "переклад"
            ),
            replyGenerator: generator,
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.de)

        await service.start()
        await transcriber.emit("Guten Tag")
        try? await Task.sleep(for: .milliseconds(60))
        #expect(await spy.displayedPageSets.count == 1) // translated; replies still gated/pending forever

        // A brand-new utterance's partial must still stream normally.
        await transcriber.emitPartial("Wie geht")
        try? await Task.sleep(for: .milliseconds(600))

        #expect(service.currentPartialTranscript == "Wie geht")
        #expect(service.currentPartialTranslation == "переклад")
        #expect(await spy.displayedPageSets.count == 2)
    }

    // MARK: - Adaptive phrase streaming (word-by-word regression guards)

    /// End-to-end regression guard for the physically-reported bug: a
    /// long sentence spoken continuously, word by word, must NOT produce
    /// one translation request per word — `AdaptiveStreamingTranslationBufferTests`
    /// covers the pure buffer logic in isolation; this proves the same
    /// holds once it's wired into the real `AIConversationEngine`
    /// pipeline (language resolution, translate call dispatch, display).
    @Test("a long sentence spoken as many rapid partials does not translate every fragment — far fewer, semantically fuller requests")
    func rapidWordByWordPartialsDoNotEachTranslate() async throws {
        let recorder = RecordingLanguageTranslator(translation: "переклад")
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: transcriber,
            translator: recorder,
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.en)
        await service.start()

        let words = ["How", "are", "you", "going", "to", "get", "there", "tomorrow"]
        var accumulated = ""
        for word in words {
            accumulated += (accumulated.isEmpty ? "" : " ") + word
            await transcriber.emitPartial(accumulated)
            try? await Task.sleep(for: .milliseconds(80)) // fast continuous speech — well under the 350ms stability window
        }
        // Let the final accumulated (unpunctuated) text settle via the
        // stability window now that the "speaker" has stopped.
        try? await Task.sleep(for: .milliseconds(600))

        let translateCalls = await recorder.translateCalls
        // Nowhere near "one request per word" (8 words) — realistically
        // just the one final stable chunk once the rapid growth stops.
        #expect(translateCalls.count <= 2)
        #expect(translateCalls.last?.text == "How are you going to get there tomorrow")
    }

    /// A long, continuous, never-pausing run of speech must still update
    /// periodically (the max-latency budget), never silently falling
    /// behind and never queuing up translation requests — at most one
    /// streaming request is ever outstanding at a time.
    @Test("continuous fast speech with no pauses produces a small, bounded number of chunk translations, not an unbounded queue")
    func continuousFastSpeechNeverQueuesUnboundedRequests() async throws {
        let recorder = RecordingLanguageTranslator(translation: "переклад")
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: transcriber,
            translator: recorder,
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.en)
        await service.start()

        var accumulated = ""
        // 30 words, 80ms apart — 2.4 seconds of continuous fast speech,
        // never pausing long enough to trigger stability on its own.
        for index in 1...30 {
            accumulated += (accumulated.isEmpty ? "" : " ") + "word\(index)"
            await transcriber.emitPartial(accumulated)
            try? await Task.sleep(for: .milliseconds(80))
        }
        try? await Task.sleep(for: .milliseconds(600)) // let the final chunk settle

        let translateCalls = await recorder.translateCalls
        // ~2.4s of speech / ~0.9s max-latency budget ≈ 3-4 periodic
        // chunks, plus the final settle — nowhere near 30 (one per word).
        #expect(translateCalls.count >= 2)
        #expect(translateCalls.count <= 6)
    }

    /// Suggested replies must be generated from the FINAL, authoritative
    /// turn's full semantic content — never from a tiny streaming
    /// fragment. Proven by checking exactly what text the reply
    /// generator actually received.
    @Test("suggested replies are generated from the final semantic turn, never from a partial fragment")
    func repliesUseFinalSemanticContentNotPartialFragments() async throws {
        let generator = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "Sure", ukrainianText: "Так", ordering: 0),
        ])
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(
                languageCodes: ["How": "en", "How are you going to get there tomorrow": "en"],
                translation: "переклад"
            ),
            replyGenerator: generator,
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.en)
        await service.start()

        // A partial fragment streams first...
        await transcriber.emitPartial("How")
        try? await Task.sleep(for: .milliseconds(500))
        // ...then the full final arrives.
        await transcriber.emit("How are you going to get there tomorrow")
        try? await Task.sleep(for: .milliseconds(100))

        let calls = await generator.calls
        #expect(calls.count == 1)
        #expect(calls.first?.turn.originalText == "How are you going to get there tomorrow")
    }

    // MARK: - Explicit language-selection state bug ("select a language" repeating loop)

    /// Physical bug: selecting EN/DE/PL never actually reached the real
    /// on-device `TranslationSession` (only `RootView`'s own doc comment
    /// and `AIConversationEngine.resolvedSourceLanguageCode`'s doc
    /// comment tell that full story — this file can't touch the real
    /// `TranslationSession` at all). What IS fully unit-testable, and
    /// what these tests pin down: `sourceLanguageMode` and
    /// `resolvedSourceLanguageCode` update synchronously, immediately,
    /// the instant `setSourceLanguageMode(_:)` is called — no delay, no
    /// restart, no async gap where a stale value could leak through.
    @Test("selecting EN updates the active service's mode and resolved language immediately")
    func selectingEnglishUpdatesImmediately() {
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: []),
            translator: ScriptedLanguageTranslator(languageCodes: [:]),
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.en)
        #expect(service.sourceLanguageMode == .en)
        #expect(service.resolvedSourceLanguageCode == "en")
    }

    @Test("selecting DE updates the active service's mode and resolved language immediately")
    func selectingGermanUpdatesImmediately() {
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: []),
            translator: ScriptedLanguageTranslator(languageCodes: [:]),
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.de)
        #expect(service.sourceLanguageMode == .de)
        #expect(service.resolvedSourceLanguageCode == "de")
    }

    @Test("selecting PL updates the active service's mode and resolved language immediately")
    func selectingPolishUpdatesImmediately() {
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: []),
            translator: ScriptedLanguageTranslator(languageCodes: [:]),
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.pl)
        #expect(service.sourceLanguageMode == .pl)
        #expect(service.resolvedSourceLanguageCode == "pl")
    }

    @Test(
        "explicit mode's PARTIAL translation never invokes language detection, for every explicit language",
        arguments: [SourceLanguageMode.en, .de, .pl]
    )
    func explicitPartialNeverInvokesDetection(mode: SourceLanguageMode) async throws {
        let recorder = RecordingLanguageTranslator(translation: "переклад")
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: transcriber,
            translator: recorder,
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(mode)

        await service.start()
        await transcriber.emitPartial("some phrase")
        try? await Task.sleep(for: .milliseconds(600))

        #expect(await recorder.detectionCallCount == 0)
        let translateCalls = await recorder.translateCalls
        #expect(translateCalls.count == 1)
        #expect(translateCalls.first?.languageCode == mode.explicitLanguageCode)
    }

    @Test(
        "explicit mode's FINAL translation never invokes language detection, for every explicit language",
        arguments: [SourceLanguageMode.en, .de, .pl]
    )
    func explicitFinalNeverInvokesDetection(mode: SourceLanguageMode) async throws {
        let recorder = RecordingLanguageTranslator(translation: "переклад")
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: ["some phrase"]),
            translator: recorder,
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(mode)

        await service.start()
        try? await Task.sleep(for: .milliseconds(100))

        #expect(await recorder.detectionCallCount == 0)
        let translateCalls = await recorder.translateCalls
        #expect(translateCalls.count == 1)
        #expect(translateCalls.first?.languageCode == mode.explicitLanguageCode)
    }

    /// The literal "a detection failure must not be capable of producing
    /// a language-selection-required state while explicit mode is
    /// active" requirement: `RecordingLanguageTranslator`'s default
    /// `detectionResult: nil` simulates TOTAL, permanent detection
    /// failure — the worst case Apple's own on-device detector could ever
    /// produce. Explicit mode must still translate and display normally,
    /// completely unaffected, because it never asks the detector
    /// anything in the first place.
    @Test("total detection failure cannot block or degrade explicit-mode translation — detection is never consulted")
    func detectionFailureCannotAffectExplicitMode() async throws {
        let recorder = RecordingLanguageTranslator(translation: "переклад") // detectionResult defaults to nil
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["some phrase"], autoFinish: false),
            translator: recorder,
            agentContextStore: store,
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.en)

        await service.start()
        try? await Task.sleep(for: .milliseconds(100))

        #expect(await recorder.detectionCallCount == 0)
        #expect(store.session.turns.map(\.originalText) == ["some phrase"])
        #expect(await spy.displayedPageSets == [["some phrase\n\nUA: переклад"]])
        #expect(service.state == .listening)
    }

    @Test("switching Auto → EN while the session is already running affects the very next partial immediately")
    func switchingAutoToExplicitAffectsNextPartialImmediately() async throws {
        let recorder = RecordingLanguageTranslator(translation: "переклад")
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: transcriber,
            translator: recorder,
            defaults: freshDefaults()
        )
        #expect(service.sourceLanguageMode == .auto)

        await service.start()
        service.setSourceLanguageMode(.en)
        await transcriber.emitPartial("some phrase")
        try? await Task.sleep(for: .milliseconds(600))

        #expect(await recorder.detectionCallCount == 0)
        let translateCalls = await recorder.translateCalls
        #expect(translateCalls.first?.languageCode == "en")
    }

    @Test("switching EN → DE mid-session affects the very next partial immediately — no restart needed")
    func switchingExplicitLanguagesAffectsNextPartialImmediately() async throws {
        let recorder = RecordingLanguageTranslator(translation: "переклад")
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: transcriber,
            translator: recorder,
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.en)
        await service.start()

        await transcriber.emitPartial("first phrase")
        try? await Task.sleep(for: .milliseconds(600))
        #expect(await recorder.translateCalls.last?.languageCode == "en")

        // Switch mid-session — no stop()/start() anywhere in this test.
        service.setSourceLanguageMode(.de)
        await transcriber.emit("first phrase") // finalize so the next utterance starts clean
        try? await Task.sleep(for: .milliseconds(60))

        await transcriber.emitPartial("second phrase")
        try? await Task.sleep(for: .milliseconds(600))

        #expect(await recorder.translateCalls.last?.languageCode == "de")
        #expect(await recorder.detectionCallCount == 0)
    }

    @Test("an explicit selection survives multiple consecutive turns — every one resolves to the same language")
    func explicitSelectionSurvivesMultipleTurns() async throws {
        let recorder = RecordingLanguageTranslator(translation: "переклад")
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: ["one", "two", "three"], autoFinish: false),
            translator: recorder,
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.de)

        await service.start()
        try? await Task.sleep(for: .milliseconds(150))

        #expect(await recorder.detectionCallCount == 0)
        let languages = await recorder.translateCalls.map(\.languageCode)
        #expect(languages == ["de", "de", "de"])
        #expect(service.sourceLanguageMode == .de)
    }

    @Test("an explicit selection survives suggested replies being generated and displayed")
    func explicitSelectionSurvivesReplies() async throws {
        let recorder = RecordingLanguageTranslator(translation: "переклад")
        let generator = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "Sure", ukrainianText: "Так", ordering: 0),
        ])
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: ["Guten Tag"]),
            translator: recorder,
            replyGenerator: generator,
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.de)

        await service.start()
        try? await Task.sleep(for: .milliseconds(100)) // translation + replies both settle

        #expect(service.sourceLanguageMode == .de)
        #expect(service.resolvedSourceLanguageCode == "de")
        #expect(await recorder.detectionCallCount == 0)
    }

    @Test("an explicit selection survives the streaming partial-to-final transition for the same utterance")
    func explicitSelectionSurvivesPartialToFinalTransition() async throws {
        let recorder = RecordingLanguageTranslator(translation: "переклад")
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: transcriber,
            translator: recorder,
            defaults: freshDefaults()
        )
        service.setSourceLanguageMode(.pl)
        await service.start()

        await transcriber.emitPartial("Gdzie")
        try? await Task.sleep(for: .milliseconds(600))
        await transcriber.emit("Gdzie jesteś")
        try? await Task.sleep(for: .milliseconds(100))

        #expect(await recorder.detectionCallCount == 0)
        let languages = await recorder.translateCalls.map(\.languageCode)
        #expect(languages.count == 2) // the partial's chunk, then the final
        #expect(languages.allSatisfy { $0 == "pl" })
        #expect(service.finalTranscript == "Gdzie jesteś")
    }

    /// Auto mode's own detection failure (an undetectable phrase — no
    /// entry in `languageCodes`, matching `LanguageTranslating`'s
    /// "uncertain ⇒ nil" contract) must never loop, block, or interrupt
    /// listening — it just drops that one phrase and keeps going.
    @Test("repeated Auto-mode detection failures never block listening or create any kind of prompt loop")
    func autoDetectionFailureNeverLoops() async throws {
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(
                finals: ["mmm", "uhh", "hmm"], // none present in languageCodes below — all undetectable
                autoFinish: false
            ),
            translator: ScriptedLanguageTranslator(languageCodes: [:]),
            defaults: freshDefaults()
        )

        await service.start()
        try? await Task.sleep(for: .milliseconds(150))

        // Nothing was ever detectable, but the session is still healthy,
        // still listening, and never entered any error state.
        #expect(service.state == .listening)
    }

    /// The literal end-to-end recovery scenario: Auto fails to detect,
    /// the user picks EN (exactly what the "select a language" surface
    /// is for), and the NEXT phrase must translate correctly without
    /// stopping/restarting Live Translation at all.
    @Test("after an Auto detection failure, selecting EN lets the next phrase translate without restarting the session")
    func autoFailureThenExplicitSelectionRecoversWithoutRestart() async throws {
        let recorder = RecordingLanguageTranslator(detectionResult: nil, translation: "переклад")
        let transcriber = ManualContinuousTranscriber()
        let store = AgentContextStore()
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: transcriber,
            translator: recorder,
            agentContextStore: store,
            defaults: freshDefaults()
        )

        await service.start()
        await transcriber.emit("undetectable phrase")
        try? await Task.sleep(for: .milliseconds(60))
        #expect(store.session.turns.isEmpty) // Auto couldn't determine a language — dropped, not stuck

        // No stop()/start() here — the exact "must not require restarting
        // Live Translation" requirement.
        service.setSourceLanguageMode(.en)
        await transcriber.emit("now it works")
        try? await Task.sleep(for: .milliseconds(60))

        #expect(store.session.turns.map(\.originalText) == ["now it works"])
        #expect(await recorder.translateCalls.last?.languageCode == "en")
        #expect(service.state == .listening)
    }

    // MARK: - Conversation Mode: follow-live / manual G2 navigation

    @Test("a new session always starts with followLive true")
    func sessionStartsFollowingLive() async throws {
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: []),
            translator: ScriptedLanguageTranslator(languageCodes: [:]),
            defaults: freshDefaults()
        )
        await service.start()
        #expect(service.followLive)
    }

    @Test("navigating G2 to a non-live page (index > 0) disables followLive")
    func navigatingAwayDisablesFollowLive() async throws {
        let spy = SpyGlassesTransport()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: ["first phrase": "en", "second phrase": "en"], translation: "переклад"),
            defaults: freshDefaults()
        )
        await service.start()
        // Classification is now semantic, derived from
        // `agentContextStore.session` — it needs an actual live turn
        // (and, to land on a genuine HISTORY target rather than a
        // no-op, a turn before it) to have anything to classify a
        // non-zero index against, matching what real hardware would
        // require too (nothing to swipe to otherwise).
        await transcriber.emit("first phrase")
        await transcriber.emit("second phrase")
        try? await Task.sleep(for: .milliseconds(100))

        await spy.simulateNavigation(.pageChanged(index: 1))
        try? await Task.sleep(for: .milliseconds(100))

        #expect(!service.followLive)
    }

    @Test("returning to page 0 re-enables followLive")
    func returningToPageZeroReenablesFollowLive() async throws {
        let spy = SpyGlassesTransport()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: ["first phrase": "en", "second phrase": "en"], translation: "переклад"),
            defaults: freshDefaults()
        )
        await service.start()
        await transcriber.emit("first phrase")
        await transcriber.emit("second phrase")
        try? await Task.sleep(for: .milliseconds(100))

        await spy.simulateNavigation(.pageChanged(index: 1))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!service.followLive)

        await spy.simulateNavigation(.pageChanged(index: 0))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(service.followLive)
    }

    @Test("a double-tap (returnToLiveRequested) re-enables followLive even from a deep page")
    func doubleTapReenablesFollowLive() async throws {
        let spy = SpyGlassesTransport()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: ["first phrase": "en", "second phrase": "en"], translation: "переклад"),
            defaults: freshDefaults()
        )
        await service.start()
        await transcriber.emit("first phrase")
        await transcriber.emit("second phrase")
        try? await Task.sleep(for: .milliseconds(100))

        await spy.simulateNavigation(.pageChanged(index: 3))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!service.followLive)

        await spy.simulateNavigation(.returnToLiveRequested)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(service.followLive)
    }

    /// The core Conversation Mode guarantee for DELIBERATE history
    /// browsing: navigating onto the trailing look-back page (the
    /// previous turn's context) must never stop listening or
    /// translating — new turns keep arriving and keep being recorded in
    /// history — they just aren't pushed to G2's display while the user
    /// is deliberately reading something else. Contrast with
    /// `newSpeechDuringReplyBrowsingReturnsToLive` below: THIS is
    /// `.browsingHistory`, which new speech must NOT override.
    @Test("browsing HISTORY (the trailing look-back page): new speech still translates and persists, but G2's display is not overwritten")
    func newTurnsStillProcessWhileBrowsingHistory() async throws {
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(
                languageCodes: ["first phrase": "en", "second phrase": "en", "third phrase": "en"],
                translation: "переклад"
            ),
            agentContextStore: store,
            defaults: freshDefaults()
        )
        await service.start()
        await transcriber.emit("first phrase")
        try? await Task.sleep(for: .milliseconds(30))
        // The second turn's own display includes one page of look-back
        // context for the first turn — page 1 of THIS page set is the
        // genuine trailing HISTORY page, not a reply page.
        await transcriber.emit("second phrase")
        try? await Task.sleep(for: .milliseconds(30))
        #expect(service.followLive)

        await spy.simulateNavigation(.pageChanged(index: 1))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(!service.followLive)
        // Semantic, not positional: browsing history is anchored to the
        // FIRST turn's own identity, not "whatever page 1 happened to
        // be" — see `DisplayMode`'s own doc comment.
        guard case .browsingHistory(let anchorTurnID) = service.displayMode else {
            Issue.record("expected .browsingHistory, got \(service.displayMode)")
            return
        }
        #expect(anchorTurnID == store.session.turns.first(where: { $0.originalText == "first phrase" })?.id)
        let displayCountWhileAway = await spy.displayedPageSets.count

        // A third turn arrives while the user is deliberately browsing
        // history — must still translate and persist...
        await transcriber.emit("third phrase")
        try? await Task.sleep(for: .milliseconds(30))

        #expect(store.session.turns.map(\.originalText) == ["first phrase", "second phrase", "third phrase"])
        #expect(store.session.turns.last?.ukrainianTranslation == "переклад")
        // ...but G2's display, which the user deliberately navigated to
        // review, must not have been touched — unlike reply browsing.
        #expect(await spy.displayedPageSets.count == displayCountWhileAway)
        guard case .browsingHistory(let anchorTurnIDAfter) = service.displayMode else {
            Issue.record("expected .browsingHistory to persist, got \(service.displayMode)")
            return
        }
        #expect(anchorTurnIDAfter == anchorTurnID)
    }

    /// The core Conversation Mode guarantee for reply browsing: unlike
    /// deliberate history browsing above, reply pages are temporary,
    /// assistive UI for the turn that just finished — new speech must
    /// IMMEDIATELY reclaim the live display, with no double-tap required.
    @Test("browsing REPLY pages: new speech automatically reclaims the live display — no double-tap required")
    func newSpeechDuringReplyBrowsingReturnsToLive() async throws {
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let transcriber = ManualContinuousTranscriber()
        let generator = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "Sure", ukrainianText: "Так", ordering: 0),
            SuggestedReply(originalLanguageText: "No thanks", ukrainianText: "Ні, дякую", ordering: 1),
        ])
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(
                languageCodes: ["first phrase": "en", "second phrase": "en"],
                translation: "переклад"
            ),
            agentContextStore: store,
            replyGenerator: generator,
            defaults: freshDefaults()
        )
        await service.start()
        await transcriber.emit("first phrase")
        // Let both the translation and the two-reply generation settle
        // — TWO reply pages means page 1 is a genuine reply page,
        // distinct from page 0 (a single reply stays on page 0 alongside
        // the header — see `GlassesPresentationLayer.pages(for:)`).
        try? await Task.sleep(for: .milliseconds(80))
        #expect(store.session.turns.first?.suggestedReplies.count == 2)

        // Swipe onto reply page 1 — still part of turn 1's own page set,
        // not history (there's no previous turn yet). Page 0 already
        // shows `suggestedReplies[0]` merged with the live header (see
        // `GlassesPresentationLayer.pages(for:)`); page 1 is the first
        // page distinctly showing `suggestedReplies[1]`.
        await spy.simulateNavigation(.pageChanged(index: 1))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(!service.followLive)
        // Semantic, not positional: this is turn 1's own reply index 1,
        // not "whatever page 1 happened to be" — see `DisplayMode`'s own
        // doc comment.
        guard case .browsingReplies(let turnID, let replyIndex) = service.displayMode else {
            Issue.record("expected .browsingReplies, got \(service.displayMode)")
            return
        }
        #expect(turnID == store.session.turns.first?.id)
        #expect(replyIndex == 1)
        let displayCountWhileBrowsingReplies = await spy.displayedPageSets.count

        // New speech starts — must IMMEDIATELY reclaim the live display.
        await transcriber.emit("second phrase")
        try? await Task.sleep(for: .milliseconds(30))

        #expect(service.displayMode == .followLive)
        #expect(store.session.turns.map(\.originalText) == ["first phrase", "second phrase"])
        // The second turn's own translation WAS pushed to G2 — display
        // count grew, unlike the history-browsing case above.
        let finalCount = await spy.displayedPageSets.count
        #expect(finalCount > displayCountWhileBrowsingReplies)
        #expect(await spy.displayedPageSets.last?.first?.contains("second phrase") == true)
    }

    @Test("returning to live redisplays the freshest available content")
    func returningToLiveRedisplaysFreshContent() async throws {
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: ["hello there": "en"], translation: "привіт"),
            agentContextStore: store,
            defaults: freshDefaults()
        )
        await service.start()
        await transcriber.emit("hello there")
        try? await Task.sleep(for: .milliseconds(60))
        let countAfterFirstTurn = await spy.displayedPageSets.count

        await spy.simulateNavigation(.pageChanged(index: 1))
        try? await Task.sleep(for: .milliseconds(30))

        await spy.simulateNavigation(.returnToLiveRequested)
        try? await Task.sleep(for: .milliseconds(30))

        // Returning to live triggers a fresh redisplay, even with no new
        // turn having arrived — this is the "catch up" behavior.
        let finalCount = await spy.displayedPageSets.count
        #expect(finalCount > countAfterFirstTurn)
        #expect(await spy.displayedPageSets.last == ["hello there\n\nUA: привіт"])
    }

    // MARK: - Conversation Mode: audio source selection

    @Test("audio source defaults to G2 mic")
    func audioSourceDefaultsToG2Mic() {
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: []),
            translator: ScriptedLanguageTranslator(languageCodes: [:]),
            defaults: freshDefaults()
        )
        #expect(service.audioSource == .g2Mic)
    }

    @Test("starting a session applies the persisted audio source preference before enabling the mic")
    func startAppliesAudioSourcePreference() async throws {
        let spy = SpyGlassesTransport()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: []),
            translator: ScriptedLanguageTranslator(languageCodes: [:]),
            defaults: freshDefaults()
        )
        service.setAudioSource(.phoneMic)

        await service.start()

        #expect(await spy.audioSourceCalls.last == .phoneMic)
    }

    @Test("switching audio source mid-session propagates immediately, no restart required")
    func switchingAudioSourceMidSessionPropagatesImmediately() async throws {
        let spy = SpyGlassesTransport()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: []),
            translator: ScriptedLanguageTranslator(languageCodes: [:]),
            defaults: freshDefaults()
        )
        await service.start()
        #expect(await spy.audioSourceCalls.last == .g2Mic)

        service.setAudioSource(.phoneMic)
        try? await Task.sleep(for: .milliseconds(30))

        #expect(service.audioSource == .phoneMic)
        #expect(await spy.audioSourceCalls.last == .phoneMic)
    }

    @Test("audio source selection survives across AIConversationEngine instances, simulating an app relaunch")
    func audioSourcePersistsAcrossRelaunch() {
        let defaults = freshDefaults()
        let service1 = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: []),
            translator: ScriptedLanguageTranslator(languageCodes: [:]),
            defaults: defaults
        )
        service1.setAudioSource(.phoneMic)

        let service2 = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: []),
            translator: ScriptedLanguageTranslator(languageCodes: [:]),
            defaults: defaults
        )
        #expect(service2.audioSource == .phoneMic)
    }

    // MARK: - Conversation Mode: Meeting Mode (reply priority)

    @Test("conversation mode defaults to standard")
    func conversationProfileDefaultsToStandard() {
        let service = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: []),
            translator: ScriptedLanguageTranslator(languageCodes: [:]),
            defaults: freshDefaults()
        )
        #expect(service.conversationProfile == .conversation)
    }

    @Test("in Standard mode, suggested replies auto-display on G2 exactly as before")
    func standardModeAutoDisplaysReplies() async throws {
        let generator = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "Sure", ukrainianText: "Так", ordering: 0),
        ])
        let spy = SpyGlassesTransport()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["Guten Tag"]),
            translator: ScriptedLanguageTranslator(languageCodes: ["Guten Tag": "de"], translation: "Добрий день"),
            replyGenerator: generator,
            defaults: freshDefaults()
        )
        await service.start()
        try? await Task.sleep(for: .milliseconds(150))

        #expect(await spy.displayedPageSets.count == 2) // translation, then +replies
    }

    /// Meeting Mode's core guarantee — UPDATED by the suggested-replies
    /// local-first restoration pass: replies are still generated and
    /// recorded (Chat/history unaffected) and now ALSO reach G2 (no
    /// longer fully suppressed — see `GlassesPresentationLayer
    /// .meetingConversationPages(for:previousTurn:)`), but never REPLACE
    /// what's actively shown — page 0 stays the plain transcript, with
    /// the reply reachable as an additional, swipeable page afterward.
    /// See `SuggestedRepliesLocalFirstTests` for the dedicated Meeting
    /// Mode reply-restoration test suite; this one stays here as the
    /// original regression guard, updated to the new contract rather
    /// than deleted.
    @Test("in Meeting mode, suggested replies are generated, recorded, AND reach G2 as an additional page — without replacing the active transcript page")
    func meetingModeSuppressesReplyAutoDisplay() async throws {
        let generator = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "Sure", ukrainianText: "Так", ordering: 0),
        ])
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: ScriptedContinuousTranscriber(finals: ["Guten Tag"]),
            translator: ScriptedLanguageTranslator(languageCodes: ["Guten Tag": "de"], translation: "Добрий день"),
            agentContextStore: store,
            replyGenerator: generator,
            defaults: freshDefaults()
        )
        service.setConversationProfile(.meeting)

        await service.start()
        try? await Task.sleep(for: .milliseconds(80))

        // The reply update DOES reach G2 now (translation, then the
        // reply-inclusive set) — but the ACTIVE page (index 0) is
        // unchanged, still the plain header, never replaced by the reply.
        let displayed = await spy.displayedPageSets
        #expect(displayed.count == 2)
        #expect(displayed.last?.first == "Guten Tag\n\nUA: Добрий день")
        // The reply itself is recorded, for Glasses Chat/history.
        #expect(store.session.latestTurn?.suggestedReplies.map(\.originalLanguageText) == ["Sure"])
    }

    @Test("conversation mode selection survives across AIConversationEngine instances, simulating an app relaunch")
    func conversationProfilePersistsAcrossRelaunch() {
        let defaults = freshDefaults()
        let service1 = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: []),
            translator: ScriptedLanguageTranslator(languageCodes: [:]),
            defaults: defaults
        )
        service1.setConversationProfile(.meeting)

        let service2 = AIConversationEngine(
            glassesTransport: SpyGlassesTransport(),
            transcriber: ScriptedContinuousTranscriber(finals: []),
            translator: ScriptedLanguageTranslator(languageCodes: [:]),
            defaults: defaults
        )
        #expect(service2.conversationProfile == .meeting)
    }

    // MARK: - Conversation Mode: explicit returnToLive()

    @Test("calling returnToLive() explicitly re-enables followLive and redisplays the freshest content, from the iPhone side")
    func explicitReturnToLiveWorks() async throws {
        let spy = SpyGlassesTransport()
        let transcriber = ManualContinuousTranscriber()
        let service = AIConversationEngine(
            glassesTransport: spy,
            transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: ["hi there": "en", "hello there": "en"], translation: "привіт"),
            defaults: freshDefaults()
        )
        await service.start()
        // Two turns — classification is semantic, derived from
        // `agentContextStore.session`, and needs a turn before the live
        // one for a non-zero index to resolve to a genuine history
        // target (see `navigatingAwayDisablesFollowLive`'s own comment).
        await transcriber.emit("hi there")
        await transcriber.emit("hello there")
        try? await Task.sleep(for: .milliseconds(60))

        await spy.simulateNavigation(.pageChanged(index: 2))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!service.followLive)

        await service.returnToLive()

        #expect(service.followLive)
        #expect(await spy.displayedPageSets.last == [
            "hello there\n\nUA: привіт",
            "Previous:\nhi there\n\nUA: привіт",
        ])
    }
}


/// **Ask Personal AI — question capture (A–E).** Physical log: the tap
/// armed, and the next final transcript accepted as the question was
/// "Hello". Two production mechanisms could do that, both covered here:
/// (1) the conversation recognizer runs in the OTHER person's language
/// (EN/DE/PL — never Ukrainian), so the wearer's question was transcribed
/// by a recognizer for a language they weren't speaking; (2) the arm was
/// consumed by the first final after the tap, even when that speech
/// started before it. Driven through the real `AIConversationEngine` and,
/// for the locale switch, the real `TranscriptionProviderRouter` — only the
/// recognizer underneath it (`FakeOnDeviceTranscriber`) is a fake.
@MainActor
@Suite("AIConversationEngine — Ask Personal AI question capture")
struct AskPersonalAIQuestionCaptureTests {

    private static let delay: Duration = .milliseconds(250)
    private let conversationLocale = Locale(identifier: "en-US")

    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "AskPersonalAIQuestionCaptureTests.\(UUID().uuidString)")!
    }

    /// Engine over the real router with an on-device recognizer — the
    /// production STT path whenever cloud STT is unavailable.
    private func onDeviceEngine(
        store: AgentContextStore,
        replies: FakeSuggestedReplyGenerator = FakeSuggestedReplyGenerator(),
        armTimeout: Duration = .seconds(10),
        answerer: (any PersonalAIQuestionAnswering)? = nil
    ) -> (AIConversationEngine, FakeOnDeviceTranscriber, SpyGlassesTransport) {
        let recognizer = FakeOnDeviceTranscriber(locale: conversationLocale)
        let locale = conversationLocale
        let router = TranscriptionProviderRouter(
            local: recognizer, cloud: NeverCalledTranscriber(),
            mode: { .onDevice }, resolveLocale: { locale }
        )
        let spy = SpyGlassesTransport()
        let engine = AIConversationEngine(
            glassesTransport: spy,
            transcriber: router,
            translator: ScriptedLanguageTranslator(languageCodes: ["hello there": "en", "Hello": "en"], translation: "переклад"),
            agentContextStore: store,
            replyGenerator: replies,
            defaults: defaults(),
            askPersonalAIArmTimeout: armTimeout,
            personalAIAnswerer: answerer
        )
        return (engine, recognizer, spy)
    }

    private func askAITurns(_ store: AgentContextStore) -> [ConversationTurn] {
        store.session.turns.filter(\.isAskPersonalAIQuery)
    }

    // MARK: A — the full final transcript, recognized in the wearer's language

    @Test("A: the tap switches the recognizer to Ukrainian, the full final becomes the question, then the conversation locale returns")
    func a_fullFinalInQuestionLocale() async throws {
        let store = AgentContextStore()
        let (engine, recognizer, spy) = onDeviceEngine(store: store)
        await engine.start()
        try? await Task.sleep(for: Self.delay)
        #expect(recognizer.locale.identifier == "en-US")

        await spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: Self.delay)
        #expect(recognizer.locale.identifier == "uk-UA", "the question must be recognized in the wearer's language")

        recognizer.emitPartial("Яке моє")
        recognizer.emit("Яке моє хобі?")
        try? await Task.sleep(for: Self.delay)

        #expect(askAITurns(store).map(\.originalText) == ["Яке моє хобі?"])
        #expect(recognizer.locale.identifier == "en-US", "the conversation recognizer must come back after the question")
    }

    // MARK: B — a partial never stands in for the final

    @Test("B: partials of the question never replace or pre-empt its final transcript")
    func b_partialDoesNotReplaceFinal() async throws {
        let store = AgentContextStore()
        let (engine, recognizer, spy) = onDeviceEngine(store: store)
        await engine.start()
        try? await Task.sleep(for: Self.delay)
        await spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: Self.delay)

        recognizer.emitPartial("Яка")
        recognizer.emitPartial("Яка мета")
        try? await Task.sleep(for: Self.delay)
        #expect(askAITurns(store).isEmpty, "no question before its final")

        recognizer.emit("Яка мета проєкту Atlas?")
        try? await Task.sleep(for: Self.delay)
        #expect(askAITurns(store).map(\.originalText) == ["Яка мета проєкту Atlas?"])
    }

    // MARK: C — speech from before the tap never becomes the question

    @Test("C: 'Hello' already being spoken when the tap arrives (cloud STT, no locale switch) is routed as conversation; the following question is the Ask AI turn")
    func c_preTapSpeechIsNotTheQuestion() async throws {
        let store = AgentContextStore()
        let transcriber = ManualContinuousTranscriber()
        let spy = SpyGlassesTransport()
        let engine = AIConversationEngine(
            glassesTransport: spy, transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: ["Hello": "en"], translation: "Привіт"),
            agentContextStore: store, defaults: defaults()
        )
        await engine.start()
        try? await Task.sleep(for: Self.delay)

        await transcriber.emitPartial("Hello")          // the other person, before the tap
        try? await Task.sleep(for: Self.delay)
        await spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: Self.delay)
        await transcriber.emit("Hello")                 // that speech finalizes after the tap
        try? await Task.sleep(for: Self.delay)
        await transcriber.emit("Яке моє хобі?")         // the actual question
        try? await Task.sleep(for: Self.delay)

        #expect(askAITurns(store).map(\.originalText) == ["Яке моє хобі?"])
        #expect(store.session.turns.first?.originalText == "Hello")
        #expect(store.session.turns.first?.isAskPersonalAIQuery == false)
    }

    @Test("C: with the on-device recognizer, speech in progress at the tap is discarded with the recognizer restart — it can't absorb the question")
    func c_onDeviceRestartDiscardsPreTapSpeech() async throws {
        let store = AgentContextStore()
        let (engine, recognizer, spy) = onDeviceEngine(store: store)
        await engine.start()
        try? await Task.sleep(for: Self.delay)

        recognizer.emitPartial("Hello")
        // The speaker has stopped and the recognizer is in its end-of-phrase
        // silence (no partials) when the tap lands. (A tap while they are
        // still mid-phrase is the other case: the speech right after it is
        // the rest of THEIR phrase — `G2PersonalAIOneTapAcceptanceTests
        // .preTapTailNotTakenAsQuestion`.)
        try? await Task.sleep(for: .milliseconds(700))
        await spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: Self.delay)
        recognizer.emitPartial("Яке моє")
        recognizer.emit("Яке моє хобі?")
        try? await Task.sleep(for: Self.delay)

        #expect(askAITurns(store).map(\.originalText) == ["Яке моє хобі?"])
        #expect(!store.session.turns.contains { $0.originalText == "Hello" })
    }

    @Test("C: a second tap while the question is being spoken keeps the arm — the question isn't cut off or re-bound")
    func c_repeatedTapKeepsQuestion() async throws {
        let store = AgentContextStore()
        let (engine, recognizer, spy) = onDeviceEngine(store: store)
        await engine.start()
        try? await Task.sleep(for: Self.delay)
        await spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: Self.delay)

        recognizer.emitPartial("Яка мета")
        try? await Task.sleep(for: Self.delay)
        await spy.simulateNavigation(.askPersonalAIRequested)   // accidental second tap
        try? await Task.sleep(for: Self.delay)
        recognizer.emit("Яка мета проєкту Atlas?")
        try? await Task.sleep(for: Self.delay)

        #expect(askAITurns(store).map(\.originalText) == ["Яка мета проєкту Atlas?"])
        #expect(recognizer.setLocaleCallCount == 3, "start + one switch + one restore — the second tap must not restart recognition")
    }

    // MARK: D — one accepted transcript, one Ask AI turn

    @Test("D: several taps and one question produce exactly one Ask AI turn and one Personal AI request; the next utterance is ordinary conversation")
    func d_oneTranscriptOneTurn() async throws {
        let store = AgentContextStore()
        let replies = FakeSuggestedReplyGenerator()
        let answerer = GatedPersonalAIAnswerer(answer: PersonalAIQuestionAnswer(text: "1 грудня.", provider: .fake))
        let (engine, recognizer, spy) = onDeviceEngine(store: store, replies: replies, answerer: answerer)
        await engine.start()
        try? await Task.sleep(for: Self.delay)
        for _ in 0..<3 { await spy.simulateNavigation(.askPersonalAIRequested) }
        try? await Task.sleep(for: Self.delay)

        recognizer.emit("Коли реліз Atlas?")
        try? await Task.sleep(for: Self.delay)
        recognizer.emit("hello there")
        try? await Task.sleep(for: Self.delay)

        #expect(askAITurns(store).map(\.originalText) == ["Коли реліз Atlas?"])
        #expect(answerer.questions == ["Коли реліз Atlas?"], "one Personal AI request, through the pipeline")
        #expect(await replies.calls.filter { $0.turn.isAskPersonalAIQuery }.isEmpty, "never a suggested-reply generator")
        #expect(store.session.turns.last?.isAskPersonalAIQuery == false)
    }

    // MARK: E — an expired arm never generates with the wrong text

    @Test("E: an arm with no question expires — later speech is ordinary conversation, no Personal AI request, conversation locale restored")
    func e_expiredArmDoesNotCaptureLaterSpeech() async throws {
        let store = AgentContextStore()
        let replies = FakeSuggestedReplyGenerator()
        let (engine, recognizer, spy) = onDeviceEngine(store: store, replies: replies, armTimeout: .milliseconds(150))
        await engine.start()
        try? await Task.sleep(for: Self.delay)
        await spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: .milliseconds(600))

        #expect(recognizer.locale.identifier == "en-US")
        recognizer.emit("hello there")
        try? await Task.sleep(for: Self.delay)

        #expect(askAITurns(store).isEmpty)
        #expect(await replies.calls.allSatisfy { !$0.turn.isAskPersonalAIQuery })
    }

    @Test("E: a question still being spoken when the timeout passes is waited for, not cut off")
    func e_questionInProgressIsWaitedFor() async throws {
        let store = AgentContextStore()
        let (engine, recognizer, spy) = onDeviceEngine(store: store, armTimeout: .milliseconds(150))
        await engine.start()
        try? await Task.sleep(for: Self.delay)
        await spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: .milliseconds(50))
        recognizer.emitPartial("Яка мета")
        try? await Task.sleep(for: .milliseconds(200))   // past one timeout, question in progress
        recognizer.emit("Яка мета проєкту Atlas?")
        try? await Task.sleep(for: Self.delay)

        #expect(askAITurns(store).map(\.originalText) == ["Яка мета проєкту Atlas?"])
    }

    @Test("E: stopping the session while armed restores the conversation locale and the next session isn't armed")
    func e_stopWhileArmedRestoresLocale() async throws {
        let store = AgentContextStore()
        let (engine, recognizer, spy) = onDeviceEngine(store: store)
        await engine.start()
        try? await Task.sleep(for: Self.delay)
        await spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: Self.delay)
        await engine.stop()
        await engine.start()
        try? await Task.sleep(for: Self.delay)

        #expect(recognizer.locale.identifier == "en-US")
        recognizer.emit("hello there")
        try? await Task.sleep(for: Self.delay)
        #expect(askAITurns(store).isEmpty)
    }
}

// MARK: - Ask Personal AI routing & presentation (physical regression 2026-10-30)

/// Physical log: no `ASK_PERSONAL_AI_REQUESTED` / `G2_ASK_AI_ARMED` at
/// all (the G2 single tap was dropped inside MentraBluetoothSDK — see
/// Vendor/MentraBluetoothSDK/EVENAI_PATCH.md), every question went
/// through ordinary `g2Replies`, and an answer that took seconds was
/// discarded as stale as soon as anyone else's speech displayed.
@MainActor
@Suite("AIConversationEngine — Ask Personal AI routing and presentation", .serialized)
struct AskPersonalAIRoutingPresentationTests {

    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "AskPersonalAIRoutingPresentationTests.\(UUID().uuidString)")!
    }

    private func eventually(timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(300)) }

    private func answer(_ text: String) -> [SuggestedReply] {
        [SuggestedReply(originalLanguageText: text, ukrainianText: text, ordering: 0, isDirectAnswer: true)]
    }

    private func shown(_ spy: SpyGlassesTransport) async -> String {
        await spy.displayedPageSets.flatMap { $0 }.joined(separator: "\n")
    }

    private func onDeviceEngine(
        store: AgentContextStore,
        replies: any SuggestedReplyGenerating,
        answerer: (any PersonalAIQuestionAnswering)? = nil
    ) -> (AIConversationEngine, FakeOnDeviceTranscriber, SpyGlassesTransport) {
        let recognizer = FakeOnDeviceTranscriber(locale: Locale(identifier: "en-US"))
        let router = TranscriptionProviderRouter(
            local: recognizer, cloud: NeverCalledTranscriber(),
            mode: { .onDevice }, resolveLocale: { Locale(identifier: "en-US") }
        )
        let spy = SpyGlassesTransport()
        let engine = AIConversationEngine(
            glassesTransport: spy, transcriber: router,
            translator: ScriptedLanguageTranslator(languageCodes: ["Guten Tag": "de"], translation: "Добрий день"),
            agentContextStore: store, replyGenerator: replies, defaults: defaults(),
            personalAIAnswerer: answerer
        )
        return (engine, recognizer, spy)
    }

    private func manualEngine(
        store: AgentContextStore,
        replies: any SuggestedReplyGenerating,
        remote: (any SuggestedReplyGenerating)? = nil,
        grace: Duration = .milliseconds(200),
        answerer: (any PersonalAIQuestionAnswering)? = nil
    ) -> (AIConversationEngine, ManualContinuousTranscriber, SpyGlassesTransport) {
        let transcriber = ManualContinuousTranscriber()
        let spy = SpyGlassesTransport()
        let engine = AIConversationEngine(
            glassesTransport: spy, transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: ["Guten Tag": "de", "Wie geht's": "de"], translation: "Добрий день"),
            agentContextStore: store, replyGenerator: replies, glassesChatProvider: nil,
            defaults: defaults(), remoteReplyGenerator: remote, replyPresentationGrace: grace,
            personalAIAnswerer: answerer
        )
        return (engine, transcriber, spy)
    }

    // MARK: A / B / C

    @Test("A+B+C: a G2 tap inside Live Translation arms one Personal AI turn — Ukrainian recognizer, partials don't consume it, the final reaches the generator as an Ask AI query")
    func phoneTriggerArmsAskAI() async throws {
        let store = AgentContextStore()
        let replies = FakeSuggestedReplyGenerator()
        let answerer = ScriptedPersonalAIAnswerer(answer: "Плавання.")
        let (engine, recognizer, spy) = onDeviceEngine(store: store, replies: replies, answerer: answerer)
        await engine.start()
        try? await Task.sleep(for: .milliseconds(200))

        await spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { recognizer.locale.identifier == "uk-UA" }, "the wearer's Ukrainian question must not be recognized by en-US")

        recognizer.emitPartial("Яке моє")
        try? await Task.sleep(for: .milliseconds(150))
        #expect(store.session.turns.filter(\.isAskPersonalAIQuery).isEmpty, "a partial must not consume the arm")

        recognizer.emit("Яке моє хобі?")
        #expect(await eventually { answerer.questions == ["Яке моє хобі?"] }, "the final reaches Personal AI as the question")
        #expect(await replies.calls.filter { $0.turn.isAskPersonalAIQuery }.isEmpty)
        #expect(recognizer.locale.identifier == "en-US")
    }

    // MARK: I — stale-turn handling

    @Test("I: an Ask AI answer that lands after someone else's speech displayed is still shown — not discarded as stale")
    func answerSurvivesNewerSpeech() async throws {
        let store = AgentContextStore()
        let gated = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі?": "Ваше хобі — плавання."], gated: true)
        let (engine, transcriber, spy) = manualEngine(store: store, replies: FakeSuggestedReplyGenerator(), answerer: gated)
        await engine.start()
        try? await Task.sleep(for: .milliseconds(150))

        await spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: .milliseconds(150))
        await transcriber.emit("Яке моє хобі?")
        try? await Task.sleep(for: .milliseconds(150))
        await transcriber.emit("Guten Tag")             // the other person speaks meanwhile
        #expect(await eventually { await shown(spy).contains("Добрий день") }, "the newer translation displays first")
        gated.release("Яке моє хобі?")

        #expect(await eventually { await shown(spy).contains("Ваше хобі — плавання.") })
    }

    @Test("I: an older Ask AI answer never replaces a newer Ask AI answer already on G2")
    func olderAnswerDoesNotReplaceNewer() async throws {
        let store = AgentContextStore()
        let gated = ScriptedPersonalAIAnswerer(answers: [
            "Перше питання?": "Відповідь один.",
            "Друге питання?": "Відповідь два.",
        ], gated: true)
        let (engine, transcriber, spy) = manualEngine(store: store, replies: FakeSuggestedReplyGenerator(), answerer: gated)
        await engine.start()
        try? await Task.sleep(for: .milliseconds(150))

        await spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: .milliseconds(150))
        await transcriber.emit("Перше питання?")
        try? await Task.sleep(for: .milliseconds(150))
        await spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: .milliseconds(150))
        await transcriber.emit("Друге питання?")
        try? await Task.sleep(for: .milliseconds(150))
        gated.release("Друге питання?")
        #expect(await eventually { await shown(spy).contains("Відповідь два.") })

        gated.release("Перше питання?")
        await settle()
        let last = await spy.displayedPageSets.last?.joined(separator: "\n") ?? ""
        #expect(last.contains("Відповідь два."))
        #expect(!(await shown(spy)).contains("Відповідь один."))
    }

    // MARK: presentation policy — Ask AI vs remote grace

    @Test("Ask AI answer is shown at once, without the remote grace hold, and the remote reply pass never runs again for it")
    func askAIAnswerSkipsRemoteHold() async throws {
        let store = AgentContextStore()
        let remote = FakeSuggestedReplyGenerator(defaultReplies: answer("Інша відповідь."))
        let answerer = ScriptedPersonalAIAnswerer(answer: "Ваше хобі — плавання.")
        let (engine, transcriber, spy) = manualEngine(store: store, replies: FakeSuggestedReplyGenerator(), remote: remote, grace: .seconds(30), answerer: answerer)
        await engine.start()
        try? await Task.sleep(for: .milliseconds(150))

        await spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: .milliseconds(150))
        await transcriber.emit("Яке моє хобі?")

        #expect(await eventually(timeout: .seconds(3)) { await shown(spy).contains("Ваше хобі — плавання.") },
                "a 30 s grace window must not delay the explicit answer")
        await settle()
        #expect(await remote.calls.isEmpty, "the router already ran remote for this answer")
        #expect(!(await shown(spy)).contains("Інша відповідь."))
    }

    // MARK: K — ordinary conversation unchanged

    @Test("K: an ordinary turn still holds local replies for the grace window and runs the remote pass")
    func ordinaryTurnKeepsRemotePolicy() async throws {
        let store = AgentContextStore()
        let replies = FakeSuggestedReplyGenerator(defaultReplies: [SuggestedReply(originalLanguageText: "Hallo!", ukrainianText: "Привіт!", ordering: 0)])
        let remote = FakeSuggestedReplyGenerator(defaultReplies: [SuggestedReply(originalLanguageText: "Guten Tag, schön!", ukrainianText: "Добрий день!", ordering: 0)])
        let (engine, transcriber, spy) = manualEngine(store: store, replies: replies, remote: remote)
        await engine.start()
        try? await Task.sleep(for: .milliseconds(150))

        await transcriber.emit("Guten Tag")
        #expect(await eventually { await remote.calls.count == 1 })
        #expect(await remote.calls.first?.turn.isAskPersonalAIQuery == false)
        #expect(await eventually { await shown(spy).contains("Guten Tag, schön!") })
        #expect(store.session.turns.allSatisfy { !$0.isAskPersonalAIQuery })
    }
}

// MARK: - Personal AI is the default G2 assistant (A–L)

/// A G2 tap with nothing running starts a one-question Personal AI session
/// — no phone button, no mode switch. Live Translation (`start()`) keeps
/// its own pipeline. Memory tests run the production decorator and
/// provider router (Apple Intelligence off, as on the device) over real
/// AI Chat ingestion.
@MainActor
@Suite("AIConversationEngine — Personal AI is the default G2 assistant", .serialized)
struct PersonalAIDefaultAssistantTests {

    struct RemoteDown: Error {}

    private func freshDefaults() -> UserDefaults {
        UserDefaults(suiteName: "PersonalAIDefaultAssistantTests.\(UUID().uuidString)")!
    }

    private func eventually(timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(300)) }

    private func shown(_ spy: SpyGlassesTransport) async -> String {
        await spy.displayedPageSets.flatMap { $0 }.joined(separator: "\n")
    }

    private struct Rig {
        let engine: AIConversationEngine
        let recognizer: FakeOnDeviceTranscriber
        let spy: SpyGlassesTransport
        let store: AgentContextStore
    }

    private func rig(
        replies: any SuggestedReplyGenerating = FakeSuggestedReplyGenerator(),
        answerer: (any PersonalAIQuestionAnswering)? = nil,
        defaults: UserDefaults? = nil,
        armTimeout: Duration = .seconds(10),
        idleTimeout: Duration = .seconds(30)
    ) async -> Rig {
        let recognizer = FakeOnDeviceTranscriber(locale: Locale(identifier: "en-US"))
        let router = TranscriptionProviderRouter(
            local: recognizer, cloud: NeverCalledTranscriber(),
            mode: { .onDevice }, resolveLocale: { Locale(identifier: "en-US") }
        )
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let engine = AIConversationEngine(
            glassesTransport: spy, transcriber: router,
            translator: ScriptedLanguageTranslator(languageCodes: ["Guten Tag": "de"], translation: "Добрий день"),
            agentContextStore: store, replyGenerator: replies,
            defaults: defaults ?? freshDefaults(), askPersonalAIArmTimeout: armTimeout,
            personalAIAnswerer: answerer,
            personalAISessionIdleTimeout: idleTimeout
        )
        try? await Task.sleep(for: .milliseconds(100)) // navigation observer subscribed
        return Rig(engine: engine, recognizer: recognizer, spy: spy, store: store)
    }

    private func answer(_ text: String) -> [SuggestedReply] {
        [SuggestedReply(originalLanguageText: text, ukrainianText: text, ordering: 0, isDirectAnswer: true)]
    }

    /// The production G2 Personal AI answerer over `memory` — the JARVIS
    /// pipeline (`PersonalAIService`) with the provider router, Apple off and
    /// Remote AI either answering through `remote` or down.
    private func personalAIAnswerer(memory: any PersonalMemoryStore, remote: FakePersonalAIRemoteTransport) -> PersonalAIService {
        let router = FallbackPersonalAIModelProvider(tiers: PersonalAIProviderComposition.tiers(
            appleProvider: FakePersonalAIModelProvider(error: PersonalAIError.modelUnavailable(reason: "Apple Intelligence is off")),
            remoteEnabled: true, remoteAuth: FakePersonalAIRemoteAuth(), remoteTransport: remote,
            heuristicProvider: HeuristicPersonalAIModelProvider()
        ))
        return PersonalAIService(
            store: memory, contextBuilder: DefaultPersonalAIContextBuilder(store: memory),
            modelProvider: router, conversationStore: InMemoryPersonalAIConversationStore()
        )
    }

    private func tellAIChat(_ messages: [String], store: any PersonalMemoryStore) async {
        let service = PersonalAIService(
            store: store, contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            modelProvider: FakePersonalAIModelProvider(reply: "ok"),
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        for m in messages { await service.send(m) }
    }

    // MARK: A + H — a tap alone: microphone on, question answered, session ends

    @Test("A+H: with nothing running, a G2 tap turns the microphone on and the next question is answered by Personal AI on G2 — no phone button")
    func a_h_tapAloneAnswersFromPersonalAI() async throws {
        let replies = FakeSuggestedReplyGenerator()
        let answerer = ScriptedPersonalAIAnswerer(answer: "Ваше хобі — плавання.")
        let r = await rig(replies: replies, answerer: answerer)
        #expect(r.engine.state != .listening)

        await r.spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { r.engine.state == .listening })
        #expect(r.engine.sessionPurpose == .personalAI)
        #expect(await r.spy.microphoneEnabledCalls.first == true)
        #expect(await r.spy.sentTexts.contains("Personal AI…"))

        r.recognizer.emit("Яке моє хобі?")
        #expect(await eventually { await shown(r.spy).contains("Ваше хобі — плавання.") })
        #expect(answerer.questions == ["Яке моє хобі?"], "answered by the Personal AI pipeline")
        #expect(await replies.calls.isEmpty, "no suggested-reply generator runs")
        // Continuous session: it keeps listening for the next question.
        #expect(r.engine.state == .listening && r.engine.sessionPurpose == .personalAI, "the session stays open for the next question — no tap")
        #expect(await r.spy.microphoneEnabledCalls.last == true, "the microphone stays on")
    }

    @Test("A: a Personal AI session never translates speech — every utterance goes to Personal AI, none to translation")
    func a_personalAISessionDoesNotTranslate() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answer: "Відповідь.")
        let r = await rig(answerer: answerer)
        await r.spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { r.engine.state == .listening })
        r.recognizer.emit("Яке моє хобі?")
        #expect(await eventually { answerer.questions == ["Яке моє хобі?"] })
        r.recognizer.emit("Guten Tag")
        #expect(await eventually { answerer.questions == ["Яке моє хобі?", "Guten Tag"] })
        #expect(r.store.session.turns.allSatisfy { $0.isAskPersonalAIQuery }, "no translation turn")
        #expect(!(await shown(r.spy)).contains("Добрий день"))
    }

    // MARK: B + C — Personal AI stays the default

    @Test("B: after an answered question, and after a Live Translation session, the next tap is again a Personal AI session")
    func b_staysDefaultAcrossSessions() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answer: "Відповідь.")
        let r = await rig(answerer: answerer, idleTimeout: .milliseconds(300))

        await r.spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { r.engine.state == .listening })
        r.recognizer.emit("Перше питання?")
        #expect(await eventually { r.engine.state == .idle })

        await r.engine.start()
        #expect(r.engine.sessionPurpose == .liveTranslation)
        await r.engine.stop()

        await r.spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { r.engine.state == .listening })
        #expect(r.engine.sessionPurpose == .personalAI)
        r.recognizer.emit("Друге питання?")
        #expect(await eventually { answerer.questions == ["Перше питання?", "Друге питання?"] })
    }

    @Test("C: after a relaunch (new engine, same settings) a tap is still Personal AI, in the saved language — there is no setting that turns it off")
    func c_defaultSurvivesRelaunch() async throws {
        let defaults = freshDefaults()
        defaults.set("standard", forKey: "com.evenai.liveTranslation.conversationProfile")
        do {
            let first = await rig(replies: FakeSuggestedReplyGenerator(), defaults: defaults)
            first.engine.setPersonalAILanguage(.de)
        }
        let relaunched = await rig(answerer: ScriptedPersonalAIAnswerer(answer: "Antwort."), defaults: defaults)
        #expect(relaunched.engine.personalAILanguage == .de)
        await relaunched.spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { relaunched.engine.sessionPurpose == .personalAI && relaunched.engine.state == .listening })
        #expect(relaunched.recognizer.locale.identifier == "de-DE")
    }

    // MARK: D + E + L — AI Chat memory, automatically, across sessions and a restart

    @Test("D+E+L: a fact told in AI Chat is saved automatically, survives an app restart, and a later G2 tap's question is answered with it")
    func d_e_l_chatFactAnswersG2Question() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PA-default-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileStore = EncryptedDocumentFile(keyStore: InMemorySymmetricKeyStore())
        await tellAIChat(["Для Atlas ми обрали PostgreSQL через надійність транзакцій."],
                         store: LocalPersonalMemoryStore(directory: dir, fileStore: fileStore))

        // "Restart": a new store over the same files, a new engine.
        let reopened = LocalPersonalMemoryStore(directory: dir, fileStore: fileStore)
        let remote = FakePersonalAIRemoteTransport(reply: "Через надійність транзакцій.")
        let r = await rig(replies: LightweightLocalReplyGenerator(), answerer: personalAIAnswerer(memory: reopened, remote: remote))

        await r.spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { r.engine.state == .listening })
        r.recognizer.emit("Чому ми обрали PostgreSQL?")

        #expect(await eventually { await shown(r.spy).contains("Через надійність транзакцій.") })
        let sent = try #require(await remote.lastRequest)
        #expect(sent.userMessage == "Чому ми обрали PostgreSQL?")
        #expect(sent.contextText.contains("надійність транзакцій"), "the stored fact itself reached the provider")
    }

    // MARK: G — no relevant memory, Remote down: honest, nothing invented

    @Test("G: no relevant memory and Remote AI down — G2 says it isn't in memory; no stored fact or template is shown as personal")
    func g_noMemoryNoFabrication() async throws {
        let memory = InMemoryPersonalMemoryStore()
        await tellAIChat(["Для Atlas ми обрали PostgreSQL через надійність транзакцій."], store: memory)
        let r = await rig(replies: LightweightLocalReplyGenerator(), answerer: personalAIAnswerer(memory: memory, remote: FakePersonalAIRemoteTransport(error: RemoteDown())))

        await r.spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { r.engine.state == .listening })
        r.recognizer.emit("Який мій улюблений фільм?")

        #expect(await eventually { await shown(r.spy).contains("не маю цього в пам'яті") })
        let text = await shown(r.spy)
        #expect(!text.contains("PostgreSQL"))
        #expect(!text.contains("Thank you") && !text.contains("Sure"), "no lightweight template as an answer")
    }

    // MARK: I — one gesture, one session

    @Test("I: repeated taps start exactly one listening session — one recognizer start, one microphone enable")
    func i_oneGestureOneSession() async throws {
        let r = await rig(replies: FakeSuggestedReplyGenerator())
        for _ in 0..<3 { await r.spy.simulateNavigation(.askPersonalAIRequested) }
        #expect(await eventually { r.engine.state == .listening })
        await settle()
        #expect(r.recognizer.startCallCount == 1)
        #expect(await r.spy.microphoneEnabledCalls == [true])
    }

    @Test("I: a tap nobody follows with a question ends the session — the microphone does not stay on")
    func i_noQuestionEndsSession() async throws {
        let r = await rig(replies: FakeSuggestedReplyGenerator(), armTimeout: .milliseconds(150))
        await r.spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { r.engine.state == .listening })
        #expect(await eventually { r.engine.state == .idle })
        #expect(await r.spy.microphoneEnabledCalls == [true, false])
    }

    // MARK: J — four languages, no special activation

    @Test("J: UK, EN, DE and PL questions are each recognized in their own locale and answered by Personal AI", arguments: [
        (PersonalAILanguage.uk, "uk-UA", "Яке моє хобі?"),
        (PersonalAILanguage.en, "en-US", "What is my hobby?"),
        (PersonalAILanguage.de, "de-DE", "Was ist mein Hobby?"),
        (PersonalAILanguage.pl, "pl-PL", "Jakie jest moje hobby?"),
    ])
    func j_fourLanguages(language: PersonalAILanguage, locale: String, question: String) async throws {
        let answerer = ScriptedPersonalAIAnswerer(answer: "OK.")
        let r = await rig(answerer: answerer)
        r.engine.setPersonalAILanguage(language)

        await r.spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { r.engine.state == .listening })
        #expect(r.recognizer.locale.identifier == locale)
        r.recognizer.emit(question)
        #expect(await eventually { answerer.questions == [question] })
    }

    // MARK: K — Live Translation unchanged

    @Test("K: Live Translation still translates the other person, keeps listening after a turn, and never asks Personal AI on its own")
    func k_liveTranslationUnchanged() async throws {
        let replies = FakeSuggestedReplyGenerator(defaultReplies: [SuggestedReply(originalLanguageText: "Hallo!", ukrainianText: "Привіт!", ordering: 0)])
        let r = await rig(replies: replies)
        await r.engine.start()
        #expect(r.engine.sessionPurpose == .liveTranslation)
        #expect(r.recognizer.locale.identifier == "en-US", "the conversation recognizer, not the Personal AI language")

        r.recognizer.emit("Guten Tag")
        #expect(await eventually { await shown(r.spy).contains("Добрий день") })
        #expect(await eventually { await replies.calls.count == 1 })
        #expect(await replies.calls.allSatisfy { !$0.turn.isAskPersonalAIQuery })
        await settle()
        #expect(r.engine.state == .listening, "a translated turn never ends the session")
    }
}

// MARK: - Default G2 Personal AI pipeline — the logged generic-reply failure

/// Physical turn B140D21F…: Apple Intelligence off, the lightweight local
/// generator drafted generic suggestions with no memory, then the remote
/// suggested-reply pass retrieved three facts and drafted two more
/// suggestions ("I like mild coffee." / "I prefer black coffee.") instead of
/// answering. That turn was an ordinary Live Translation turn (no G2 tap
/// reached the app). These tests run the production wiring shape — both
/// reply generators, Apple off, real memory — and pin that a G2-tap
/// question takes the Personal AI route only.
@MainActor
@Suite("AIConversationEngine — default G2 Personal AI pipeline", .serialized)
struct PersonalAIDefaultPipelineTests {

    struct RemoteDown: Error {}

    private func eventually(timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    private func shown(_ spy: SpyGlassesTransport) async -> String {
        await spy.displayedPageSets.flatMap { $0 }.joined(separator: "\n")
    }

    /// What the lightweight local generator would draft for `text` — none
    /// of it may ever reach G2 for a Personal AI question.
    private func lightweightDrafts(for text: String, language: String) async throws -> [String] {
        let turn = ConversationTurn.liveConversationTurn(originalText: text, detectedLanguage: language, ukrainianTranslation: nil)
        return try await LightweightLocalReplyGenerator()
            .generateReplies(for: turn, context: SuggestedReplyContext(recentTurns: [], contextItems: []))
            .flatMap { [$0.originalLanguageText, $0.ukrainianText] }
    }

    private static let remoteSuggestions = [
        SuggestedReply(originalLanguageText: "I like mild coffee.", ukrainianText: "Я люблю м'яку каву.", ordering: 0),
        SuggestedReply(originalLanguageText: "I prefer black coffee.", ukrainianText: "Я віддаю перевагу чорній каві.", ordering: 1),
    ]

    private struct Rig {
        let engine: AIConversationEngine
        let recognizer: FakeOnDeviceTranscriber
        let spy: SpyGlassesTransport
        let remoteSuggester: FakeSuggestedReplyGenerator
    }

    /// `EvenAIApp`'s shape: a local decorator over the lightweight drafter
    /// and a remote decorator (with the knowledge adapter) over a
    /// suggestion drafter, both carrying the provider router with Apple off.
    private func productionRig(memory: any PersonalMemoryStore, remote: FakePersonalAIRemoteTransport, language: PersonalAILanguage = .uk) async -> Rig {
        let router = FallbackPersonalAIModelProvider(tiers: PersonalAIProviderComposition.tiers(
            appleProvider: FakePersonalAIModelProvider(error: PersonalAIError.modelUnavailable(reason: "appleIntelligenceNotEnabled")),
            remoteEnabled: true, remoteAuth: FakePersonalAIRemoteAuth(), remoteTransport: remote,
            heuristicProvider: HeuristicPersonalAIModelProvider()
        ))
        let builder = DefaultPersonalAIContextBuilder(store: memory)
        let cache = PersonalAIContextCache()
        let local = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: LightweightLocalReplyGenerator(), contextBuilder: builder,
            ownerID: { "owner-A" }, conversationProfile: { .conversation },
            contextCache: cache
        )
        let remoteSuggester = FakeSuggestedReplyGenerator(defaultReplies: Self.remoteSuggestions)
        let remotePass = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: remoteSuggester, contextBuilder: builder,
            ownerID: { "owner-A" }, conversationProfile: { .conversation },
            contextCache: cache,
            knowledgeAdapter: PersonalAIKnowledgeAdapter(contextBuilder: builder)
        )
        // G2 Personal AI questions: the JARVIS pipeline over the same memory
        // and router, as `EvenAIApp` wires `personalAIAnswerer`.
        let answerer = PersonalAIService(
            store: memory, contextBuilder: builder, modelProvider: router,
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        let recognizer = FakeOnDeviceTranscriber(locale: Locale(identifier: "en-US"))
        let spy = SpyGlassesTransport()
        let engine = AIConversationEngine(
            glassesTransport: spy,
            transcriber: TranscriptionProviderRouter(
                local: recognizer, cloud: NeverCalledTranscriber(),
                mode: { .onDevice }, resolveLocale: { Locale(identifier: "en-US") }
            ),
            translator: ScriptedLanguageTranslator(languageCodes: ["What type of coffee do you like?": "en"], translation: "Яку каву ви любите?"),
            replyGenerator: local,
            defaults: UserDefaults(suiteName: "PersonalAIDefaultPipelineTests.\(UUID().uuidString)")!,
            remoteReplyGenerator: remotePass,
            personalAIAnswerer: answerer
        )
        engine.setPersonalAILanguage(language)
        try? await Task.sleep(for: .milliseconds(100)) // navigation observer subscribed
        return Rig(engine: engine, recognizer: recognizer, spy: spy, remoteSuggester: remoteSuggester)
    }

    private func tellAIChat(_ messages: [String], store: any PersonalMemoryStore) async {
        let service = PersonalAIService(
            store: store, contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            modelProvider: FakePersonalAIModelProvider(reply: "ok"),
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        for m in messages { await service.send(m) }
    }

    private func threeFacts() async -> InMemoryPersonalMemoryStore {
        let memory = InMemoryPersonalMemoryStore()
        await tellAIChat([
            "Для Atlas ми обрали PostgreSQL через надійність транзакцій.",
            "Запам'ятай: мій улюблений вид спорту — плавання.",
            "Запам'ятай: я працюю дизайнером у Львові.",
        ], store: memory)
        return memory
    }

    @Test("Log repro: Apple off, lightweight available, three stored facts, remote succeeds — G2 shows the remote answer, never lightweight or suggested-reply drafts")
    func logRepro_remoteAnswerIsTheFinalAnswer() async throws {
        let memory = await threeFacts()
        #expect(await memory.allMemories().count >= 3)
        let remote = FakePersonalAIRemoteTransport(reply: "Через надійність транзакцій.", delay: .milliseconds(600))
        let r = await productionRig(memory: memory, remote: remote)

        await r.spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { r.engine.state == .listening })
        let question = "Чому ми обрали PostgreSQL?"
        r.recognizer.emit(question)

        #expect(await eventually { await shown(r.spy).contains("Через надійність транзакцій.") }, "the remote answer is waited for and shown")
        let sent = try #require(await remote.lastRequest)
        #expect(sent.userMessage == question, "a direct question, not a suggested-reply drafting prompt")
        #expect(sent.contextText.contains("надійність транзакцій"), "retrieved memory was in the provider request")
        #expect(await remote.requests.count == 1, "one generation, no second pass")
        #expect(await r.remoteSuggester.calls.isEmpty, "the suggested-reply drafter never ran")

        let text = await shown(r.spy)
        #expect(!text.contains("I like mild coffee.") && !text.contains("I prefer black coffee."))
        for draft in try await lightweightDrafts(for: question, language: "uk") {
            #expect(!text.contains(draft), "lightweight draft \"\(draft)\" reached G2")
        }
        #expect(r.engine.state == .listening, "the session keeps listening for the next question")
    }

    @Test("English: an English G2 question is recognized in en-US and answered directly by Personal AI")
    func english_directAnswer() async throws {
        let memory = await threeFacts()
        let remote = FakePersonalAIRemoteTransport(reply: "Your favourite sport is swimming.")
        let r = await productionRig(memory: memory, remote: remote, language: .en)

        await r.spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { r.engine.state == .listening })
        #expect(r.recognizer.locale.identifier == "en-US")
        r.recognizer.emit("What is my favourite sport?")

        #expect(await eventually { await shown(r.spy).contains("Your favourite sport is swimming.") })
        #expect(await r.remoteSuggester.calls.isEmpty)
    }

    @Test("Statement: a statement to Personal AI goes to the provider as itself and its reply is shown — no generic suggestions")
    func statement_isNotTurnedIntoSuggestions() async throws {
        let memory = await threeFacts()
        let remote = FakePersonalAIRemoteTransport(reply: "Гарно! Скільки ви сьогодні пропливли?")
        let r = await productionRig(memory: memory, remote: remote)

        await r.spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { r.engine.state == .listening })
        let statement = "Сьогодні я ходив плавати."
        r.recognizer.emit(statement)

        #expect(await eventually { await shown(r.spy).contains("Скільки ви сьогодні пропливли?") })
        #expect(await remote.lastRequest?.userMessage == statement)
        let text = await shown(r.spy)
        for draft in try await lightweightDrafts(for: statement, language: "uk") {
            #expect(!text.contains(draft))
        }
        #expect(await r.remoteSuggester.calls.isEmpty)
    }

    @Test("No memory match, remote down: honest 'not in memory' on G2 — no invented preference, no coffee suggestions")
    func noMatchRemoteDown_noFabrication() async throws {
        let memory = await threeFacts()
        let r = await productionRig(memory: memory, remote: FakePersonalAIRemoteTransport(error: RemoteDown()))

        await r.spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { r.engine.state == .listening })
        r.recognizer.emit("Яку каву я люблю?")

        #expect(await eventually { await shown(r.spy).contains("не маю цього в пам'яті") })
        let text = await shown(r.spy)
        #expect(!text.contains("coffee") && !text.contains("PostgreSQL") && !text.contains("Львов"))
        #expect(await r.remoteSuggester.calls.isEmpty)
    }

    @Test("No answer at all (memory off / empty provider result): G2 says so instead of staying on 'Personal AI…', and the session ends when idle")
    func noAnswer_isTransparent() async throws {
        let replies = FakeSuggestedReplyGenerator(defaultReplies: [])
        let spy = SpyGlassesTransport()
        let recognizer = FakeOnDeviceTranscriber(locale: Locale(identifier: "en-US"))
        let engine = AIConversationEngine(
            glassesTransport: spy,
            transcriber: TranscriptionProviderRouter(
                local: recognizer, cloud: NeverCalledTranscriber(),
                mode: { .onDevice }, resolveLocale: { Locale(identifier: "en-US") }
            ),
            translator: ScriptedLanguageTranslator(languageCodes: [:], translation: ""),
            replyGenerator: replies,
            defaults: UserDefaults(suiteName: "PersonalAIDefaultPipelineTests.\(UUID().uuidString)")!,
            personalAISessionIdleTimeout: .milliseconds(300)
        )
        try? await Task.sleep(for: .milliseconds(100))

        await spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { engine.state == .listening })
        recognizer.emit("Яке моє хобі?")

        // No answerer wired: the session cannot answer, so it ends — the
        // note keeps "tap to try again".
        #expect(await eventually { await spy.sentTexts.contains(AIConversationEngine.askPersonalAINoAnswerFeedback) })
        #expect(await eventually { engine.state == .idle })
    }

    @Test("Live Translation in the same production wiring keeps its own pipeline: the other person's question is translated and gets suggested replies, not a Personal AI answer")
    func liveTranslation_keepsSuggestedReplies() async throws {
        let memory = await threeFacts()
        let remote = FakePersonalAIRemoteTransport(reply: "should not be asked")
        let r = await productionRig(memory: memory, remote: remote)

        await r.engine.start()
        #expect(r.engine.sessionPurpose == .liveTranslation)
        r.recognizer.emit("What type of coffee do you like?")

        #expect(await eventually { await shown(r.spy).contains("Яку каву ви любите?") })
        #expect(await eventually { await r.remoteSuggester.calls.count == 1 })
        #expect(await r.remoteSuggester.calls.allSatisfy { !$0.turn.isAskPersonalAIQuery })
        #expect(await remote.requests.isEmpty, "a Live Translation turn never asks Personal AI for an answer")
        await r.engine.stop()
    }
}

// MARK: - Shared knowledge: AI Chat ⇄ G2 conversation assistant (acceptance)

/// A scripted "language-model tier" for the shared provider router: reads the
/// notes it was handed (`personalContext.systemPromptText`) and answers only
/// when a note it recognizes is present — the semantic judgment a real
/// Foundation Models / remote tier makes. Records every request so a test can
/// prove the retrieved fact actually reached the response generator.
actor NoteReadingModelTier: PersonalAIModelProviding {
    private let rules: [(noteContains: String, reply: String)]
    private(set) var requests: [PersonalAIGenerationRequest] = []

    init(_ rules: [(noteContains: String, reply: String)]) { self.rules = rules }

    func generate(_ request: PersonalAIGenerationRequest) async throws -> PersonalAIGenerationResult {
        requests.append(request)
        let notes = request.personalContext.systemPromptText
        let reply = rules.first { notes.contains($0.noteContains) }?.reply ?? "NONE"
        return PersonalAIGenerationResult(text: reply, provider: .onDeviceFoundationModel, usedPersonalization: true)
    }
}

/// **Production-path acceptance:** real `PersonalAIService` (AI Chat), real
/// encrypted on-disk stores (`PersonalAIContainer.make(directory:)`), real
/// `DefaultPersonalAIContextBuilder`, the production local G2 reply generator
/// (`EvenAIApp.makeLocalG2ReplyGenerator`), and the real `AIConversationEngine`
/// in an ordinary Live Translation session — no tap, no Personal AI mode.
/// Fakes: STT, translation, glasses transport, model tiers. No network: the
/// remote tier is never composed (`remoteEnabled: false`).
@MainActor
@Suite("Shared knowledge — AI Chat facts answer G2 questions (production path)", .serialized)
struct SharedKnowledgeChatToG2AcceptanceTests {

    private struct Rig {
        let engine: AIConversationEngine
        let recognizer: FakeOnDeviceTranscriber
        let spy: SpyGlassesTransport
        let remote: FakeSuggestedReplyGenerator
        let store: AgentContextStore
    }

    private func freshDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SharedKnowledge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func container(_ dir: URL) -> PersonalAIContainer {
        PersonalAIContainer.make(cloudService: nil, environment: .notConfigured, directory: dir)
    }

    /// AI Chat exactly as the "AI" tab drives it.
    private func chat(_ c: PersonalAIContainer, provider: any PersonalAIModelProviding = FakePersonalAIModelProvider(reply: "Got it.")) -> PersonalAIService {
        PersonalAIService(store: c.memoryStore, contextBuilder: c.contextBuilder, modelProvider: provider, conversationStore: c.conversationStore)
    }

    /// The shared provider router (same composition as production), with the
    /// Apple tier either unavailable (the common physical case) or scripted.
    private func router(apple: (any PersonalAIModelProviding)? = nil) -> FallbackPersonalAIModelProvider {
        FallbackPersonalAIModelProvider(tiers: PersonalAIProviderComposition.tiers(
            appleProvider: apple ?? FakePersonalAIModelProvider(error: PersonalAIError.modelUnavailable(reason: "appleIntelligenceNotEnabled")),
            remoteEnabled: false,
            heuristicProvider: HeuristicPersonalAIModelProvider()
        ))
    }

    private func g2(
        _ c: PersonalAIContainer,
        languages: [String: String],
        apple: (any PersonalAIModelProviding)? = nil,
        service: PersonalAIService? = nil,
        personalAILanguage: PersonalAILanguage = .en
    ) async -> Rig {
        let recognizer = FakeOnDeviceTranscriber(locale: Locale(identifier: "en-US"))
        let spy = SpyGlassesTransport()
        // The DEBUG remote pass, present so a test can prove it never replaces
        // a grounded answer: drafts an INVENTED age if ever consulted.
        let remote = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "I'm 35 years old.", ukrainianText: "Мені 35 років.", ordering: 0),
        ])
        let local = EvenAIApp.makeLocalG2ReplyGenerator(
            base: LightweightLocalReplyGenerator(),
            contextBuilder: c.contextBuilder,
            ownerID: { "owner-A" },
            conversationProfile: { .conversation },
            modelProvider: router(apple: apple)
        )
        let store = AgentContextStore()
        let engine = AIConversationEngine(
            glassesTransport: spy,
            transcriber: TranscriptionProviderRouter(
                local: recognizer, cloud: NeverCalledTranscriber(),
                mode: { .onDevice }, resolveLocale: { Locale(identifier: "en-US") }
            ),
            translator: ScriptedLanguageTranslator(languageCodes: languages.mapValues { Optional($0) }, translation: "переклад"),
            agentContextStore: store,
            replyGenerator: local,
            defaults: UserDefaults(suiteName: "SharedKnowledge.\(UUID().uuidString)")!,
            remoteReplyGenerator: remote,
            personalAIAnswerer: service
        )
        engine.setPersonalAILanguage(personalAILanguage)
        try? await Task.sleep(for: .milliseconds(100))
        return Rig(engine: engine, recognizer: recognizer, spy: spy, remote: remote, store: store)
    }

    /// Starts an ORDINARY G2 conversation (Live Translation) and lets the
    /// other person ask `question` — no tap, no Personal AI mode.
    private func ask(_ rig: Rig, _ question: String) async {
        await rig.engine.start()
        try? await Task.sleep(for: .milliseconds(150))
        rig.recognizer.emit(question)
    }

    private func shown(_ spy: SpyGlassesTransport) async -> String {
        await spy.displayedPageSets.flatMap { $0 }.joined(separator: "\n")
    }

    private func eventually(timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    // MARK: A — Chat → G2: age

    @Test("A: 'I am 50 years old' in AI Chat → new G2 conversation, other person asks 'How old are you' → G2 shows 'I'm 50 years old.'")
    func a_age() async throws {
        let dir = try freshDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = container(dir)
        await chat(c).send("I am 50 years old.")

        let rig = await g2(c, languages: ["How old are you": "en"])
        await ask(rig, "How old are you")

        #expect(await eventually { await shown(rig.spy).contains("I'm 50 years old.") })
        #expect(rig.store.session.turns.first?.suggestedReplies.first?.isDirectAnswer == true)
        #expect(await rig.remote.calls.isEmpty, "the remote drafting pass never ran for a grounded answer")
        #expect(!(await shown(rig.spy)).contains("35"), "an invented remote age never reached G2")
    }

    // MARK: B — Chat → G2: professional background, different wording

    @Test("B: detailed professional fact in AI Chat → 'What did you do before' → model tier receives the fact and its grounded answer is shown")
    func b_professionalBackground_modelTier() async throws {
        let dir = try freshDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = container(dir)
        let fact = "My main professional background is prosecution, and I worked in this field for 23 years."
        await chat(c).send(fact)

        let model = NoteReadingModelTier([(noteContains: "prosecution", reply: "ANSWER: I worked as a prosecutor for 23 years.\nUK: Я 23 роки працював прокурором.")])
        let rig = await g2(c, languages: ["What did you do before": "en"], apple: model)
        await ask(rig, "What did you do before")

        #expect(await eventually { await shown(rig.spy).contains("I worked as a prosecutor for 23 years.") })
        let request = try #require(await model.requests.last)
        #expect(request.personalContext.systemPromptText.contains(fact), "the Chat fact reached the response generator's context")
        #expect(request.userMessage.contains("What did you do before"))
    }

    @Test("B (no Apple Intelligence): the same question is still answered from the fact, deterministically")
    func b_professionalBackground_deterministic() async throws {
        let dir = try freshDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = container(dir)
        await chat(c).send("My main professional background is prosecution, and I worked in this field for 23 years.")

        let rig = await g2(c, languages: ["What did you do before": "en"])
        await ask(rig, "What did you do before")

        #expect(await eventually { await shown(rig.spy).contains("prosecution") })
    }

    // MARK: C — Chat → G2: project

    @Test("C: 'My project Atlas aims to cut inventory time in half.' → 'What is the goal of Atlas?' → G2 describes the project")
    func c_project() async throws {
        let dir = try freshDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = container(dir)
        await chat(c).send("My project Atlas aims to cut inventory time in half.")

        let rig = await g2(c, languages: ["What is the goal of Atlas?": "en"])
        await ask(rig, "What is the goal of Atlas?")

        #expect(await eventually { await shown(rig.spy).contains("Atlas aims to cut inventory time in half") })
    }

    // MARK: D — G2 → Chat

    @Test("D: a fact told to Personal AI on G2 is stored through AI Chat's pipeline and AI Chat retrieves it later")
    func d_g2ToChat() async throws {
        let dir = try freshDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = container(dir)
        let service = chat(c)
        let rig = await g2(c, languages: [:], service: service)

        await rig.spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { rig.engine.state == .listening })
        rig.recognizer.emit("My favourite sport is swimming.")

        #expect(await eventually {
            await c.memoryStore.allMemories().contains { $0.status == .active && $0.canonicalContent.contains("swimming")
                && $0.sourceConversationIDs.contains(PersonalAIService.g2ConversationID) }
        }, "the G2 statement became an active shared-memory record")

        let chatProvider = FakePersonalAIModelProvider(reply: "Your favourite sport is swimming.")
        let later = chat(container(dir), provider: chatProvider)   // restarted AI Chat
        await later.send("What is my favourite sport?")
        let request = try #require(await chatProvider.lastRequest)
        #expect(request.personalContext.systemPromptText.contains("swimming"), "AI Chat's provider received the G2-sourced fact")
    }

    @Test("D (negative): a question asked to Personal AI on G2 is never stored as a fact")
    func d_questionNotStored() async throws {
        let dir = try freshDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = container(dir)
        let rig = await g2(c, languages: [:], service: chat(c))
        await rig.spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { rig.engine.state == .listening })
        rig.recognizer.emit("What is my favourite sport?")
        #expect(await eventually { rig.store.session.turns.contains { $0.isAskPersonalAIQuery && !$0.suggestedReplies.isEmpty } }, "answered")
        #expect(await c.memoryStore.allMemories().isEmpty)
    }

    // MARK: E — persistence across restart

    @Test("E: fact saved in AI Chat → app components restarted over the same files → G2 still answers")
    func e_persistence() async throws {
        let dir = try freshDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        await chat(container(dir)).send("I am from Ukraine.")

        let restarted = container(dir)
        let rig = await g2(restarted, languages: ["Where are you from": "en"])
        await ask(rig, "Where are you from")

        #expect(await eventually { await shown(rig.spy).contains("I'm from Ukraine.") })
    }

    // MARK: F — longer conversation

    @Test("F: fact, then 11 more AI Chat messages → G2 still answers about the original fact")
    func f_longConversation() async throws {
        let dir = try freshDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = container(dir)
        let service = chat(c)
        await service.send("I am 50 years old.")
        for i in 1...11 { await service.send("Let's plan step \(i) of the garden renovation together.") }

        let rig = await g2(c, languages: ["How old are you": "en"])
        await ask(rig, "How old are you")

        #expect(await eventually { await shown(rig.spy).contains("I'm 50 years old.") })
    }

    // MARK: G — paraphrase / meaning, not identical words

    @Test("G: stored 'I turned 50 this year.' answers 'How old are you' (no shared word)")
    func g_ageParaphrase() async throws {
        let dir = try freshDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = container(dir)
        await chat(c).send("I turned 50 this year.")

        let rig = await g2(c, languages: ["How old are you": "en"])
        await ask(rig, "How old are you")

        #expect(await eventually { await shown(rig.spy).contains("I'm 50 years old.") })
    }

    @Test("G: stored 'My hobby is swimming.' answers 'What do you do in your free time'")
    func g_leisureParaphrase() async throws {
        let dir = try freshDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = container(dir)
        await chat(c).send("My hobby is swimming.")

        let rig = await g2(c, languages: ["What do you do in your free time": "en"])
        await ask(rig, "What do you do in your free time")

        #expect(await eventually { await shown(rig.spy).contains("swimming") })
    }

    // MARK: H — corrections

    @Test("H: 'I am 49 years old.' then 'I am 50 years old.' → G2 answers 50, never 49; the old value is superseded")
    func h_correction() async throws {
        let dir = try freshDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = container(dir)
        let service = chat(c)
        await service.send("I am 49 years old.")
        await service.send("I am 50 years old.")

        let active = await c.memoryStore.allMemories().filter { $0.status == .active }
        #expect(!active.contains { $0.canonicalContent.contains("49") }, "the outdated age is no longer active")

        let rig = await g2(c, languages: ["How old are you": "en"])
        await ask(rig, "How old are you")

        #expect(await eventually { await shown(rig.spy).contains("I'm 50 years old.") })
        #expect(!(await shown(rig.spy)).contains("49"))
    }

    // MARK: I — unknown information

    @Test("I: age never told → G2 says it is not in memory and invents no age — even when a model tier tries to")
    func i_unknown() async throws {
        let dir = try freshDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = container(dir)
        await chat(c).send("I am a professor.")

        // A model tier that would fabricate an age if it were trusted.
        let fabricating = NoteReadingModelTier([(noteContains: "", reply: "ANSWER: I'm 41 years old.\nUK: Мені 41 рік.")])
        let rig = await g2(c, languages: ["How old are you": "en"], apple: fabricating)
        await ask(rig, "How old are you")

        #expect(await eventually { await shown(rig.spy).contains("(Not in your Personal AI memory yet)") }, "the wearer is told it isn't known")
        try? await Task.sleep(for: .milliseconds(800))
        let text = await shown(rig.spy)
        #expect(!text.contains("41") && !text.contains("years old") && !text.contains("35"), "no invented age — model, local or remote")
        #expect(await rig.remote.calls.isEmpty, "ordinary (possibly inventing) drafting never ran for a self-fact question")
    }

    @Test("Model tier stating a number that is not in the notes is rejected; the grounded value is shown instead")
    func ungroundedModelAnswerRejected() async throws {
        let dir = try freshDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = container(dir)
        await chat(c).send("I am 50 years old.")

        let wrong = NoteReadingModelTier([(noteContains: "50", reply: "ANSWER: I'm 52 years old.")])
        let rig = await g2(c, languages: ["How old are you": "en"], apple: wrong)
        await ask(rig, "How old are you")

        #expect(await eventually { await shown(rig.spy).contains("I'm 50 years old.") })
        #expect(!(await shown(rig.spy)).contains("52"))
    }

    // MARK: J — every G2 conversation language

    @Test("J: grounded age answer in each G2 conversation language", arguments: [
        ("How old are you", "en", "I'm 50 years old."),
        ("Wie alt bist du", "de", "Ich bin 50 Jahre alt."),
        ("Wie alt sind Sie", "de", "Ich bin 50 Jahre alt."),
        ("Ile masz lat", "pl", "Mam 50 lat."),
    ])
    func j_languages(question: String, code: String, expected: String) async throws {
        let dir = try freshDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = container(dir)
        await chat(c).send("Мені 50 років.")   // told AI Chat in Ukrainian

        let rig = await g2(c, languages: [question: code])
        await ask(rig, question)

        #expect(await eventually { await shown(rig.spy).contains(expected) })
        #expect(await shown(rig.spy).contains("Мені 50 років."), "Ukrainian gloss for the wearer")
    }

    @Test("J: a non-age fact is answered in the conversation language by the model tier (DE/PL)", arguments: [
        ("Was machst du beruflich", "de", "ANSWER: Ich bin Professor.\nUK: Я професор.", "Ich bin Professor."),
        ("Czym się zajmujesz", "pl", "ANSWER: Jestem profesorem.\nUK: Я професор.", "Jestem profesorem."),
    ])
    func j_modelLanguages(question: String, code: String, reply: String, expected: String) async throws {
        let dir = try freshDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = container(dir)
        await chat(c).send("I am a professor.")

        let model = NoteReadingModelTier([(noteContains: "professor", reply: reply)])
        let rig = await g2(c, languages: [question: code], apple: model)
        await ask(rig, question)

        #expect(await eventually { await shown(rig.spy).contains(expected) })
        let prompt = try #require(await model.requests.last?.userMessage)
        #expect(prompt.contains(code == "de" ? "German" : "Polish"), "the conversation language is requested, not hardcoded English")
    }

    // MARK: Non-regression — small talk and statements are unchanged

    @Test("Small talk ('How are you') is not answered from memory — ordinary drafting, no Personal AI answer")
    func smallTalkUnchanged() async throws {
        let dir = try freshDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = container(dir)
        await chat(c).send("I am 50 years old.")

        let rig = await g2(c, languages: ["How are you": "en"])
        await ask(rig, "How are you")

        #expect(await eventually { rig.store.session.turns.first?.suggestedReplies.isEmpty == false })
        #expect(rig.store.session.turns.first?.suggestedReplies.contains(where: \.isDirectAnswer) == false)
        #expect(!(await shown(rig.spy)).contains("50"))
    }
}

@Suite("Shared knowledge — listener-question shape and self-statement parsing")
struct SharedKnowledgeShapeTests {

    @Test("Self-directed concept questions are recognized; questions about someone else or a day are not", arguments: [
        ("How old are you", G2ListenerQuestion.Concept?.some(.age)),
        ("Wie alt sind Sie?", .some(.age)),
        ("Ile masz lat", .some(.age)),
        ("Where are you from", .some(.origin)),
        ("What do you do", .some(.occupation)),
        ("Czym się zajmujesz", .some(.occupation)),
        ("What do you do in your free time", .some(.leisure)),
        ("How old is your daughter", nil),
        ("What do you do on Sunday", nil),
        ("What is your son's hobby", nil),
        ("I am 50 years old", nil),
    ])
    func concepts(text: String, expected: G2ListenerQuestion.Concept?) {
        #expect(G2ListenerQuestion.analyze(text).concept == expected)
    }

    @Test("Age parsing across languages; out-of-range or question forms are rejected", arguments: [
        ("I am 50 years old.", Int?.some(50)), ("I turned 50 this year.", .some(50)), ("I'm 50.", .some(50)),
        ("Мені 50 років.", .some(50)), ("Ich bin 50 Jahre alt.", .some(50)), ("Mam 50 lat.", .some(50)),
        ("I worked in this field for 23 years.", nil), ("I am 300 years old.", nil), ("My team has 50 people.", nil),
    ])
    func age(text: String, expected: Int?) {
        #expect(PersonalSelfStatement.ageValue(in: text) == expected)
    }

    @Test("Age and origin statements are durable .profile facts (so corrections supersede); questions are not")
    func extractorCategories() {
        #expect(HeuristicMemoryExtractor.durableFact(in: "I am 50 years old.")?.category == .profile)
        #expect(HeuristicMemoryExtractor.durableFact(in: "I am from Ukraine.")?.category == .profile)
        #expect(HeuristicMemoryExtractor.durableFact(in: "Are you 50 years old?") == nil)
    }

    @Test("A model answer that states a number absent from the notes is rejected; NONE / meta talk is a decline")
    func modelValidation() {
        let notes = [MemoryRecord(category: .profile, scope: .global, canonicalContent: "I am 50 years old.")]
        #expect(G2ListenerModelAnswer.validate("ANSWER: I'm 50 years old.\nUK: Мені 50 років.", notes: notes) == .accepted(answer: "I'm 50 years old.", ukrainianGloss: "Мені 50 років."))
        #expect(G2ListenerModelAnswer.validate("ANSWER: I'm 51.", notes: notes) == .rejected("ungroundedNumber"))
        #expect(G2ListenerModelAnswer.validate("NONE", notes: notes) == .declined)
        #expect(G2ListenerModelAnswer.validate("I don't have that in my memory.", notes: notes) == .declined)
    }
}

// MARK: - JARVIS stage 2: G2 Personal AI → JarvisTurnPipeline

/// A `PersonalAIQuestionAnswering` double: records questions, optionally
/// holds each answer until `releaseAll()`, and records whether its work was
/// ever cancelled (R2: a timeout / stop must never cancel the pipeline).
@MainActor
final class GatedPersonalAIAnswerer: PersonalAIQuestionAnswering {
    private(set) var questions: [String] = []
    private(set) var finishedCancelled: [Bool] = []
    private var pending: [CheckedContinuation<Void, Never>] = []
    private let answer: PersonalAIQuestionAnswer?
    private let gated: Bool

    init(answer: PersonalAIQuestionAnswer?, gated: Bool = false) {
        self.answer = answer
        self.gated = gated
    }

    func answerG2Question(_ text: String) async -> PersonalAIQuestionAnswer? {
        questions.append(text)
        if gated { await withCheckedContinuation { pending.append($0) } }
        finishedCancelled.append(Task.isCancelled)
        return answer
    }

    func releaseAll() {
        let toResume = pending
        pending.removeAll()
        toResume.forEach { $0.resume() }
    }
}

/// A Personal AI answerer with a scripted answer per question; with
/// `gated`, each answer waits until the test `release`s that question.
@MainActor
final class ScriptedPersonalAIAnswerer: PersonalAIQuestionAnswering {
    private(set) var questions: [String] = []
    private let answers: [String: String]
    private let gated: Bool
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var released: Set<String> = []

    init(answers: [String: String], gated: Bool = false) {
        self.answers = answers
        self.gated = gated
    }

    convenience init(answer: String) { self.init(answers: ["": answer]) }

    func answerG2Question(_ text: String) async -> PersonalAIQuestionAnswer? {
        questions.append(text)
        if gated, !released.contains(text) {
            await withCheckedContinuation { waiting[text, default: []].append($0) }
        }
        guard let answer = answers[text] ?? answers[""] else { return nil }
        return PersonalAIQuestionAnswer(text: answer, provider: .fake)
    }

    func release(_ text: String) {
        released.insert(text)
        let toResume = waiting.removeValue(forKey: text) ?? []
        toResume.forEach { $0.resume() }
    }
}

@MainActor
@Suite("JARVIS stage 2 — G2 Personal AI is answered only by the shared turn pipeline", .serialized)
struct JarvisG2PersonalAIPipelineTests {

    private func eventually(timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(300)) }

    private func shown(_ spy: SpyGlassesTransport) async -> String {
        await spy.displayedPageSets.flatMap { $0 }.joined(separator: "\n")
    }

    private struct Rig {
        let engine: AIConversationEngine
        let recognizer: FakeOnDeviceTranscriber
        let spy: SpyGlassesTransport
        let store: AgentContextStore
        let replies: FakeSuggestedReplyGenerator
        let remote: FakeSuggestedReplyGenerator
    }

    private func rig(
        answerer: (any PersonalAIQuestionAnswering)?,
        repliesTimeout: Duration = .seconds(15),
        askPersonalAIAnswerTimeout: Duration = .seconds(35),
        glassesChatProvider: GlassesChatProvider? = nil
    ) async -> Rig {
        let recognizer = FakeOnDeviceTranscriber(locale: Locale(identifier: "en-US"))
        let router = TranscriptionProviderRouter(
            local: recognizer, cloud: NeverCalledTranscriber(),
            mode: { .onDevice }, resolveLocale: { Locale(identifier: "en-US") }
        )
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let replies = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "Hallo!", ukrainianText: "Привіт!", ordering: 0)
        ])
        let remote = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "Remote draft", ukrainianText: "Віддалена чернетка", ordering: 0)
        ])
        let engine = AIConversationEngine(
            glassesTransport: spy, transcriber: router,
            translator: ScriptedLanguageTranslator(languageCodes: ["Guten Tag": "de"], translation: "Добрий день"),
            agentContextStore: store, replyGenerator: replies,
            glassesChatProvider: glassesChatProvider,
            defaults: UserDefaults(suiteName: "JarvisG2PersonalAIPipelineTests.\(UUID().uuidString)")!,
            repliesTimeout: repliesTimeout,
            remoteReplyGenerator: remote,
            askPersonalAIAnswerTimeout: askPersonalAIAnswerTimeout,
            personalAIAnswerer: answerer
        )
        try? await Task.sleep(for: .milliseconds(100)) // navigation observer subscribed
        return Rig(engine: engine, recognizer: recognizer, spy: spy, store: store, replies: replies, remote: remote)
    }

    private func askOnG2(_ r: Rig, _ question: String) async {
        await r.spy.simulateNavigation(.askPersonalAIRequested)
        _ = await eventually { r.engine.state == .listening }
        try? await Task.sleep(for: .milliseconds(100))
        r.recognizer.emit(question)
    }

    // MARK: 2b — the old Ask AI route is gone

    @Test("2b: with no Personal AI wired, a G2 question gets the 'no answer' notice — no suggested-reply generator (local or remote) answers it")
    func noAnswererNeverFallsBackToSuggestedReplies() async throws {
        let r = await rig(answerer: nil)

        await askOnG2(r, "Яке моє хобі?")
        #expect(await eventually { await r.spy.sentTexts.contains(AIConversationEngine.askPersonalAINoAnswerFeedback) })
        #expect(await eventually { r.engine.state == .idle }, "the session ends")
        await settle()

        #expect(await r.replies.calls.isEmpty)
        #expect(await r.remote.calls.isEmpty)
        let text = await shown(r.spy)
        #expect(!text.contains("Hallo!") && !text.contains("Remote draft"))
        #expect(r.store.session.turns.map(\.originalText) == ["Яке моє хобі?"])
    }

    // MARK: R4 — one route, one generation

    @Test("R4: a G2 question is answered by the real PersonalAIService pipeline — no suggested-reply generator (local or remote) runs for it")
    func g2QuestionUsesPipelineOnly() async throws {
        let memory = InMemoryPersonalMemoryStore()
        let conversations = InMemoryPersonalAIConversationStore()
        let model = FakePersonalAIModelProvider(reply: "Ваше хобі — плавання.")
        let service = PersonalAIService(
            store: memory, contextBuilder: DefaultPersonalAIContextBuilder(store: memory),
            modelProvider: model, conversationStore: conversations
        )
        let r = await rig(answerer: service)

        await askOnG2(r, "Яке моє хобі?")
        #expect(await eventually { await shown(r.spy).contains("Ваше хобі — плавання.") })
        #expect(r.engine.state == .listening, "the session keeps listening for the next question")
        await settle()

        #expect(await model.requests.count == 1, "exactly one generation")
        #expect(await r.replies.calls.isEmpty, "the suggested-reply generator never ran for the Personal AI question")
        #expect(await r.remote.calls.isEmpty, "the remote reply pass never ran for it")
        let g2 = await conversations.loadConversation(id: PersonalAIService.g2ConversationID)
        #expect(g2.map(\.role) == [.user, .assistant], "one user message and one answer recorded")
        #expect(g2.first?.text == "Яке моє хобі?")
        #expect(await r.spy.microphoneEnabledCalls.last == true)
    }

    @Test("R4: the answer is shown through the unchanged 'Personal AI:' presentation and kept on the turn")
    func answerShownAsDirectAnswer() async throws {
        let answerer = GatedPersonalAIAnswerer(answer: PersonalAIQuestionAnswer(text: "Відповідь JARVIS.", provider: .fake))
        let r = await rig(answerer: answerer)
        await askOnG2(r, "Що я обрав для Atlas?")
        #expect(await eventually { await shown(r.spy).contains("Відповідь JARVIS.") })
        #expect(answerer.questions == ["Що я обрав для Atlas?"])
        let askTurn = r.store.session.turns.first { $0.isAskPersonalAIQuery }
        let turn = try #require(askTurn)
        #expect(turn.suggestedReplies.count == 1)
        #expect(turn.suggestedReplies.first?.isDirectAnswer == true)
        #expect(await r.replies.calls.isEmpty)
    }

    @Test("R4: an empty answer shows the honest 'no answer' notice — never a suggested-reply draft")
    func nilAnswerShowsNoAnswer() async throws {
        let answerer = GatedPersonalAIAnswerer(answer: nil)
        let r = await rig(answerer: answerer)
        await askOnG2(r, "Яке моє хобі?")
        #expect(await eventually { await r.spy.sentTexts.contains(AIConversationEngine.personalAISessionNoAnswerFeedback) })
        #expect(r.engine.state == .listening)
        #expect(await r.replies.calls.isEmpty)
        #expect(!(await shown(r.spy)).contains("Hallo!"))
    }

    // MARK: R2 — timeout / stop / late answer

    @Test("R2: past the timeout G2 says 'no answer' and the session keeps listening; the pipeline is NOT cancelled and its late answer is not shown")
    func timeoutDoesNotCancelPipelineNorShowLateAnswer() async throws {
        let answerer = GatedPersonalAIAnswerer(answer: PersonalAIQuestionAnswer(text: "Запізніла відповідь.", provider: .fake), gated: true)
        let r = await rig(answerer: answerer, repliesTimeout: .milliseconds(300), askPersonalAIAnswerTimeout: .milliseconds(300))
        await askOnG2(r, "Яке моє хобі?")
        #expect(await eventually { await r.spy.sentTexts.contains(AIConversationEngine.personalAISessionNoAnswerFeedback) })
        #expect(r.engine.state == .listening)

        answerer.releaseAll()
        await settle()
        #expect(answerer.finishedCancelled == [false], "the pipeline ran to completion, uncancelled")
        #expect(!(await shown(r.spy)).contains("Запізніла відповідь."))
        #expect(await r.replies.calls.isEmpty)
    }

    @Test("R2: stop() during generation — the pipeline still completes (uncancelled) and nothing is shown afterwards")
    func stopDoesNotCancelPipeline() async throws {
        let answerer = GatedPersonalAIAnswerer(answer: PersonalAIQuestionAnswer(text: "Після зупинки.", provider: .fake), gated: true)
        let r = await rig(answerer: answerer)
        await askOnG2(r, "Яке моє хобі?")
        #expect(await eventually { answerer.questions.count == 1 })
        await r.engine.stop()

        answerer.releaseAll()
        await settle()
        #expect(answerer.finishedCancelled == [false])
        #expect(!(await shown(r.spy)).contains("Після зупинки."))
    }

    @Test("R2: an answer from a previous session is not shown in a newer session")
    func lateAnswerNotShownInNewSession() async throws {
        let answerer = GatedPersonalAIAnswerer(answer: PersonalAIQuestionAnswer(text: "Стара відповідь.", provider: .fake), gated: true)
        let r = await rig(answerer: answerer)
        await askOnG2(r, "Перше питання?")
        #expect(await eventually { answerer.questions.count == 1 })
        await r.engine.stop()
        await r.engine.start()                       // a new (Live Translation) session
        #expect(await eventually { r.engine.state == .listening })

        answerer.releaseAll()
        await settle()
        #expect(!(await shown(r.spy)).contains("Стара відповідь."))
        #expect(r.engine.state == .listening, "the new session is untouched")
    }

    // MARK: R5 — Glasses Chat

    @Test("R5: a G2 Personal AI answer is not written to Glasses Chat")
    func personalAIAnswerNotInGlassesChat() async throws {
        let container = try ModelContainer(
            for: ChatEntity.self, MessageEntity.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let localStore = LocalGlassesChatStore(modelContainer: container)
        let provider = GlassesChatProvider(
            localStore: localStore,
            defaults: UserDefaults(suiteName: "JarvisG2GlassesChat.\(UUID().uuidString)")!
        )
        let answerer = GatedPersonalAIAnswerer(answer: PersonalAIQuestionAnswer(text: "Відповідь.", provider: .fake))
        let r = await rig(answerer: answerer, glassesChatProvider: provider)
        await askOnG2(r, "Яке моє хобі?")
        #expect(await eventually { await shown(r.spy).contains("Відповідь.") })
        await settle()

        let chat = try await provider.findOrCreateGlassesChat()
        #expect(await localStore.fetchMessages(chatID: chat.id).isEmpty)
    }

    // MARK: Live Translation stays independent

    @Test("Live Translation: an ordinary turn is translated and gets suggested replies; Personal AI is never asked")
    func liveTranslationUnchanged() async throws {
        let answerer = GatedPersonalAIAnswerer(answer: PersonalAIQuestionAnswer(text: "Не має з'явитися.", provider: .fake))
        let r = await rig(answerer: answerer)
        await r.engine.start()
        #expect(await eventually { r.engine.state == .listening })
        r.recognizer.emit("Guten Tag")

        #expect(await eventually { await shown(r.spy).contains("Добрий день") })
        #expect(await eventually { await r.replies.calls.count == 1 })
        #expect(await r.replies.calls.first?.turn.isAskPersonalAIQuery == false)
        #expect(answerer.questions.isEmpty)
        #expect(r.engine.state == .listening, "Live Translation keeps listening")
    }

    @Test("Live Translation + tap: the tapped question goes to the pipeline, translation continues afterwards")
    func tapInsideLiveTranslation() async throws {
        let answerer = GatedPersonalAIAnswerer(answer: PersonalAIQuestionAnswer(text: "Відповідь у перекладі.", provider: .fake))
        let r = await rig(answerer: answerer)
        await r.engine.start()
        #expect(await eventually { r.engine.state == .listening })
        try? await Task.sleep(for: .milliseconds(100))

        await r.spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: .milliseconds(150))
        r.recognizer.emit("Яке моє хобі?")
        #expect(await eventually { await shown(r.spy).contains("Відповідь у перекладі.") })
        #expect(answerer.questions == ["Яке моє хобі?"])
        #expect(await r.replies.calls.allSatisfy { !$0.turn.isAskPersonalAIQuery })
        #expect(r.engine.state == .listening, "a tap inside Live Translation does not end it")

        r.recognizer.emit("Guten Tag")
        #expect(await eventually { await shown(r.spy).contains("Добрий день") })
    }
}

// MARK: - G2 Personal AI answer shows automatically (no double tap)

/// Physical report: a G2 Personal AI answer appeared only after a double tap.
/// One code path that produced exactly that: `displayReplyRegion`'s "while
/// browsing history, skip the send" guard also held back the answer the
/// wearer had explicitly asked for, and only the double tap's `returnToLive`
/// redisplayed it. Now a current Ask AI answer is shown at once and the
/// display returns to live; ordinary turns keep the browsing rule.
@MainActor
@Suite("AIConversationEngine — Personal AI answer shows on G2 without a double tap", .serialized)
struct AskPersonalAIAutoShowTests {

    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "AskPersonalAIAutoShowTests.\(UUID().uuidString)")!
    }

    private func eventually(timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(300)) }

    private func engine(_ answerer: any PersonalAIQuestionAnswering) -> (AIConversationEngine, ManualContinuousTranscriber, SpyGlassesTransport) {
        let transcriber = ManualContinuousTranscriber()
        let spy = SpyGlassesTransport()
        let engine = AIConversationEngine(
            glassesTransport: spy, transcriber: transcriber,
            translator: ScriptedLanguageTranslator(languageCodes: ["Guten Tag": "de", "Wie geht's": "de", "Bis bald": "de"], translation: "Добрий день"),
            agentContextStore: AgentContextStore(), replyGenerator: FakeSuggestedReplyGenerator(),
            defaults: defaults(), personalAIAnswerer: answerer
        )
        return (engine, transcriber, spy)
    }

    /// Live Translation running, two phrases translated, then the wearer
    /// swipes back into history — the case that used to need a double tap.
    private func browsingHistory(_ engine: AIConversationEngine, _ transcriber: ManualContinuousTranscriber, _ spy: SpyGlassesTransport) async {
        await engine.start()
        await settle()
        await transcriber.emit("Guten Tag")
        await transcriber.emit("Wie geht's")
        await settle()
        await spy.simulateNavigation(.pageChanged(index: 3))
        await settle()
    }

    private func setsShowing(_ text: String, _ spy: SpyGlassesTransport) async -> Int {
        await spy.displayedPageSets.filter { $0.joined(separator: "\n").contains(text) }.count
    }

    private func ask(_ question: String, _ transcriber: ManualContinuousTranscriber, _ spy: SpyGlassesTransport) async {
        await spy.simulateNavigation(.askPersonalAIRequested)
        await settle()
        await transcriber.emit(question)
    }

    @Test("while browsing history: the answer is shown once, at once, and the display is live again")
    func answerShownWhileBrowsing() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answer: "Ваше хобі — плавання.")
        let (engine, transcriber, spy) = engine(answerer)
        await browsingHistory(engine, transcriber, spy)
        #expect(!engine.followLive, "precondition: browsing history")

        await ask("Яке моє хобі?", transcriber, spy)
        #expect(await eventually { await setsShowing("Ваше хобі — плавання.", spy) == 1 }, "shown without a double tap")
        #expect(engine.followLive, "the display is live again")
        await settle()
        #expect(await setsShowing("Ваше хобі — плавання.", spy) == 1, "shown exactly once")
        let last = await spy.displayedPageSets.last ?? []
        #expect(last.first?.contains("Ваше хобі — плавання.") == true, "the answer is the first page")
    }

    @Test("ordinary speech while browsing history still never takes over the screen")
    func ordinarySpeechStillHeldWhileBrowsing() async throws {
        let (engine, transcriber, spy) = engine(ScriptedPersonalAIAnswerer(answer: "x"))
        await browsingHistory(engine, transcriber, spy)
        let before = await spy.displayedPageSets.count
        await transcriber.emit("Bis bald")
        await settle()
        #expect(await spy.displayedPageSets.count == before, "the other person's phrase must not yank the display")
        #expect(!engine.followLive)
    }

    @Test("an answer that lands after the session ended is never shown in the next session")
    func lateAnswerNotShownInNewSession() async throws {
        let gated = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі?": "Стара відповідь."], gated: true)
        let (engine, transcriber, spy) = engine(gated)
        await browsingHistory(engine, transcriber, spy)
        await ask("Яке моє хобі?", transcriber, spy)
        #expect(await eventually { gated.questions == ["Яке моє хобі?"] })
        await engine.stop()
        await engine.start()
        await settle()
        gated.release("Яке моє хобі?")
        await settle()
        #expect(await setsShowing("Стара відповідь.", spy) == 0)
    }

    @Test("two questions in a row while browsing: each answer shows in turn, once")
    func twoQuestionsInTurn() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Перше питання?": "Відповідь один.", "Друге питання?": "Відповідь два."])
        let (engine, transcriber, spy) = engine(answerer)
        await browsingHistory(engine, transcriber, spy)

        await ask("Перше питання?", transcriber, spy)
        #expect(await eventually { await setsShowing("Відповідь один.", spy) == 1 })

        await spy.simulateNavigation(.pageChanged(index: 3))   // browsing again
        await settle()
        await ask("Друге питання?", transcriber, spy)
        #expect(await eventually { await setsShowing("Відповідь два.", spy) == 1 })
        #expect(engine.followLive)
        await settle()
        #expect(await setsShowing("Відповідь один.", spy) == 1)
        let last = (await spy.displayedPageSets.last ?? []).joined(separator: "\n")
        #expect(last.contains("Відповідь два.") && !last.contains("Відповідь один."))
    }

    @Test("a long answer is paged: several pages, the first starts the answer")
    func longAnswerIsPaged() async throws {
        let long = (1...40).map { "Речення номер \($0) довгої відповіді Personal AI." }.joined(separator: " ")
        let (engine, transcriber, spy) = engine(ScriptedPersonalAIAnswerer(answer: long))
        await browsingHistory(engine, transcriber, spy)
        await ask("Розкажи детально?", transcriber, spy)
        #expect(await eventually { await spy.displayedPageSets.last?.first?.contains("Речення номер 1 ") == true })
        let pages = await spy.displayedPageSets.last ?? []
        #expect(pages.count > 1, "a long answer spans several swipeable pages")
        #expect(pages.joined(separator: " ").contains("Речення номер 40"))
        #expect(engine.followLive)
    }

    @Test("no answer while browsing: the note is shown and the display is live again")
    func noAnswerWhileBrowsing() async throws {
        let (engine, transcriber, spy) = engine(ScriptedPersonalAIAnswerer(answers: [:]))
        await browsingHistory(engine, transcriber, spy)
        await ask("Щось невідоме?", transcriber, spy)
        #expect(await eventually { await spy.sentTexts.contains(AIConversationEngine.askPersonalAINoAnswerFeedback) })
        #expect(engine.followLive)
    }
}

// MARK: - G2 Personal AI only: one tap, stable answers (2026-12-01)

/// Acceptance suite for "Personal AI only + single tap + stable answers".
///
/// Path exercised: G2 tap event (`askPersonalAIRequested`, what
/// `MentraGlassesTransport` broadcasts for the SDK's `single_tap`) → the
/// real engine session/arm logic → the real `TranscriptionProviderRouter`
/// (question-locale switch) → the answerer → G2 display. Where the answer
/// itself matters, the answerer is the real `PersonalAIService` +
/// `JarvisTurnPipeline`. NOT covered (needs the physical G2): the SDK's
/// BLE decoding of the tap and `MentraGlassesTransport`'s gesture mapping.
@MainActor
@Suite("G2 Personal AI only — one tap, one answer, stable outcomes", .serialized)
struct G2PersonalAIOneTapAcceptanceTests {

    private func eventually(timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    private func settle(_ ms: Int = 300) async { try? await Task.sleep(for: .milliseconds(ms)) }

    private struct Rig {
        let engine: AIConversationEngine
        let recognizer: FakeOnDeviceTranscriber
        let spy: SpyGlassesTransport
        let store: AgentContextStore
        let replies: FakeSuggestedReplyGenerator
        let remote: FakeSuggestedReplyGenerator
    }

    private func rig(
        answerer: (any PersonalAIQuestionAnswering)?,
        repliesTimeout: Duration = .seconds(15),
        askPersonalAIArmTimeout: Duration = .seconds(10),
        askPersonalAIAnswerTimeout: Duration = .seconds(35),
        continuationWindow: Duration = .milliseconds(1000),
        idleTimeout: Duration = .seconds(30)
    ) async -> Rig {
        let recognizer = FakeOnDeviceTranscriber(locale: Locale(identifier: "en-US"))
        let router = TranscriptionProviderRouter(
            local: recognizer, cloud: NeverCalledTranscriber(),
            mode: { .onDevice }, resolveLocale: { Locale(identifier: "en-US") }
        )
        let spy = SpyGlassesTransport()
        let store = AgentContextStore()
        let replies = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "Suggested draft", ukrainianText: "Запропонована чернетка", ordering: 0)
        ])
        let remote = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "Remote draft", ukrainianText: "Віддалена чернетка", ordering: 0)
        ])
        let engine = AIConversationEngine(
            glassesTransport: spy, transcriber: router,
            translator: ScriptedLanguageTranslator(languageCodes: ["Guten Tag": "de"], translation: "Добрий день"),
            agentContextStore: store, replyGenerator: replies,
            defaults: UserDefaults(suiteName: "G2PersonalAIOneTap.\(UUID().uuidString)")!,
            repliesTimeout: repliesTimeout,
            remoteReplyGenerator: remote,
            askPersonalAIArmTimeout: askPersonalAIArmTimeout,
            askPersonalAIAnswerTimeout: askPersonalAIAnswerTimeout,
            askPersonalAIQuestionContinuationWindow: continuationWindow,
            personalAIAnswerer: answerer,
            personalAISessionIdleTimeout: idleTimeout
        )
        try? await Task.sleep(for: .milliseconds(100)) // navigation observer subscribed
        return Rig(engine: engine, recognizer: recognizer, spy: spy, store: store, replies: replies, remote: remote)
    }

    /// ONE tap, then the question — nothing else from the wearer.
    private func tapAndAsk(_ r: Rig, _ question: String) async {
        await r.spy.simulateNavigation(.askPersonalAIRequested)
        _ = await eventually { r.engine.state == .listening }
        try? await Task.sleep(for: .milliseconds(100))
        r.recognizer.emit(question)
    }

    private func everything(_ spy: SpyGlassesTransport) async -> String {
        await spy.displayedPageSets.flatMap { $0 }.joined(separator: "\n")
    }

    private func lastScreen(_ spy: SpyGlassesTransport) async -> String {
        await spy.displayedPageSets.last?.first ?? ""
    }

    private func pipeline(_ model: any PersonalAIModelProviding, memory: InMemoryPersonalMemoryStore = InMemoryPersonalMemoryStore()) -> (PersonalAIService, InMemoryPersonalAIConversationStore) {
        let conversations = InMemoryPersonalAIConversationStore()
        let service = PersonalAIService(
            store: memory, contextBuilder: DefaultPersonalAIContextBuilder(store: memory),
            modelProvider: model, conversationStore: conversations
        )
        return (service, conversations)
    }

    // 1 + 2 + 3 + 4

    @Test("1–4: one tap → exactly one Personal AI request through the real pipeline → answer shown on G2 with no second tap; no other generator runs")
    func oneTapOneRequestAutoShownPersonalAIOnly() async throws {
        let model = FakePersonalAIModelProvider(reply: "Твоє хобі — плавання.")
        let (service, conversations) = pipeline(model)
        let r = await rig(answerer: service)

        await tapAndAsk(r, "Яке моє хобі?")
        #expect(await eventually { await lastScreen(r.spy).contains("Твоє хобі — плавання.") }, "shown after ONE tap")
        #expect(r.engine.state == .listening, "the session keeps listening for the next question")
        await settle()

        // The rig sent exactly one `.askPersonalAIRequested` and no
        // `.returnToLiveRequested` (double tap) — the answer above was shown
        // without either.
        #expect(await model.requests.count == 1, "exactly one generation")
        #expect(await r.replies.calls.isEmpty, "suggested replies / Live Assistant answerer never ran")
        #expect(await r.remote.calls.isEmpty, "the remote reply pass never ran")
        let g2 = await conversations.loadConversation(id: PersonalAIService.g2ConversationID)
        #expect(g2.map(\.role) == [.user, .assistant], "one question, one answer in the shared Personal AI history")
        #expect(await lastScreen(r.spy).contains("Твоє хобі — плавання."), "nothing replaced the answer — no 'Personal AI…' cue on re-arm")
        #expect(!(await everything(r.spy)).contains("draft"))
        let notes = await r.spy.sentTexts
        #expect(!notes.contains(AIConversationEngine.askPersonalAINoAnswerFeedback) && !notes.contains(AIConversationEngine.askPersonalAINoQuestionFeedback))
    }

    @Test("3: a tap inside Live Translation is also answered only by Personal AI")
    func tapInsideLiveTranslationPersonalAIOnly() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі?": "Плавання."])
        let r = await rig(answerer: answerer)
        await r.engine.start()
        #expect(await eventually { r.engine.state == .listening })
        try? await Task.sleep(for: .milliseconds(100))
        await r.spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: .milliseconds(150))
        r.recognizer.emit("Яке моє хобі?")

        #expect(await eventually { await lastScreen(r.spy).contains("Плавання.") })
        #expect(answerer.questions == ["Яке моє хобі?"])
        #expect(await r.replies.calls.allSatisfy { !$0.turn.isAskPersonalAIQuery })
        #expect(await r.remote.calls.allSatisfy { !$0.turn.isAskPersonalAIQuery })
    }

    // 5

    @Test("5: two questions in a row after ONE tap get their own two answers, in order — no second tap")
    func twoSequentialQuestions() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Перше питання?": "Відповідь один.", "Друге питання?": "Відповідь два."])
        let r = await rig(answerer: answerer)

        await tapAndAsk(r, "Перше питання?")
        #expect(await eventually { await lastScreen(r.spy).contains("Відповідь один.") })
        #expect(r.engine.state == .listening)

        r.recognizer.emit("Друге питання?")   // no tap
        #expect(await eventually { await lastScreen(r.spy).contains("Відповідь два.") })
        await settle()

        #expect(answerer.questions == ["Перше питання?", "Друге питання?"], "one request per question")
        #expect(!(await lastScreen(r.spy)).contains("Відповідь один."))
        #expect(await r.spy.sentTexts.filter { $0 == "Personal AI…" }.count == 1, "the arm cue only for the one tap, never over an answer")
        #expect(await r.replies.calls.isEmpty)
        #expect(await r.remote.calls.isEmpty)
    }

    // Continuous Personal AI session

    @Test("continuous: with no new question the session ends by itself after the idle timeout — silently, the last answer stays on G2")
    func continuousIdleEndsSilently() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі?": "Плавання."])
        let r = await rig(answerer: answerer, idleTimeout: .milliseconds(300))

        await tapAndAsk(r, "Яке моє хобі?")
        #expect(await eventually { await lastScreen(r.spy).contains("Плавання.") })
        #expect(await eventually { r.engine.state == .idle }, "idle timeout ends the session")
        #expect(await r.spy.microphoneEnabledCalls.last == false, "microphone off")
        #expect(await lastScreen(r.spy).contains("Плавання."), "the answer stays on G2")
        let notes = await r.spy.sentTexts
        #expect(!notes.contains(AIConversationEngine.askPersonalAINoQuestionFeedback), "no 'no question heard' over the answer")
    }

    @Test("continuous: the idle timeout never ends the session while an answer is still being generated")
    func continuousIdleWaitsForAnswer() async throws {
        let answerer = GatedPersonalAIAnswerer(answer: PersonalAIQuestionAnswer(text: "Повільна відповідь.", provider: .fake), gated: true)
        let r = await rig(answerer: answerer, askPersonalAIAnswerTimeout: .seconds(5), idleTimeout: .milliseconds(200))

        await tapAndAsk(r, "Яке моє хобі?")
        #expect(await eventually { answerer.questions.count == 1 })
        try? await Task.sleep(for: .milliseconds(700))     // well past the idle timeout
        #expect(r.engine.state == .listening, "still open while the answer is generated")
        answerer.releaseAll()
        #expect(await eventually { await lastScreen(r.spy).contains("Повільна відповідь.") }, "the answer is shown")
        #expect(await eventually { r.engine.state == .idle }, "then the idle timeout ends the session")
    }

    @Test("continuous: a tap during a Personal AI session starts nothing new — one session, one request per question")
    func continuousTapDuringSessionIgnored() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Перше питання?": "Один.", "Друге питання?": "Два."])
        let r = await rig(answerer: answerer)

        await tapAndAsk(r, "Перше питання?")
        #expect(await eventually { await lastScreen(r.spy).contains("Один.") })
        await r.spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(await lastScreen(r.spy).contains("Один."), "the tap does not put 'Personal AI…' over the answer")
        r.recognizer.emit("Друге питання?")
        #expect(await eventually { await lastScreen(r.spy).contains("Два.") })
        await settle()
        #expect(answerer.questions == ["Перше питання?", "Друге питання?"])
        #expect(await r.spy.microphoneEnabledCalls.filter { $0 }.count == 1, "one session")
    }

    // 6

    @Test("6: after a timeout, the first question's late answer never replaces the second question's answer")
    func lateAnswerAfterTimeoutNeverOverwritesNewer() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Перше питання?": "Стара відповідь.", "Друге питання?": "Нова відповідь."], gated: true)
        let r = await rig(answerer: answerer, askPersonalAIAnswerTimeout: .milliseconds(300))

        await tapAndAsk(r, "Перше питання?")
        #expect(await eventually { await r.spy.sentTexts.contains(AIConversationEngine.personalAISessionNoAnswerFeedback) })
        #expect(r.engine.state == .listening)

        answerer.release("Друге питання?")
        r.recognizer.emit("Друге питання?")   // no tap
        #expect(await eventually { await lastScreen(r.spy).contains("Нова відповідь.") })

        answerer.release("Перше питання?")
        await settle()
        #expect(!(await everything(r.spy)).contains("Стара відповідь."))
        #expect(await lastScreen(r.spy).contains("Нова відповідь."))
    }

    @Test("6: inside Live Translation, an earlier question's slower answer is never shown once a newer question was asked")
    func earlierSlowAnswerNotShownAfterNewerQuestion() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Перше питання?": "Стара відповідь.", "Друге питання?": "Нова відповідь."], gated: true)
        let r = await rig(answerer: answerer)
        await r.engine.start()
        #expect(await eventually { r.engine.state == .listening })
        try? await Task.sleep(for: .milliseconds(100))

        await r.spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: .milliseconds(150))
        r.recognizer.emit("Перше питання?")
        #expect(await eventually { answerer.questions == ["Перше питання?"] })

        await r.spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: .milliseconds(150))
        r.recognizer.emit("Друге питання?")
        #expect(await eventually { answerer.questions == ["Перше питання?", "Друге питання?"] })

        answerer.release("Перше питання?")     // the OLDER answer lands first
        await settle()
        #expect(!(await everything(r.spy)).contains("Стара відповідь."), "an answer to a question that is no longer the newest is not shown")

        answerer.release("Друге питання?")
        #expect(await eventually { await lastScreen(r.spy).contains("Нова відповідь.") })
        await settle()
        #expect(!(await everything(r.spy)).contains("Стара відповідь."))
    }

    @Test("stable: an answer that takes longer than the reply timeout (15–20 s class) is still shown — not dropped while it was saved to history")
    func slowAnswerWithinDeadlineIsShown() async throws {
        let answerer = GatedPersonalAIAnswerer(answer: PersonalAIQuestionAnswer(text: "Повільна, але правильна.", provider: .fake), gated: true)
        let r = await rig(answerer: answerer, repliesTimeout: .milliseconds(100), askPersonalAIAnswerTimeout: .seconds(5))

        await tapAndAsk(r, "Яке моє хобі?")
        #expect(await eventually { answerer.questions.count == 1 })
        try? await Task.sleep(for: .milliseconds(600))    // well past repliesTimeout
        answerer.releaseAll()

        #expect(await eventually { await lastScreen(r.spy).contains("Повільна, але правильна.") })
        #expect(!(await r.spy.sentTexts).contains(AIConversationEngine.askPersonalAINoAnswerFeedback))
    }

    // 7

    @Test("7: a generation failure shows the honest 'no answer' note — no template or random text")
    func generationFailureShowsNoAnswer() async throws {
        let (service, _) = pipeline(FakePersonalAIModelProvider(error: FakePersonalAIError(message: "provider down")))
        let r = await rig(answerer: service)

        await tapAndAsk(r, "Яке моє хобі?")
        #expect(await eventually { await r.spy.sentTexts.contains(AIConversationEngine.personalAISessionNoAnswerFeedback) })
        #expect(r.engine.state == .listening)
        await settle()

        let pages = await r.spy.displayedPageSets.flatMap { $0 }
        #expect(pages.isEmpty, "no answer page of any kind was rendered: \(pages)")
        let texts = await r.spy.sentTexts
        let allowed: Set<String> = [AIConversationEngine.personalAIIdlePrompt, "Personal AI…", AIConversationEngine.personalAISessionNoAnswerFeedback]
        #expect(texts.allSatisfy { allowed.contains($0) }, "only the arm cue and the honest note reached G2: \(texts)")
        #expect(await r.replies.calls.isEmpty)
        #expect(await r.remote.calls.isEmpty)
    }

    // 8

    @Test("8: a fact that is not in memory is never invented — the real pipeline says it does not know")
    func missingFactNotInvented() async throws {
        let heuristicOnly = FallbackPersonalAIModelProvider(tiers: [.init(.heuristic, HeuristicPersonalAIModelProvider())])
        let (service, _) = pipeline(heuristicOnly)
        let r = await rig(answerer: service)

        await tapAndAsk(r, "Яке моє хобі?")
        #expect(await eventually { await lastScreen(r.spy).contains("Я ще не маю цього в пам'яті") })
        await settle()
        let answer = await lastScreen(r.spy)
        #expect(answer.contains("Я ще не маю цього в пам'яті"), "honest not-in-memory answer, got: \(answer)")
        #expect(!(await everything(r.spy)).contains("draft"))
    }

    // 9

    @Test("9: a repeated tap (bounce or impatient second tap) never creates a duplicate request")
    func repeatedTapNoDuplicate() async throws {
        let answerer = GatedPersonalAIAnswerer(answer: PersonalAIQuestionAnswer(text: "Одна відповідь.", provider: .fake), gated: true)
        let r = await rig(answerer: answerer)

        // Two taps back to back while idle: one session, one microphone start.
        await r.spy.simulateNavigation(.askPersonalAIRequested)
        await r.spy.simulateNavigation(.askPersonalAIRequested)
        _ = await eventually { r.engine.state == .listening }
        try? await Task.sleep(for: .milliseconds(150))
        r.recognizer.emit("Яке моє хобі?")
        #expect(await eventually { answerer.questions.count == 1 })

        // Another tap while the answer is being generated.
        await r.spy.simulateNavigation(.askPersonalAIRequested)
        await settle()
        r.recognizer.emit("Яке моє хобі?")   // even repeated speech is not a second question
        await settle()
        #expect(answerer.questions.count == 1, "exactly one request")

        answerer.releaseAll()
        #expect(await eventually { await lastScreen(r.spy).contains("Одна відповідь.") })
        await settle()
        #expect(await r.spy.displayedPageSets.filter { $0.joined().contains("Одна відповідь.") }.count == 1, "shown exactly once")
        #expect(await r.spy.microphoneEnabledCalls.filter { $0 }.count == 1, "the session was started once")
    }

    // 10

    @Test("10: a multi-page answer is shown from its first page, every page reachable")
    func multiPageAnswer() async throws {
        let long = (1...40).map { "Речення номер \($0) довгої відповіді." }.joined(separator: " ")
        let r = await rig(answerer: ScriptedPersonalAIAnswerer(answer: long))

        await tapAndAsk(r, "Розкажи детально?")
        #expect(await eventually { await lastScreen(r.spy).contains("Речення номер 1 ") })
        let pages = await r.spy.displayedPageSets.last ?? []
        #expect(pages.count > 1)
        #expect(pages.first?.hasPrefix("Personal AI:") == true)
        #expect(pages.joined(separator: " ").contains("Речення номер 40"))
    }

    // Tap with no question

    @Test("a tap with no question afterwards ends with a clear note — never 'Personal AI…' left on screen")
    func tapWithoutQuestionShowsNote() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answer: "x")
        let r = await rig(answerer: answerer, askPersonalAIArmTimeout: .milliseconds(200))

        await r.spy.simulateNavigation(.askPersonalAIRequested)
        #expect(await eventually { r.engine.state == .listening })
        #expect(await eventually { await r.spy.sentTexts.last == AIConversationEngine.askPersonalAINoQuestionFeedback })
        #expect(await eventually { r.engine.state == .idle })
        #expect(answerer.questions.isEmpty)

        // The next single tap works normally.
        await tapAndAsk(r, "Яке моє хобі?")
        #expect(await eventually { await lastScreen(r.spy).contains("x") })
    }

    // MARK: Question fragments joined (a pause inside the question)

    @Test("fragments: a question split by a pause is sent to Personal AI as ONE question")
    func pausedQuestionJoined() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Скажи мені яке моє хобі": "Плавання."])
        let r = await rig(answerer: answerer)

        await tapAndAsk(r, "Скажи мені")
        try? await Task.sleep(for: .milliseconds(300))      // pause, then the rest
        r.recognizer.emit("яке моє хобі")

        #expect(await eventually { await lastScreen(r.spy).contains("Плавання.") })
        #expect(answerer.questions == ["Скажи мені яке моє хобі"], "one request with the whole question")
        let askTurns = r.store.session.turns.filter(\.isAskPersonalAIQuery)
        #expect(askTurns.map(\.originalText) == ["Скажи мені яке моє хобі"])
    }

    @Test("fragments: speech that resumes inside the window is waited for, even if its final comes after the window")
    func resumedSpeechIsWaitedFor() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Нагадай яке моє хобі": "Плавання."])
        let r = await rig(answerer: answerer, continuationWindow: .milliseconds(300))

        await tapAndAsk(r, "Нагадай")
        try? await Task.sleep(for: .milliseconds(150))
        r.recognizer.emitPartial("яке")                       // speech resumed inside the window
        try? await Task.sleep(for: .milliseconds(700))      // its final lands well after the window
        #expect(answerer.questions.isEmpty, "nothing sent while the question is still being spoken")
        r.recognizer.emit("яке моє хобі")

        #expect(await eventually { answerer.questions == ["Нагадай яке моє хобі"] })
        #expect(await eventually { await lastScreen(r.spy).contains("Плавання.") })
    }

    @Test("fragments: a single fragment is sent once, unchanged, after the short window")
    func singleFragmentSentAfterWindow() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі": "Плавання."])
        let r = await rig(answerer: answerer, continuationWindow: .milliseconds(300))

        await tapAndAsk(r, "Яке моє хобі")
        try? await Task.sleep(for: .milliseconds(100))
        #expect(answerer.questions.isEmpty, "still inside the window")
        #expect(await eventually { await lastScreen(r.spy).contains("Плавання.") })
        await settle()
        #expect(answerer.questions == ["Яке моє хобі"])
    }

    @Test("fragments: a fragment ending in '?' is a complete question — sent without waiting")
    func questionMarkSentImmediately() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі?": "Плавання."])
        let r = await rig(answerer: answerer, continuationWindow: .seconds(10))

        await tapAndAsk(r, "Яке моє хобі?")
        #expect(await eventually(timeout: .seconds(2)) { await lastScreen(r.spy).contains("Плавання.") })
        #expect(answerer.questions == ["Яке моє хобі?"])
    }

    @Test("fragments: speech after the window is NOT added to the question already sent — it is the next question")
    func speechAfterWindowNotJoined() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі": "Плавання.", "а ще щось": "Друга відповідь."])
        let r = await rig(answerer: answerer, continuationWindow: .milliseconds(200))

        await tapAndAsk(r, "Яке моє хобі")
        #expect(await eventually { await lastScreen(r.spy).contains("Плавання.") })
        r.recognizer.emit("а ще щось")
        #expect(await eventually { await lastScreen(r.spy).contains("Друга відповідь.") })
        #expect(answerer.questions == ["Яке моє хобі", "а ще щось"], "two separate requests; nothing joined to the first")
    }

    @Test("fragments: stop() while fragments are being collected sends nothing")
    func stopDuringCollectionSendsNothing() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answer: "x")
        let r = await rig(answerer: answerer, continuationWindow: .milliseconds(400))

        await tapAndAsk(r, "Скажи мені")
        try? await Task.sleep(for: .milliseconds(100))
        await r.engine.stop()
        await settle(700)
        #expect(answerer.questions.isEmpty)
        #expect(r.store.session.turns.filter(\.isAskPersonalAIQuery).isEmpty)
    }

    // MARK: Live Translation — root-cause reproductions (2026-12-01)

    @Test("LT double-tap root cause: a partial of speech that never becomes a turn must not leave the answer hidden — it comes back with no double tap")
    func droppedUtterancePartialDoesNotHideAnswer() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі?": "Твоє хобі — плавання."])
        let r = await rig(answerer: answerer)
        await r.engine.start()
        #expect(await eventually { r.engine.state == .listening })
        try? await Task.sleep(for: .milliseconds(100))
        await r.spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: .milliseconds(150))
        r.recognizer.emit("Яке моє хобі?")
        #expect(await eventually { await lastScreen(r.spy).contains("Твоє хобі — плавання.") })

        // Then: some speech whose partial reaches G2, but whose final is
        // dropped (language undetectable / Ukrainian / duplicate) — no turn.
        r.recognizer.emitPartial("ммм так от")
        let partialShown = await eventually { await lastScreen(r.spy).contains("ммм так от") }
        try #require(partialShown, "precondition: the provisional page replaced the answer")
        r.recognizer.emit("ммм так от")

        #expect(await eventually { await lastScreen(r.spy).contains("Твоє хобі — плавання.") }, "the answer is back on G2 without a double tap")
    }

    @Test("LT wrong-answer root cause: the tail of the other person's phrase, still being spoken at the tap, is never taken as the question")
    func preTapTailNotTakenAsQuestion() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі?": "Плавання."])
        let r = await rig(answerer: answerer, continuationWindow: .milliseconds(300))
        await r.engine.start()
        #expect(await eventually { r.engine.state == .listening })
        try? await Task.sleep(for: .milliseconds(100))

        r.recognizer.emitPartial("Guten Tag wie")          // the other person is mid-phrase
        try? await Task.sleep(for: .milliseconds(100))
        await r.spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: .milliseconds(100))
        r.recognizer.emitPartial("гейт")                    // the rest of THEIR phrase, now in the question language
        try? await Task.sleep(for: .milliseconds(100))
        r.recognizer.emit("гейт іс")
        await settle(450)
        #expect(answerer.questions.isEmpty, "the other person's words were taken as the question: \(answerer.questions)")

        r.recognizer.emit("Яке моє хобі?")                  // the wearer's real question
        #expect(await eventually { answerer.questions == ["Яке моє хобі?"] })
        #expect(await eventually { await lastScreen(r.spy).contains("Плавання.") })
    }

    // MARK: Live Translation acceptance (1–9)

    /// Live Translation running, then ONE tap — the rig's single entry.
    private func startLiveTranslation(_ r: Rig) async {
        await r.engine.start()
        _ = await eventually { r.engine.state == .listening }
        try? await Task.sleep(for: .milliseconds(100))
    }

    private func tapInLiveTranslation(_ r: Rig, _ fragments: [String], pause: Duration = .milliseconds(250)) async {
        await r.spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: .milliseconds(150))
        for (i, fragment) in fragments.enumerated() {
            if i > 0 { try? await Task.sleep(for: pause) }
            r.recognizer.emit(fragment)
        }
    }

    @Test("LT 1–3: one tap → one Personal AI request (real pipeline) → that question's answer appears with no second tap")
    func ltOneTapOneRequestAutoShown() async throws {
        let model = FakePersonalAIModelProvider(reply: "Твоє хобі — плавання.")
        let (service, conversations) = pipeline(model)
        let r = await rig(answerer: service)
        await startLiveTranslation(r)

        await tapInLiveTranslation(r, ["Яке моє хобі?"])
        #expect(await eventually { await lastScreen(r.spy).contains("Твоє хобі — плавання.") }, "shown after one tap")
        await settle()
        #expect(await model.requests.count == 1, "one generation")
        #expect(await model.lastRequest?.userMessage == "Яке моє хобі?", "generated for exactly this question")
        let g2 = await conversations.loadConversation(id: PersonalAIService.g2ConversationID)
        #expect(g2.map(\.text) == ["Яке моє хобі?", "Твоє хобі — плавання."])
        #expect(await r.replies.calls.allSatisfy { !$0.turn.isAskPersonalAIQuery }, "no suggested-reply generator for the question")
        #expect(await r.remote.calls.allSatisfy { !$0.turn.isAskPersonalAIQuery })
        #expect(r.engine.state == .listening, "Live Translation keeps running")
    }

    @Test("LT 5: two questions in a row are never mixed — each answer belongs to its own question")
    func ltTwoQuestionsNotMixed() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі?": "Плавання.", "Де я живу?": "У Львові."])
        let r = await rig(answerer: answerer)
        await startLiveTranslation(r)

        await tapInLiveTranslation(r, ["Яке моє хобі?"])
        #expect(await eventually { await lastScreen(r.spy).contains("Плавання.") })
        await tapInLiveTranslation(r, ["Де я живу?"])
        #expect(await eventually { await lastScreen(r.spy).contains("У Львові.") })
        await settle()
        #expect(answerer.questions == ["Яке моє хобі?", "Де я живу?"])
        let asks = r.store.session.turns.filter(\.isAskPersonalAIQuery)
        #expect(asks.map(\.originalText) == ["Яке моє хобі?", "Де я живу?"])
        #expect(asks.map { $0.suggestedReplies.first?.originalLanguageText } == ["Плавання.", "У Львові."], "each answer stored on its own question")
        #expect(!(await lastScreen(r.spy)).contains("Плавання."))
    }

    @Test("LT 6: a question split by a pause is joined and asked once")
    func ltFragmentsJoined() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Скажи мені яке моє хобі": "Плавання."])
        let r = await rig(answerer: answerer)
        await startLiveTranslation(r)

        await tapInLiveTranslation(r, ["Скажи мені", "яке моє хобі"], pause: .milliseconds(300))
        #expect(await eventually { await lastScreen(r.spy).contains("Плавання.") })
        #expect(answerer.questions == ["Скажи мені яке моє хобі"])
        #expect(await r.replies.calls.allSatisfy { !$0.turn.isAskPersonalAIQuery })
    }

    @Test("LT 6: after the question, the other person's next phrase is translated as before — not joined into the question")
    func ltNextPhraseAfterWindowTranslated() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі": "Плавання."])
        let r = await rig(answerer: answerer, continuationWindow: .milliseconds(300))
        await startLiveTranslation(r)

        await tapInLiveTranslation(r, ["Яке моє хобі"])
        #expect(await eventually { answerer.questions == ["Яке моє хобі"] })
        r.recognizer.emit("Guten Tag")
        #expect(await eventually { await everything(r.spy).contains("Добрий день") })
        #expect(answerer.questions == ["Яке моє хобі"])
    }

    @Test("LT 7: an incomplete question (a lone word) gets the honest note — no answer about something else")
    func ltIncompleteQuestionNotAnswered() async throws {
        let model = FakePersonalAIModelProvider(reply: "Відповідь на іншу тему.")
        let (service, _) = pipeline(model)
        let r = await rig(answerer: service, continuationWindow: .milliseconds(300))
        await startLiveTranslation(r)

        await tapInLiveTranslation(r, ["Скажи"])
        #expect(await eventually { await r.spy.sentTexts.last == AIConversationEngine.askPersonalAIIncompleteQuestionFeedback })
        await settle()
        #expect(await model.requests.isEmpty, "a fragment is never sent to Personal AI")
        #expect(!(await everything(r.spy)).contains("Відповідь на іншу тему."))
        #expect(r.engine.state == .listening)
    }

    @Test("7: in a Personal AI session too, a lone word is not answered — the note is shown and the next question needs no tap")
    func paIncompleteQuestionNotAnswered() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answer: "Відповідь.")
        let r = await rig(answerer: answerer, continuationWindow: .milliseconds(300))
        await tapAndAsk(r, "Hello")
        #expect(await eventually { await r.spy.sentTexts.last == AIConversationEngine.personalAISessionIncompleteQuestionFeedback })
        #expect(answerer.questions.isEmpty)
        #expect(r.engine.state == .listening)
        try? await Task.sleep(for: .milliseconds(100))
        r.recognizer.emit("Яке моє хобі?")   // no tap
        #expect(await eventually { answerer.questions == ["Яке моє хобі?"] })
    }

    @Test("7: the incomplete-question rule — a lone word; two words or an explicit '?' is a question")
    func incompleteQuestionRule() {
        #expect(AIConversationEngine.isIncompleteAskPersonalAIQuestion("Скажи", completedBy: "pauseEnded"))
        #expect(AIConversationEngine.isIncompleteAskPersonalAIQuestion("Hello", completedBy: "pauseEnded"))
        #expect(AIConversationEngine.isIncompleteAskPersonalAIQuestion("Скажи", completedBy: "continuationCapped"))
        #expect(!AIConversationEngine.isIncompleteAskPersonalAIQuestion("Яке моє хобі", completedBy: "continuationCapped"), "a collected question is sent even if other speech goes on")
        #expect(!AIConversationEngine.isIncompleteAskPersonalAIQuestion("Яке моє хобі", completedBy: "pauseEnded"))
        #expect(!AIConversationEngine.isIncompleteAskPersonalAIQuestion("Погода?", completedBy: "questionMark"))
    }

    @Test("LT 8: a bounced or repeated tap while asking never creates a duplicate request")
    func ltRepeatedTapNoDuplicate() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі?": "Плавання."], gated: true)
        let r = await rig(answerer: answerer)
        await startLiveTranslation(r)

        await r.spy.simulateNavigation(.askPersonalAIRequested)
        await r.spy.simulateNavigation(.askPersonalAIRequested)     // bounce
        try? await Task.sleep(for: .milliseconds(150))
        r.recognizer.emit("Яке моє хобі?")
        #expect(await eventually { answerer.questions.count == 1 })
        r.recognizer.emit("Яке моє хобі?")                          // repeated words — duplicate-suppressed
        await settle()
        answerer.release("Яке моє хобі?")
        #expect(await eventually { await lastScreen(r.spy).contains("Плавання.") })
        await settle()
        #expect(answerer.questions == ["Яке моє хобі?"], "exactly one request")
        #expect(await r.spy.displayedPageSets.filter { $0.joined().contains("Плавання.") }.count == 1)
    }

    @Test("LT 9: a generation failure shows only the honest note — never a random or suggested-reply text")
    func ltGenerationFailure() async throws {
        let (service, _) = pipeline(FakePersonalAIModelProvider(error: FakePersonalAIError(message: "down")))
        let r = await rig(answerer: service)
        await startLiveTranslation(r)

        await tapInLiveTranslation(r, ["Яке моє хобі?"])
        #expect(await eventually { await r.spy.sentTexts.contains(AIConversationEngine.askPersonalAINoAnswerFeedback) })
        await settle()
        #expect(!(await everything(r.spy)).contains("Personal AI:"), "no answer page of any kind")
        #expect(!(await everything(r.spy)).contains("draft"))
        #expect(await r.replies.calls.allSatisfy { !$0.turn.isAskPersonalAIQuery })
    }
}


// MARK: - 2026-12-01 audit: "the first tap again needs a second one"

/// Reproductions of the three Live Translation paths in which a tap ended
/// with NO answer (or an answer to a different question) after the previous
/// round's rules. Each failed on that code: P1 sent nothing at all, P3 showed
/// "didn't catch the whole question", P2 sent "Ким я працюю Ja das stimmt so".
extension G2PersonalAIOneTapAcceptanceTests {

    @Test("audit P1: tap right after the other person stops, question started at once → it IS the question (was silently dropped as their 'tail')")
    func quickQuestionAfterOtherSpeakerIsAnswered() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answer: "Ти юрист.")
        let r = await rig(answerer: answerer, continuationWindow: .milliseconds(300))
        await startLiveTranslation(r)

        r.recognizer.emitPartial("Guten")
        try? await Task.sleep(for: .milliseconds(300))
        r.recognizer.emitPartial("Guten Tag")              // the other person just stopped
        try? await Task.sleep(for: .milliseconds(300))
        await r.spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: .milliseconds(700))      // the wearer asks right away
        r.recognizer.emitPartial("Ким я")
        try? await Task.sleep(for: .milliseconds(400))
        r.recognizer.emit("Ким я працюю")

        #expect(await eventually { await lastScreen(r.spy).contains("Ти юрист.") }, "answered after ONE tap")
        #expect(answerer.questions == ["Ким я працюю"])
        #expect(!(await r.spy.sentTexts).contains(AIConversationEngine.askPersonalAINoQuestionFeedback))
    }

    @Test("audit P3: other speech going on after the question never turns a complete question into 'didn't catch'")
    func backgroundSpeechDoesNotBlockAnswer() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answer: "Ти юрист.")
        let r = await rig(answerer: answerer, continuationWindow: .milliseconds(300))
        await startLiveTranslation(r)

        await tapInLiveTranslation(r, ["Ким я працюю"])
        try? await Task.sleep(for: .milliseconds(200))
        let talking = Task { @MainActor in
            for i in 0..<80 { r.recognizer.emitPartial("und dann \(i)"); try? await Task.sleep(for: .milliseconds(100)) }
        }
        #expect(await eventually(timeout: .seconds(7)) { await lastScreen(r.spy).contains("Ти юрист.") })
        talking.cancel()
        #expect(answerer.questions == ["Ким я працюю"], "only the wearer's words")
        #expect(!(await r.spy.sentTexts).contains(AIConversationEngine.askPersonalAIIncompleteQuestionFeedback))
    }

    @Test("audit: a possible tail followed by the wearer's question is dropped; the question alone is sent")
    func tailFollowedByQuestionIsDropped() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answer: "Плавання.")
        let r = await rig(answerer: answerer, continuationWindow: .milliseconds(300))
        await startLiveTranslation(r)

        r.recognizer.emitPartial("Guten Tag wie")          // mid-phrase at the tap
        try? await Task.sleep(for: .milliseconds(100))
        await r.spy.simulateNavigation(.askPersonalAIRequested)
        try? await Task.sleep(for: .milliseconds(100))
        r.recognizer.emitPartial("гейт")
        try? await Task.sleep(for: .milliseconds(100))
        r.recognizer.emit("гейт іс")
        try? await Task.sleep(for: .milliseconds(500))
        r.recognizer.emit("Яке моє хобі")

        #expect(await eventually { await lastScreen(r.spy).contains("Плавання.") })
        #expect(answerer.questions == ["Яке моє хобі"])
    }
}

// MARK: - 2026-12-01 audit: G2 ↔ AI Chat memory with real recognizer output

/// The real Personal AI path — engine (one tap, PA session) → PersonalAIService
/// → JarvisTurnPipeline → production context builder with the shipped E5
/// model → heuristic tier (what answers on an iPhone without Apple
/// Intelligence and without the DEBUG remote tier). Questions are spoken the
/// way G2's on-device recognizer delivers them: NO "?". Every test file before
/// this one typed a "?" — which the device never produces — and the shape-
/// matching in extraction / the heuristic tier / the profile detector relied
/// on it, so "Ким я працюю" was stored as a remembered statement and answered
/// with a template, and the next "Яку каву я люблю" was answered with the
/// question itself — on G2 and in AI Chat.
@MainActor
@Suite("G2 ↔ AI Chat shared memory with unpunctuated G2 questions", .serialized)
struct G2SharedMemoryUnpunctuatedTests {
    static let scorer = E5SemanticScorer()
    static let chatFacts = ["Моє хобі — плавання", "Мій зріст — 170 см", "Я юрист", "Мені 50 років", "Я живу в Києві", "Я люблю каву без цукру"]

    private func eventually(timeout: Duration = .seconds(8), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    struct Launch {
        let service: PersonalAIService
        let store: LocalPersonalMemoryStore
        let maintainer: SemanticIndexMaintainer
        let engine: AIConversationEngine
        let recognizer: FakeOnDeviceTranscriber
        let spy: SpyGlassesTransport
    }

    /// One app launch over `dir` (persistent memory, conversations, vectors).
    private func launch(_ dir: URL) async throws -> Launch {
        let store = LocalPersonalMemoryStore(directory: dir)
        try await Self.scorer.prepare()
        let index = EmbeddingVectorIndex(directory: dir)
        let maintainer = SemanticIndexMaintainer(store: store, index: index, scorer: Self.scorer)
        let builder = DefaultPersonalAIContextBuilder(store: store, semanticScorer: Self.scorer, vectorIndex: index)
        let service = PersonalAIService(store: store, contextBuilder: builder, modelProvider: HeuristicPersonalAIModelProvider(),
                                        conversationStore: LocalPersonalAIConversationStore(directory: dir))
        await service.open()
        let recognizer = FakeOnDeviceTranscriber(locale: Locale(identifier: "en-US"))
        let router = TranscriptionProviderRouter(local: recognizer, cloud: NeverCalledTranscriber(), mode: { .onDevice }, resolveLocale: { Locale(identifier: "en-US") })
        let spy = SpyGlassesTransport()
        let engine = AIConversationEngine(
            glassesTransport: spy, transcriber: router,
            translator: ScriptedLanguageTranslator(languageCodes: [:], translation: "x"),
            agentContextStore: AgentContextStore(), replyGenerator: FakeSuggestedReplyGenerator(defaultReplies: []),
            defaults: UserDefaults(suiteName: "G2SharedMemoryUnpunctuated.\(UUID().uuidString)")!,
            askPersonalAIQuestionContinuationWindow: .milliseconds(300),
            personalAIAnswerer: service
        )
        try? await Task.sleep(for: .milliseconds(100))
        return Launch(service: service, store: store, maintainer: maintainer, engine: engine, recognizer: recognizer, spy: spy)
    }

    private func freshDir() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("g2-unpunct-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// ONE tap, the question as the recognizer delivers it, the G2 screen after.
    private func ask(_ l: Launch, _ question: String) async -> String {
        let before = await l.spy.displayedPageSets.count
        await l.spy.simulateNavigation(.askPersonalAIRequested)
        _ = await eventually { l.engine.state == .listening }
        try? await Task.sleep(for: .milliseconds(100))
        l.recognizer.emit(question)
        _ = await eventually { await l.spy.displayedPageSets.count > before && l.engine.state == .idle }
        await l.maintainer.run()     // the app's background indexer after the turn
        return await l.spy.displayedPageSets.last?.joined(separator: " ") ?? ""
    }

    private func taught(_ dir: URL) async throws -> Launch {
        let l = try await launch(dir)
        for fact in Self.chatFacts { await l.service.send(fact) }
        await l.maintainer.run()
        await l.service.startNewConversation()
        return l
    }

    @Test("Chat → G2: facts told in AI Chat answer unpunctuated G2 questions — asked twice, same correct answer, no template")
    func chatFactsAnswerG2() async throws {
        let l = try await taught(try freshDir())
        let expected: [(String, String)] = [
            ("Ким я працюю", "юрист"), ("Яку каву я люблю", "каву без цукру"), ("Якого я зросту", "170"),
            ("Яке моє хобі", "плавання"), ("Де я живу", "Києві"), ("Скільки мені років", "50"),
        ]
        for round in 1...2 {
            for (question, fact) in expected {
                let screen = await ask(l, question)
                #expect(screen.contains(fact), "round \(round) «\(question)» → \(screen)")
                #expect(!screen.contains("«\(question)»"), "round \(round): answered with the question itself")
                #expect(!screen.contains("Найкорисніший наступний крок") && !screen.contains("що йде не так"), "round \(round) template: \(screen)")
            }
        }
        let stored = await l.store.allMemories().filter { $0.status == .active }.map(\.canonicalContent)
        for (question, _) in expected {
            #expect(!stored.contains { $0.hasPrefix(question) }, "G2 question stored as memory: \(question)")
        }
    }

    @Test("automatic mode: one continuous session, no taps — every Chat fact answers its own unpunctuated question, in sequence, never the previous answer")
    func automaticConsecutiveQuestionsAnswerCorrectly() async throws {
        let dir = try freshDir()
        let taughtLaunch = try await taught(dir)
        let store = taughtLaunch.store
        let index = EmbeddingVectorIndex(directory: dir)
        let maintainer = SemanticIndexMaintainer(store: store, index: index, scorer: Self.scorer)
        await maintainer.run()
        let builder = DefaultPersonalAIContextBuilder(store: store, semanticScorer: Self.scorer, vectorIndex: index)
        let service = PersonalAIService(store: store, contextBuilder: builder, modelProvider: HeuristicPersonalAIModelProvider(),
                                        conversationStore: LocalPersonalAIConversationStore(directory: dir))
        await service.open()
        let recognizer = FakeOnDeviceTranscriber(locale: Locale(identifier: "en-US"))
        let router = TranscriptionProviderRouter(local: recognizer, cloud: NeverCalledTranscriber(), mode: { .onDevice }, resolveLocale: { Locale(identifier: "en-US") })
        let transport = ControllableGlassesTransport(initialState: .connected)
        let engine = AIConversationEngine(
            glassesTransport: transport, transcriber: router,
            translator: ScriptedLanguageTranslator(languageCodes: [:], translation: "x"),
            agentContextStore: AgentContextStore(), replyGenerator: FakeSuggestedReplyGenerator(defaultReplies: []),
            defaults: UserDefaults(suiteName: "G2SharedMemoryAuto.\(UUID().uuidString)")!,
            askPersonalAIQuestionContinuationWindow: .milliseconds(300),
            personalAIAnswerer: service,
            autoStartPersonalAI: true
        )
        #expect(await eventually { engine.state == .listening && engine.isAutomaticPersonalAISession })

        let expected: [(String, String)] = [
            ("Яке моє хобі", "плавання"), ("Де я живу", "Києві"), ("Ким я працюю", "юрист"),
            ("Скільки мені років", "50"), ("Якого я зросту", "170"), ("Яку каву я люблю", "каву без цукру"),
        ]
        for (question, fact) in expected {
            let before = await transport.displayedPageSets.count
            recognizer.emitPartial(String(question.prefix(6)))
            try? await Task.sleep(for: .milliseconds(450))
            recognizer.emit(question)
            #expect(await eventually { await transport.displayedPageSets.count > before }, "«\(question)» answered with no tap")
            await maintainer.run()
            let screen = await transport.displayedPageSets.last?.joined(separator: " ") ?? ""
            #expect(screen.contains(fact), "«\(question)» → \(screen)")
            for (other, otherFact) in expected where other != question && !fact.contains(otherFact) && !otherFact.contains(fact) {
                #expect(!screen.contains(otherFact), "«\(question)» answered with the fact for «\(other)»: \(screen)")
            }
            #expect(engine.state == .listening, "still listening after «\(question)»")
        }
        let before = await transport.displayedPageSets.count
        recognizer.emit("Яка моя улюблена книга")
        #expect(await eventually { await transport.displayedPageSets.count > before })
        let unknown = await transport.displayedPageSets.last?.joined(separator: " ") ?? ""
        #expect(unknown.contains("Я ще не маю цього в пам'яті"), "honest decline: \(unknown)")
    }

    @Test("G2 questions don't poison AI Chat; a G2 statement is available in AI Chat; a missing fact is declined honestly")
    func g2ToChatAndHonesty() async throws {
        let l = try await taught(try freshDir())
        _ = await ask(l, "Яку каву я люблю")
        _ = await ask(l, "Ким я працюю")
        _ = await ask(l, "Мій улюблений колір синій")

        await l.service.startNewConversation()
        await l.service.send("Яку каву я люблю?")
        let coffee = l.service.messages.last { $0.role == .assistant }?.text ?? ""
        #expect(coffee.contains("каву без цукру") && !coffee.contains("«Яку каву я люблю»"), "Chat: \(coffee)")
        await l.service.send("Який мій улюблений колір?")
        let colour = l.service.messages.last { $0.role == .assistant }?.text ?? ""
        #expect(colour.contains("синій"), "G2 statement reached Chat: \(colour)")

        let book = await ask(l, "Яка моя улюблена книга")
        #expect(book.contains("Я ще не маю цього в пам'яті"), "honest decline: \(book)")
    }

    @Test("restart: Chat facts and a G2 statement survive a new launch and answer on G2")
    func survivesRestart() async throws {
        let dir = try freshDir()
        do {
            let first = try await taught(dir)
            _ = await ask(first, "Мій улюблений колір синій")
        }
        let second = try await launch(dir)
        #expect((await ask(second, "Ким я працюю")).contains("юрист"))
        #expect((await ask(second, "Якого я зросту")).contains("170"))
        await second.service.startNewConversation()
        await second.service.send("Який мій улюблений колір?")
        #expect((second.service.messages.last { $0.role == .assistant }?.text ?? "").contains("синій"))
    }

    @Test("E5 hands the matching facts to the generator for a G2 question; a question already archived by an older build is never retrieved")
    func e5ContextAndLegacyPollution() async throws {
        let dir = try freshDir()
        let store = LocalPersonalMemoryStore(directory: dir)
        for (i, fact) in ["Моє хобі — плавання.", "Мій зріст — 170 см.", "Я юрист.", "Я люблю каву без цукру."].enumerated() {
            let at = Date().addingTimeInterval(Double(-1000 + i))
            await store.upsert([MemoryRecord(category: i == 3 ? .preferences : .profile, canonicalContent: fact, createdAt: at, updatedAt: at)])
        }
        // What an older build stored from G2 questions.
        let polluted = MemoryRecord(category: .conversationArchive, canonicalContent: "Яку каву я люблю", confidence: 0.4,
                                    sourceConversationIDs: [PersonalAIService.g2ConversationID])
        await store.upsert([polluted])
        try await Self.scorer.prepare()
        let index = EmbeddingVectorIndex(directory: dir)
        await SemanticIndexMaintainer(store: store, index: index, scorer: Self.scorer).run()
        let builder = DefaultPersonalAIContextBuilder(store: store, semanticScorer: Self.scorer, vectorIndex: index)

        let model = FakePersonalAIModelProvider(reply: "ok")
        let service = PersonalAIService(store: store, contextBuilder: builder, modelProvider: model, conversationStore: InMemoryPersonalAIConversationStore())
        await service.open()
        _ = await service.answerG2Question("Яку каву я люблю")
        let notes = await model.lastRequest?.personalContext.relevantMemories.map(\.canonicalContent) ?? []
        #expect(notes.contains("Я люблю каву без цукру."), "\(notes)")
        #expect(!notes.contains("Яку каву я люблю"), "a stored question reached the generator: \(notes)")
        _ = await service.answerG2Question("Ким я працюю")
        let occupation = await model.lastRequest?.personalContext.relevantMemories.map(\.canonicalContent) ?? []
        #expect(occupation.contains("Я юрист."), "\(occupation)")
        #expect(await store.allMemories().contains { $0.id == polluted.id }, "the old record is left in place, not deleted")
    }
}

// MARK: - Automatic Personal AI on G2 (no tap at all)

/// 2026-12-02: Personal AI starts by itself when G2 is connected, keeps
/// listening, sends only speech addressed to it to the shared pipeline, and
/// gives way to Live Translation started from the phone.
@MainActor
@Suite("G2 automatic Personal AI — no tap to start or continue", .serialized)
struct G2AutomaticPersonalAITests {
    struct Rig {
        let engine: AIConversationEngine
        let recognizer: FakeOnDeviceTranscriber
        let transport: ControllableGlassesTransport
        let store: AgentContextStore
        let replies: FakeSuggestedReplyGenerator
    }

    private func rig(
        answerer: (any PersonalAIQuestionAnswering)?,
        initialState: GlassesTransportState = .connected,
        recognizer suppliedRecognizer: FakeOnDeviceTranscriber? = nil
    ) async -> Rig {
        let recognizer = suppliedRecognizer ?? FakeOnDeviceTranscriber(locale: Locale(identifier: "en-US"))
        let router = TranscriptionProviderRouter(
            local: recognizer, cloud: NeverCalledTranscriber(),
            mode: { .onDevice }, resolveLocale: { Locale(identifier: "en-US") },
            cloudFallbackAllowed: { false }
        )
        let transport = ControllableGlassesTransport(initialState: initialState)
        let store = AgentContextStore()
        let replies = FakeSuggestedReplyGenerator(defaultReplies: [
            SuggestedReply(originalLanguageText: "Suggested draft", ukrainianText: "Запропонована чернетка", ordering: 0)
        ])
        let engine = AIConversationEngine(
            glassesTransport: transport, transcriber: router,
            translator: ScriptedLanguageTranslator(languageCodes: ["Guten Tag": "de"], translation: "Добрий день"),
            agentContextStore: store, replyGenerator: replies,
            defaults: UserDefaults(suiteName: "G2AutomaticPersonalAI.\(UUID().uuidString)")!,
            // Short timers: proves none of them ends the automatic session.
            askPersonalAIArmTimeout: .milliseconds(200),
            askPersonalAIQuestionContinuationWindow: .milliseconds(200),
            personalAIAnswerer: answerer,
            personalAISessionIdleTimeout: .milliseconds(200),
            autoStartPersonalAI: true,
            personalAIRecoveryDelay: .milliseconds(50)
        )
        return Rig(engine: engine, recognizer: recognizer, transport: transport, store: store, replies: replies)
    }

    private func eventually(timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(500)) }

    private func lastScreen(_ t: ControllableGlassesTransport) async -> String {
        await t.displayedPageSets.last?.first ?? ""
    }

    private func everything(_ t: ControllableGlassesTransport) async -> String {
        await t.displayedPageSets.flatMap { $0 }.joined(separator: "\n")
    }

    private func listening(_ r: Rig) async -> Bool {
        await eventually { r.engine.state == .listening && r.engine.sessionPurpose == .personalAI && r.engine.isAutomaticPersonalAISession }
    }

    // 1

    @Test("1: G2 connected → Personal AI is listening with no tap; recognizer in the Personal AI language")
    func startsWithoutTap() async throws {
        let r = await rig(answerer: ScriptedPersonalAIAnswerer(answer: "x"))
        #expect(await listening(r), "started by itself")
        #expect(await r.transport.microphoneEnabledCalls == [true])
        #expect(await r.transport.sentTexts.contains(AIConversationEngine.personalAIListeningPrompt))
        #expect(!(await r.transport.sentTexts).contains("Personal AI…"), "no tap cue")
        #expect(r.recognizer.locale.identifier == r.engine.askPersonalAILocale.identifier)
    }

    @Test("1b: G2 connecting later starts it at that moment; disconnect ends it; reconnect starts it again")
    func followsConnection() async throws {
        let r = await rig(answerer: ScriptedPersonalAIAnswerer(answer: "x"), initialState: .disconnected)
        await settle()
        #expect(r.engine.state != .listening)
        await r.transport.simulateConnectionChange(.connected)
        #expect(await listening(r))
        await r.transport.simulateConnectionChange(.disconnected)
        #expect(await eventually { r.engine.state != .listening })
        await r.transport.simulateConnectionChange(.connected)
        #expect(await listening(r))
    }

    // 2–5

    @Test("2–5: first, second and third question each answered automatically — no tap, no re-activation, still listening after")
    func consecutiveQuestions() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: [
            "Яке моє хобі": "Плавання.",
            "Де я живу": "У Львові.",
            "Скільки мені років": "Тобі 40.",
        ])
        let r = await rig(answerer: answerer)
        #expect(await listening(r))

        r.recognizer.emit("Яке моє хобі")
        #expect(await eventually { await lastScreen(r.transport).contains("Плавання.") })
        try? await Task.sleep(for: .milliseconds(400))   // past every short timer
        #expect(r.engine.state == .listening)

        r.recognizer.emit("Де я живу")
        #expect(await eventually { await lastScreen(r.transport).contains("У Львові.") })
        r.recognizer.emit("Скільки мені років")
        #expect(await eventually { await lastScreen(r.transport).contains("Тобі 40.") })
        await settle()

        #expect(answerer.questions == ["Яке моє хобі", "Де я живу", "Скільки мені років"], "one request per question")
        #expect(r.engine.state == .listening, "keeps listening after the answers")
        #expect(await r.transport.microphoneEnabledCalls == [true], "microphone never turned off")
        #expect(await r.replies.calls.isEmpty, "no suggested replies")
    }

    // Recovery after the automatic session fails

    @Test("recovery: STT stream fails mid-session → Personal AI restarts by itself and the next question is answered with no tap")
    func recoversAfterSTTStreamFailure() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі": "Плавання.", "Де я живу": "У Львові."])
        let r = await rig(answerer: answerer)
        #expect(await listening(r))
        r.recognizer.emit("Яке моє хобі")
        #expect(await eventually { await lastScreen(r.transport).contains("Плавання.") })

        r.recognizer.failStream(with: NSError(domain: "kAFAssistantErrorDomain", code: 1101))
        #expect(await eventually { r.recognizer.startCallCount == 2 }, "a fresh session was started")
        #expect(await listening(r), "automatic Personal AI again — not Live Translation")

        r.recognizer.emit("Де я живу")
        #expect(await eventually { await lastScreen(r.transport).contains("У Львові.") })
        #expect(answerer.questions == ["Яке моє хобі", "Де я живу"])
        #expect(await r.replies.calls.isEmpty, "no suggested replies")
    }

    @Test("recovery: a failure that persists is retried at a slow pace while G2 stays connected — never left waiting for a tap; listening resumes once it clears")
    func persistentFailureKeepsRetrying() async throws {
        let failing = FakeOnDeviceTranscriber(locale: Locale(identifier: "en-US"), startError: NSError(domain: "kAFAssistantErrorDomain", code: 1700))
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі": "Плавання."])
        let r = await rig(answerer: answerer, recognizer: failing)
        // First start + 3 backoff attempts (50, 100, 150 ms), then the slow
        // pace (500 ms here) — no give-up.
        #expect(await eventually { failing.startCallCount >= 4 })
        let afterBackoff = failing.startCallCount
        try? await Task.sleep(for: .milliseconds(300))
        #expect(failing.startCallCount <= afterBackoff + 1, "slow pace, not a hot loop")
        #expect(await eventually { failing.startCallCount >= afterBackoff + 1 }, "still retrying after the backoff steps")

        failing.setStartError(nil)
        #expect(await listening(r), "listening again by itself — no tap")
        failing.emit("Яке моє хобі")
        #expect(await eventually { await lastScreen(r.transport).contains("Плавання.") }, "answered — no G2 gesture was ever simulated")
    }

    @Test("recovery: the recognizer stream ending on its own (no error, no stop) restarts Personal AI by itself; the next question is answered with no tap")
    func recoversAfterStreamEndsOnItsOwn() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі": "Плавання.", "Де я живу": "У Львові."])
        let r = await rig(answerer: answerer)
        #expect(await listening(r))
        r.recognizer.emit("Яке моє хобі")
        #expect(await eventually { await lastScreen(r.transport).contains("Плавання.") })

        r.recognizer.endStream()
        #expect(await eventually { r.recognizer.startCallCount == 2 }, "a fresh session was started")
        #expect(await eventually { r.engine.isPersonalAIReadyForNextQuestion }, "not wedged with a dead stream")
        r.recognizer.emit("Де я живу")
        #expect(await eventually { await lastScreen(r.transport).contains("У Львові.") })
        #expect(answerer.questions == ["Яке моє хобі", "Де я живу"])
    }

    @Test("recovery: never after a G2 disconnect, and a phone Live Translation start cancels a pending one")
    func recoveryRespectsDisconnectAndLiveTranslation() async throws {
        let r = await rig(answerer: ScriptedPersonalAIAnswerer(answer: "x"))
        #expect(await listening(r))
        await r.transport.simulateConnectionChange(.disconnected)
        #expect(await eventually { r.engine.state != .listening })
        try? await Task.sleep(for: .milliseconds(400))
        #expect(r.recognizer.startCallCount == 1, "disconnect is not a failure to recover from")

        await r.transport.simulateConnectionChange(.connected)
        #expect(await listening(r))
        r.recognizer.emit("ну добре")
        r.recognizer.failStream(with: NSError(domain: "kAFAssistantErrorDomain", code: 1101))
        #expect(await eventually { r.engine.state != .listening })
        await r.engine.start()   // the phone's "Start Live Translation"
        try? await Task.sleep(for: .milliseconds(400))
        #expect(r.engine.sessionPurpose == .liveTranslation, "Live Translation stays; Personal AI did not take over")
        #expect(!r.engine.isAutomaticPersonalAISession)
    }

    // 3 — question gate

    @Test("gate: every utterance of two or more words goes to Personal AI — \"Hello how are you\" and plain statements included; lone words are ignored; nothing is translated")
    func twoOrMoreWordsAnswered() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: [
            "Hello how are you": "I'm fine, thanks.",
            "Добре я зараз прийду": "Гаразд.",
            "Яка в мене машина": "Тойота.",
        ])
        let r = await rig(answerer: answerer)
        #expect(await listening(r))

        r.recognizer.emit("Окей")
        await settle()
        #expect(answerer.questions.isEmpty, "a lone word is not sent")

        r.recognizer.emit("Hello how are you")
        #expect(await eventually { await lastScreen(r.transport).contains("I'm fine, thanks.") }, "conversational speech is answered with no tap")
        r.recognizer.emit("Добре я зараз прийду")
        #expect(await eventually { await lastScreen(r.transport).contains("Гаразд.") })
        r.recognizer.emit("Guten Tag")
        await settle()
        #expect(!(await everything(r.transport)).contains("Добрий день"), "never translated in a Personal AI session")

        r.recognizer.emit("Яка в мене машина")
        #expect(await eventually { await lastScreen(r.transport).contains("Тойота.") })
        #expect(answerer.questions == ["Hello how are you", "Добре я зараз прийду", "Guten Tag", "Яка в мене машина"])
        #expect(await r.replies.calls.isEmpty, "no suggested replies")
    }

    @Test("gate rule: two or more words pass; a lone word passes only as a question (\"?\") or a request")
    func automaticGateRule() {
        let pass = ["Hello how are you", "Добре я зараз прийду", "Guten Tag", "Моє хобі плавання", "Яке моє хобі", "Is it raining?", "Привіт?"]
        let ignore = ["Окей", "Hello", "Привіт", "", "   "]
        for t in pass { #expect(AIConversationEngine.passesAutomaticPersonalAIGate(t), "\(t)") }
        for t in ignore { #expect(!AIConversationEngine.passesAutomaticPersonalAIGate(t), "\(t)") }
    }

    @Test("gate: background speech just before a question is dropped — only the question is sent")
    func leadingBackgroundDropped() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["яке моє хобі": "Плавання."])
        let r = await rig(answerer: answerer)
        #expect(await listening(r))
        r.recognizer.emit("ну добре")
        r.recognizer.emit("яке моє хобі")
        #expect(await eventually { await lastScreen(r.transport).contains("Плавання.") })
        #expect(answerer.questions == ["яке моє хобі"])
    }

    @Test("gate: memory commands and direct requests are addressed; plain statements, greetings and lone words are not")
    func gateRule() {
        let yes = ["Яке моє хобі", "Скільки мені років", "В якому місті я живу", "Запам'ятай що я люблю каву",
                   "Скажи моє хобі", "What is my name", "Remember that my car is red", "Як справи", "Is it raining?"]
        let no = ["Добре я зараз прийду", "Guten Tag", "Моє хобі плавання", "Привіт", "Окей", ""]
        for t in yes { #expect(AIConversationEngine.isAddressedToPersonalAI(t), "\(t)") }
        for t in no { #expect(!AIConversationEngine.isAddressedToPersonalAI(t), "\(t)") }
    }

    // 6 + 8 — shared memory, honest unknown

    @Test("6: an answer uses a fact told to AI Chat (shared memory reaches the pipeline's request)")
    func sharedChatMemory() async throws {
        let memory = InMemoryPersonalMemoryStore()
        let chat = PersonalAIService(
            store: memory, contextBuilder: DefaultPersonalAIContextBuilder(store: memory),
            modelProvider: FakePersonalAIModelProvider(reply: "ok"), conversationStore: InMemoryPersonalAIConversationStore()
        )
        await chat.send("Запам'ятай що моє хобі плавання")
        #expect(await eventually { await memory.allMemories().contains { $0.canonicalContent.lowercased().contains("плаван") } })

        let model = FakePersonalAIModelProvider(reply: "Твоє хобі — плавання.")
        let g2 = PersonalAIService(
            store: memory, contextBuilder: DefaultPersonalAIContextBuilder(store: memory),
            modelProvider: model, conversationStore: InMemoryPersonalAIConversationStore()
        )
        let r = await rig(answerer: g2)
        #expect(await listening(r))
        r.recognizer.emit("Яке моє хобі")
        #expect(await eventually { await lastScreen(r.transport).contains("Твоє хобі — плавання.") })
        let request = try #require(await model.lastRequest)
        #expect(request.personalContext.systemPromptText.lowercased().contains("плаван"), "the Chat fact was in the Personal AI request")
    }

    @Test("8: a fact that is not in memory is never invented — the pipeline says it does not know")
    func honestUnknown() async throws {
        let memory = InMemoryPersonalMemoryStore()
        let service = PersonalAIService(
            store: memory, contextBuilder: DefaultPersonalAIContextBuilder(store: memory),
            modelProvider: FallbackPersonalAIModelProvider(tiers: [.init(.heuristic, HeuristicPersonalAIModelProvider())]),
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        let r = await rig(answerer: service)
        #expect(await listening(r))
        r.recognizer.emit("Яке моє хобі")
        #expect(await eventually { await lastScreen(r.transport).contains("Я ще не маю цього в пам'яті") })
    }

    // Double-tap bug (2026-12-02): the answer must stay on G2 with no tap

    @Test("display: the answer is shown with no tap and is NOT covered by the partial page of speech that is then ignored")
    func answerNotCoveredByIgnoredSpeech() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі": "Плавання."])
        let r = await rig(answerer: answerer)
        #expect(await listening(r))

        // Real timing: a partial stays ≥ 0.35 s (stability window) before
        // the final, which the recognizer sends after ~1.3 s of silence.
        r.recognizer.emitPartial("Яке моє")
        try? await Task.sleep(for: .milliseconds(600))
        r.recognizer.emit("Яке моє хобі")
        #expect(await eventually { await lastScreen(r.transport).contains("Плавання.") }, "shown with no tap")

        // A lone word that the gate ignores (fewer than two words).
        r.recognizer.emitPartial("Окей")
        try? await Task.sleep(for: .milliseconds(600))
        r.recognizer.emit("Окей")
        await settle()
        #expect(answerer.questions == ["Яке моє хобі"])
        #expect(await lastScreen(r.transport).contains("Плавання."), "the answer is still on G2 — no double tap needed")
        #expect(!(await everything(r.transport)).contains("Окей"), "no provisional page of ignored speech")
    }

    @Test("display: a double tap only re-shows the current answer — no second generation, no duplicate request")
    func doubleTapDoesNotRegenerate() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі": "Плавання."])
        let r = await rig(answerer: answerer)
        #expect(await listening(r))
        r.recognizer.emit("Яке моє хобі")
        #expect(await eventually { await lastScreen(r.transport).contains("Плавання.") })
        let displaysBefore = await r.transport.displayedPageSets.count

        await r.transport.simulateNavigation(.returnToLiveRequested)
        await settle()
        #expect(answerer.questions == ["Яке моє хобі"], "no new request")
        #expect(await lastScreen(r.transport).contains("Плавання."))
        #expect(await r.transport.displayedPageSets.count <= displaysBefore + 1, "at most one re-send of the same page")
        #expect(r.engine.state == .listening)
    }

    @Test("display: every following answer is shown automatically too, with speech partials in between")
    func followingAnswersShownAutomatically() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі": "Плавання.", "Де я живу": "У Львові."])
        let r = await rig(answerer: answerer)
        #expect(await listening(r))
        r.recognizer.emitPartial("Яке")
        try? await Task.sleep(for: .milliseconds(600))
        r.recognizer.emit("Яке моє хобі")
        #expect(await eventually { await lastScreen(r.transport).contains("Плавання.") })
        r.recognizer.emitPartial("Де я")
        try? await Task.sleep(for: .milliseconds(600))
        #expect(await lastScreen(r.transport).contains("Плавання."), "the next question's partial does not cover the answer")
        r.recognizer.emit("Де я живу")
        #expect(await eventually { await lastScreen(r.transport).contains("У Львові.") })
    }

    // 7 + LT

    @Test("LT: starting Live Translation from the phone pauses Personal AI; LT works unchanged; stopping it brings Personal AI back")
    func liveTranslationSwitch() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answer: "Відповідь.")
        let r = await rig(answerer: answerer)
        #expect(await listening(r))

        await r.engine.start()
        #expect(await eventually { r.engine.state == .listening && r.engine.sessionPurpose == .liveTranslation })
        try? await Task.sleep(for: .milliseconds(150))
        r.recognizer.emit("Guten Tag")
        #expect(await eventually { await everything(r.transport).contains("Добрий день") }, "translated")
        #expect(await eventually { await !r.replies.calls.isEmpty }, "suggested replies for the other person, as before")
        #expect(answerer.questions.isEmpty, "no Personal AI inside Live Translation without a tap")

        await r.engine.stop()
        #expect(await listening(r), "Personal AI resumed by itself")
        r.recognizer.emit("Яке моє хобі")
        #expect(await eventually { answerer.questions == ["Яке моє хобі"] })
    }

    // Continuous loop (2026-12-09): no gesture is ever needed

    @Test("loop: connect → ten questions in a row, each answered by Personal AI with no G2 gesture; ready for the next question after every answer; never Live Translation")
    func continuousLoopWithoutGestures() async throws {
        let questions = (1...10).map { "Яке моє питання номер \($0)" }
        var answers: [String: String] = [:]
        for (i, q) in questions.enumerated() { answers[q] = "Відповідь \(i + 1)." }
        let answerer = ScriptedPersonalAIAnswerer(answers: answers)
        let r = await rig(answerer: answerer)
        #expect(await listening(r), "connect alone started it")
        #expect(r.engine.isPersonalAIReadyForNextQuestion, "armed for the first question with no tap")

        for (i, q) in questions.enumerated() {
            r.recognizer.emit(q)
            #expect(await eventually { await lastScreen(r.transport).contains("Відповідь \(i + 1).") }, "answer \(i + 1) shown with no gesture")
            #expect(await eventually { r.engine.isPersonalAIReadyForNextQuestion }, "listening for the next question after answer \(i + 1)")
            #expect(r.engine.sessionPurpose == .personalAI && r.engine.isAutomaticPersonalAISession, "still the automatic Personal AI session")
        }
        try? await Task.sleep(for: .milliseconds(400))   // past every short timer
        #expect(r.engine.isPersonalAIReadyForNextQuestion, "no timer ends the loop")
        #expect(answerer.questions == questions, "every question went to Personal AI, once")
        #expect(await r.replies.calls.isEmpty, "no suggested replies stand in for Personal AI")
        #expect(r.recognizer.startCallCount == 1, "one continuous recognition session")
        #expect(await r.transport.microphoneEnabledCalls == [true], "microphone never cycled")
    }

    @Test("loop: taps are optional — a double tap or a single tap mid-loop neither arms, disarms nor ends Personal AI; the next question is answered as usual")
    func gesturesDoNotGateTheLoop() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі": "Плавання.", "Де я живу": "У Львові."])
        let r = await rig(answerer: answerer)
        #expect(await listening(r))
        r.recognizer.emit("Яке моє хобі")
        #expect(await eventually { await lastScreen(r.transport).contains("Плавання.") })
        #expect(await eventually { r.engine.isPersonalAIReadyForNextQuestion })

        await r.transport.simulateNavigation(.returnToLiveRequested)
        await r.transport.simulateNavigation(.askPersonalAIRequested)
        await settle()
        #expect(r.engine.isPersonalAIReadyForNextQuestion, "still listening, still armed")
        #expect(r.recognizer.startCallCount == 1, "no restart from a tap")

        r.recognizer.emit("Де я живу")
        #expect(await eventually { await lastScreen(r.transport).contains("У Львові.") })
        #expect(answerer.questions == ["Яке моє хобі", "Де я живу"])
    }

    @Test("loop: Live Translation starts only on the explicit start(); stopping it brings back a Personal AI ready for the next question with no tap")
    func liveTranslationOnlyOnExplicitStart() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі": "Плавання.", "Де я живу": "У Львові."])
        let r = await rig(answerer: answerer)
        #expect(await listening(r))
        r.recognizer.emit("Яке моє хобі")
        #expect(await eventually { await lastScreen(r.transport).contains("Плавання.") })
        try? await Task.sleep(for: .milliseconds(400))
        #expect(r.engine.sessionPurpose == .personalAI, "answers never switch to Live Translation")

        await r.engine.start()
        #expect(await eventually { r.engine.state == .listening && r.engine.sessionPurpose == .liveTranslation })
        await r.engine.stop()
        #expect(await eventually { r.engine.isPersonalAIReadyForNextQuestion }, "back to the automatic loop")
        r.recognizer.emit("Де я живу")
        #expect(await eventually { await lastScreen(r.transport).contains("У Львові.") })
    }

    @Test("loop: G2 disconnect ends it; reconnect restores the automatic loop — questions answered again with no tap")
    func reconnectRestoresLoop() async throws {
        let answerer = ScriptedPersonalAIAnswerer(answers: ["Яке моє хобі": "Плавання.", "Де я живу": "У Львові.", "Скільки мені років": "Тобі 40."])
        let r = await rig(answerer: answerer)
        #expect(await listening(r))
        r.recognizer.emit("Яке моє хобі")
        #expect(await eventually { await lastScreen(r.transport).contains("Плавання.") })

        await r.transport.simulateConnectionChange(.disconnected)
        #expect(await eventually { r.engine.state != .listening })
        #expect(!r.engine.isPersonalAIReadyForNextQuestion)

        await r.transport.simulateConnectionChange(.connected)
        #expect(await listening(r))
        #expect(await eventually { r.engine.isPersonalAIReadyForNextQuestion })
        r.recognizer.emit("Де я живу")
        #expect(await eventually { await lastScreen(r.transport).contains("У Львові.") })
        r.recognizer.emit("Скільки мені років")
        #expect(await eventually { await lastScreen(r.transport).contains("Тобі 40.") })
        #expect(answerer.questions == ["Яке моє хобі", "Де я живу", "Скільки мені років"])
    }
}
