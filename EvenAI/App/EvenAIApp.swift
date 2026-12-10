import SwiftUI
import OSLog
import SwiftData

@main
struct EvenAIApp: App {
    @State private var appState = AppState()
    @State private var authState = AuthState()
    /// Held concretely (not just via `LanguageTranslating`) so `RootView`
    /// can attach the one `.translationTask` this instance needs — see
    /// `AppleLanguageTranslator`'s doc comment on why that can't be done
    /// through the protocol. Same instance is also handed to
    /// `liveTranslation` below, typed as `LanguageTranslating` there.
    @State private var languageTranslator = AppleLanguageTranslator()
    /// App-level, constructed here rather than through `AppContainer` —
    /// mirrors `appState`/`authState`, not `chatService`/`glassesTransport`
    /// — because it's stateful, observable, app-lifetime state, not a
    /// swappable dependency. See `AIConversationEngine`'s doc comment.
    @State private var liveTranslation: AIConversationEngine
    /// Milestone 2: the ONE shared conversation/session record — see
    /// `AgentContextStore`'s doc comment. Constructed here (same
    /// app-level pattern as `appState`/`authState`/`liveTranslation`) and
    /// handed to `liveTranslation` below *and* injected into the
    /// environment, so every future consumer (Chat, etc.) shares the
    /// exact same instance `AIConversationEngine` is already writing
    /// into — never a second, independent session.
    @State private var agentContextStore = AgentContextStore()
    /// "Glasses Chat" — the one persistent conversation every G2/Live
    /// Translation interaction appends to. Same app-level pattern as
    /// `agentContextStore`: constructed once here, shared by identity with
    /// `liveTranslation` (below) and the environment, so `ChatListView`'s
    /// "Glasses Chat" entry resolves/opens the exact same chat Live
    /// Translation is writing into — never two independent instances that
    /// could each create their own chat.
    @State private var glassesChatProvider: GlassesChatProvider
    /// Phase 1 Personal AI. App-level, same pattern as `agentContextStore` /
    /// `glassesChatProvider` — constructed once here, injected into the
    /// environment. Deliberately independent of `liveTranslation`
    /// (`AIConversationEngine`): the two never reference each other, so a
    /// Personal AI failure cannot reach the proven AI Conversation core.
    @State private var personalAI: PersonalAIService

    init() {
        let translator = AppleLanguageTranslator()
        let agentContextStore = AgentContextStore()
        // Local-first architecture pass: Glasses Chat no longer depends on
        // `ChatServicing`/Railway at all — see `GlassesChatProvider`'s and
        // `LocalGlassesChatStore`'s own doc comments.
        let glassesChatProvider = GlassesChatProvider(localStore: LocalGlassesChatStore())
        _languageTranslator = State(initialValue: translator)
        _agentContextStore = State(initialValue: agentContextStore)
        _glassesChatProvider = State(initialValue: glassesChatProvider)
        // Held as a local so G2 can store what the wearer tells Personal AI
        // on the glasses through THIS service's own extraction path (G2 →
        // AI Chat) — the same instance the AI tab uses.
        let personalAIService = PersonalAIContainer.live.makeService()
        _personalAI = State(initialValue: personalAIService)
        // Local-first architecture pass: Milestone 8b hardcoded
        // OpenAIRealtimeTranscriber as THE production transcriber
        // (abandoning GlassesSpeechTranscriber specifically because it
        // only supported en-US) — meaning Live Translation could not even
        // START without Railway/auth succeeding first.
        // `TranscriptionProviderRouter` restores on-device as the
        // DEFAULT, preferred path (`GlassesSpeechTranscriber` now
        // supports EN/DE/PL — see `SourceLanguageMode.onDeviceLocaleIdentifier`
        // — so the reason it was abandoned no longer applies), with
        // `OpenAIRealtimeTranscriber` retained unchanged as the opt-in
        // `.cloud` choice / `.auto` mode's fallback. See
        // `TranscriptionProviderRouter`'s own doc comment for the exact
        // selection contract — including the Cloud-mode production-safety
        // fix (confirmed physical-device cause: `POST auth/device` failing
        // against the now-unavailable Railway deployment used to throw
        // straight through and terminate the whole session; Cloud now
        // transparently falls back to on-device instead).
        //
        // Held as a named local (not inline in the `AIConversationEngine`
        // initializer below) specifically so `onCloudFallback` can be wired
        // up right after `liveTranslation` is constructed — the router has
        // to exist before `AIConversationEngine` does (it's one of that
        // type's own init parameters), so it can't reference
        // `liveTranslation` at construction time.
        let transcriberRouter = TranscriptionProviderRouter(
            local: GlassesSpeechTranscriber(),
            cloud: OpenAIRealtimeTranscriber(apiClient: AppContainer.live.apiClient),
            mode: { Self.resolveTranscriptionProviderMode(defaults: .standard) },
            resolveLocale: { Self.resolveOnDeviceLocale(sourceLanguageModeDefaults: .standard) }
        )
        // The ONE canonical Personal AI resolution point for normal G2
        // Conversation, shared by identity between the local (immediate)
        // and remote (DEBUG async) reply generators below — see
        // `PersonalAIContextCache`'s own doc comment for the architectural
        // reasoning.
        let g2PersonalAIContextCache = PersonalAIContextCache()
        let liveTranslation = AIConversationEngine(
            glassesTransport: AppContainer.live.glassesTransport,
            transcriber: transcriberRouter,
            translator: translator,
            agentContextStore: agentContextStore,
            // Suggested-replies restoration pass: local-first, exactly
            // like the transcriber above — `LocalSuggestedReplyGenerator`
            // prefers Apple's on-device `FoundationModels` framework
            // (iOS 26+, Apple Intelligence) and NEVER falls back to
            // Railway/`NetworkSuggestedReplyGenerator` automatically when
            // it's unavailable (device ineligible, Apple Intelligence
            // off, model not ready, or a pre-iOS-26 device) — that would
            // silently reintroduce the exact backend dependency this
            // whole architecture pass removes. `NetworkSuggestedReplyGenerator`
            // itself is untouched and still fully available for an
            // explicit, opt-in cloud-replies wiring in the future; it's
            // simply no longer the default. Failures of either kind never
            // reach here either way — `AIConversationEngine
            // .generateSuggestedReplies` catches everything and simply
            // skips display; translation is a completely independent,
            // higher-priority pipeline (§4/§8 of this pass's own
            // requirements).
            //
            // Phase 3 — Personal AI → G2: the local reply generator is wrapped
            // in `PersonalAIContextEnrichingSuggestedReplyGenerator`, injected
            // through this SAME `SuggestedReplyGenerating` parameter. It reads
            // the local Personal AI context (`PersonalAIContainer.live` — no
            // CloudKit, no R2, no network) and folds it into the reply prompt;
            // every failure path (no memory / memory disabled / timeout /
            // account switch) delegates to `LocalSuggestedReplyGenerator`
            // unchanged. `AIConversationEngine` knows nothing about Personal AI.
            //
            // `g2PersonalAIContextCache` (below) is shared, by identity, with
            // `remoteG2ReplyGenerator(cache:)` — the fix for Personal AI
            // context resolution being "optional enrichment attached only to
            // certain providers": the local pass here (almost always the
            // first to reach any given turn) resolves it ONCE; the async
            // remote pass, scheduled strictly afterward, reuses that exact
            // result instead of independently re-querying retrieval. See
            // `PersonalAIContextCache`'s own doc comment.
            // Shared knowledge → G2: the local decorator now ALSO answers a
            // question the other person asks the wearer from the shared
            // Personal AI memory — see `makeLocalG2ReplyGenerator`. What the
            // wearer tells Personal AI on G2 is remembered by the JARVIS
            // pipeline itself (`personalAIAnswerer`).
            replyGenerator: Self.makeLocalG2ReplyGenerator(
                base: LocalSuggestedReplyGenerator(),
                contextBuilder: PersonalAIContainer.live.contextBuilder,
                ownerID: { PersonalAIContainer.live.ownerBox.ownerID },
                conversationProfile: { Self.resolveConversationProfile(defaults: .standard) },
                modelProvider: PersonalAIContainer.live.modelProvider,
                contextCache: g2PersonalAIContextCache
            ),
            // RECOVERY, REVISED: the fabrication that motivated setting this
            // to `nil` outright traced to the ordinary-turn AMBIENT
            // ENRICHMENT path, not to the remote tier's mere presence — see
            // `PersonalAIContextEnrichingSuggestedReplyGenerator
            // .generateReplies`'s own "RECOVERY" comment: that decorator now
            // ALWAYS falls through to `base.generateReplies` unenriched for
            // an ordinary turn, for BOTH the local and this remote pass
            // (same decorator type, same unconditional cut). Re-wiring
            // `remoteG2ReplyGenerator(cache:)` here restores the composition
            // to its designed shape (`PersonalAIRemoteDevFlag`-gated,
            // fail-safe, DEBUG-only) without reopening that fabrication
            // path: `PersonalAIModelReplyGenerator.generateReplies` itself
            // *requires* a non-empty `context.personalAIContext` block
            // (`guard let block = context.personalAIContext... else throw
            // .noPersonalization`) and the decorator no longer ever supplies
            // one for an ordinary turn — so even wired back in, this pass
            // cannot currently serve a real request; it can only ever
            // no-op-throw straight to the local/lightweight fallback below
            // it. Making it ACTUALLY serve ordinary G2 turns again would
            // mean either changing that guard (a provider contract change)
            // or re-enabling ordinary-turn enrichment (the memory path this
            // recovery specifically disconnected) — both out of scope this
            // task. See `AIConversationEngine.enhanceRepliesRemotely` and
            // `PersonalAIContextEnrichingSuggestedReplyGenerator`'s own
            // "RECOVERY" comment for the matching local-side cut.
            glassesChatProvider: glassesChatProvider,
            remoteReplyGenerator: Self.remoteG2ReplyGenerator(cache: g2PersonalAIContextCache),
            // JARVIS shared pipeline: a G2 Personal AI question is answered
            // by the SAME `PersonalAIService.turnPipeline` AI Chat uses (its
            // own "Even G2" conversation), never by the reply decorators
            // above — see `AIConversationEngine.answerAskPersonalAITurn`.
            personalAIAnswerer: personalAIService,
            // Personal AI listens by itself whenever G2 is connected and
            // Live Translation is not running — no tap (user-approved
            // automatic microphone, 2026-12-02).
            autoStartPersonalAI: true
        )
        transcriberRouter.onCloudFallback = { [weak liveTranslation] error in
            liveTranslation?.noteCloudFallback(error)
        }
        _liveTranslation = State(initialValue: liveTranslation)
        #if DEBUG
        // Physical-retest forensic diagnostic (Part A/C) — logged once at
        // launch so a physical-device console capture settles, with
        // certainty, whether the DEBUG-only remote-enhancement path
        // (`enhanceRepliesRemotely`) was ever in play for that run. No
        // secret, credential, or endpoint value.
        DiagnosticTrace.log("G2_COMPOSITION", "remoteDevFlagEnabled=\(PersonalAIRemoteDevFlag.isEnabled)")
        #endif
        AppLogger.personalAI.notice("G2_COMPOSITION remoteDevFlagEnabled=\(PersonalAIRemoteDevFlag.isEnabled, privacy: .public)")
    }

    /// Reads the SAME persisted `sourceLanguageMode` UserDefaults key
    /// `AIConversationEngine` itself owns (`com.evenai.liveTranslation.sourceLanguageMode`)
    /// directly, rather than threading a `AIConversationEngine`
    /// reference into `TranscriptionProviderRouter` — avoids a circular
    /// construction dependency (the router has to exist before
    /// `AIConversationEngine` does, since it's one of that type's own
    /// init parameters). `.auto`'s on-device locale defaults to the
    /// device's own current region if it's one of the three primary
    /// source languages, else `en-US` — see `SourceLanguageMode
    /// .onDeviceLocaleIdentifier`'s own doc comment for why true
    /// mid-conversation on-device language auto-switching isn't attempted.
    private static func resolveOnDeviceLocale(sourceLanguageModeDefaults defaults: UserDefaults) -> Locale {
        let key = "com.evenai.liveTranslation.sourceLanguageMode"
        if let saved = defaults.string(forKey: key),
           let mode = SourceLanguageMode(rawValue: saved),
           let identifier = mode.onDeviceLocaleIdentifier {
            return Locale(identifier: identifier)
        }
        let deviceLanguage = Locale.autoupdatingCurrent.language.languageCode?.identifier ?? "en"
        switch deviceLanguage {
        case "de": return Locale(identifier: "de-DE")
        case "pl": return Locale(identifier: "pl-PL")
        default: return Locale(identifier: "en-US")
        }
    }

    /// Reads the SAME persisted `transcriptionProviderMode` key
    /// `AIConversationEngine` owns, for the same circular-dependency
    /// reason as `resolveOnDeviceLocale(sourceLanguageModeDefaults:)`
    /// above. `static` (not an instance method) deliberately — this
    /// closure is captured inside `init()`, before `self` is fully
    /// initialized, so it must not reference `self` at all.
    private static func resolveTranscriptionProviderMode(defaults: UserDefaults) -> TranscriptionProviderMode {
        let key = "com.evenai.liveTranslation.transcriptionProviderMode"
        guard let saved = defaults.string(forKey: key),
              let mode = TranscriptionProviderMode(rawValue: saved)
        else { return .auto }
        return mode
    }

    /// Reads the SAME persisted `conversationProfile` key `AIConversationEngine`
    /// owns (`com.evenai.liveTranslation.conversationProfile`) — so the Phase 3
    /// Personal AI reply-enrichment decorator can shape its guidance by profile
    /// without ever holding a reference to the engine (which does not exist yet
    /// at the point the decorator is constructed). Mirrors
    /// `resolveTranscriptionProviderMode` exactly.
    private static func resolveConversationProfile(defaults: UserDefaults) -> ConversationProfile {
        let key = "com.evenai.liveTranslation.conversationProfile"
        guard let saved = defaults.string(forKey: key),
              let profile = ConversationProfile(rawValue: saved)
        else { return .auto }
        return profile
    }

    /// The production local/immediate G2 reply generator — the ONE place it
    /// is composed, so tests exercise exactly this wiring with injected
    /// stores/providers. `modelProvider` is the SAME router AI Chat uses
    /// (Apple → remote when enabled → heuristic), used by
    /// `G2ListenerQuestionAnswerer`: an ordinary conversation turn in which
    /// the other person asks the wearer about themselves is answered from
    /// the shared memory (same `contextBuilder`, same store as AI Chat).
    /// Single-tap Ask Personal AI never reaches this generator — the engine
    /// hands it to the JARVIS pipeline (`personalAIAnswerer`).
    static func makeLocalG2ReplyGenerator(
        base: any SuggestedReplyGenerating,
        contextBuilder: any PersonalAIContextBuilding,
        ownerID: @escaping @Sendable () -> String?,
        conversationProfile: @escaping @Sendable () -> ConversationProfile,
        modelProvider: any PersonalAIModelProviding,
        contextCache: PersonalAIContextCache = PersonalAIContextCache()
    ) -> PersonalAIContextEnrichingSuggestedReplyGenerator {
        PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: base,
            contextBuilder: contextBuilder,
            ownerID: ownerID,
            conversationProfile: conversationProfile,
            contextCache: contextCache,
            listenerAnswerer: G2ListenerQuestionAnswerer(contextBuilder: contextBuilder, modelProvider: modelProvider)
        )
    }

    /// Phase 3 — G2 → Personal AI remote reasoning. Returns the optional
    /// asynchronous remote reply generator for `AIConversationEngine`, or
    /// `nil` when the DEBUG-only `PersonalAIRemoteDevFlag` is off — which is
    /// always the case in a Release build (`PersonalAIRemoteDevFlag.isEnabled`
    /// is hardcoded `false` there and `.auth` / `.transport` are `nil`, so
    /// there is nothing to construct a working remote tier from). When
    /// present it wraps `PersonalAIModelReplyGenerator` — a
    /// `SuggestedReplyGenerating` over the *same* `any PersonalAIModelProviding`
    /// router Personal AI Chat uses — in the same
    /// `PersonalAIContextEnrichingSuggestedReplyGenerator` decorator as the
    /// local path, so memory retrieval, rendering, `memoryEnabled == false`
    /// handling, and owner-switch discards are all reused, not re-implemented.
    /// No OpenAI type, URL, or credential appears here or in any type this
    /// returns.
    ///
    /// `internal` (not `private`) only so a wiring test can assert the
    /// Release-safe `nil` result when `PersonalAIRemoteDevFlag` is off.
    ///
    /// `cache`: the SAME `PersonalAIContextCache` instance `init()` passes
    /// to the local decorator — the whole point of this parameter. A
    /// default of a fresh, unshared cache keeps every existing call site
    /// (the wiring test above) compiling and behaving unchanged; only
    /// `init()`'s real production call passes the shared one explicitly.
    static func remoteG2ReplyGenerator(cache: PersonalAIContextCache = PersonalAIContextCache()) -> (any SuggestedReplyGenerating)? {
        guard PersonalAIRemoteDevFlag.isEnabled else { return nil }
        return PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: PersonalAIModelReplyGenerator(
                provider: PersonalAIContainer.live.modelProvider,
                mode: {
                    switch Self.resolveConversationProfile(defaults: .standard) {
                    case .meeting: return .meeting
                    case .conversation, .auto: return .conversation
                    }
                }
            ),
            contextBuilder: PersonalAIContainer.live.contextBuilder,
            ownerID: { PersonalAIContainer.live.ownerBox.ownerID },
            conversationProfile: { Self.resolveConversationProfile(defaults: .standard) },
            contextCache: cache,
            // Personal AI → G2 V2 — the one isolated boundary (see
            // `PersonalAIKnowledgeAdapter`'s own doc comment). Wired ONLY
            // here, not into the local/immediate decorator above: the
            // local pass stays exactly as fast as the accepted baseline
            // (bare context, zero retrieval latency); only this
            // already-asynchronous, already-grace-windowed remote pass
            // ever resolves knowledge, over the SAME shared
            // `PersonalAIContainer.live.contextBuilder` AI Chat itself
            // uses — one store, one retrieval implementation, no second
            // memory path.
            knowledgeAdapter: PersonalAIKnowledgeAdapter(contextBuilder: PersonalAIContainer.live.contextBuilder)
        )
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(appState)
                .environment(authState)
                .environment(liveTranslation)
                .environment(agentContextStore)
                .environment(glassesChatProvider)
                .environment(personalAI)
                .environment(\.languageTranslator, languageTranslator)
                .environment(\.chatService, AppContainer.live.chatService)
                .environment(\.glassesTransport, AppContainer.live.glassesTransport)
        }
        .modelContainer(PersistenceController.shared)
    }
}
