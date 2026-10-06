import Foundation

/// **Phase 3 — Personal AI → G2 Integration.**
///
/// A `SuggestedReplyGenerating` **decorator** that folds the *local* Personal
/// AI context into the reply-generation request, then delegates to a wrapped
/// base generator. It is the single, narrow seam through which Personal AI
/// influences G2 suggested replies — nothing above it
/// (`AIConversationEngine`, translation, transcription, the G2 transport)
/// changes, and nothing about it is a hard dependency:
///
/// - Personal AI is an **optional advisory layer**. Any failure — no relevant
///   memory, memory disabled, a slow/hung context build past the enrichment
///   budget, an account switch mid-build — falls through to
///   `base.generateReplies(for:context:)` with the **un-enriched** context, so
///   the existing local reply behaviour is byte-for-byte preserved.
/// - **Caller cancellation is distinct from a Personal AI failure.** A
///   `CancellationError` (a newer utterance superseded this turn) is
///   re-thrown, never turned into a stale "successful" result.
/// - **Single-pass:** `base.generateReplies` is invoked **exactly once** per
///   call (zero times only if the caller cancelled). No base-then-enriched
///   double generation, no publish/replace, no flicker.
/// - It owns **only** enrichment. Not transcription, translation, the
///   microphone, glasses rendering, the G2 transport, persistence, cloud
///   sync, authentication, or memory extraction.
struct PersonalAIContextEnrichingSuggestedReplyGenerator: SuggestedReplyGenerating {

    private let base: any SuggestedReplyGenerating
    private let contextBuilder: any PersonalAIContextBuilding
    /// The Personal AI owner identity *right now* — read fresh, snapshotted at
    /// the start of a call and re-checked before use, so an account switch
    /// during an in-flight build discards that build's enrichment.
    private let ownerID: @Sendable () -> String?
    /// The current AI Conversation presentation profile — read from the same
    /// persisted key `AIConversationEngine` owns, so this type never references
    /// the engine.
    private let conversationProfile: @Sendable () -> ConversationProfile
    private let config: PersonalAIReplyEnrichmentConfig
    /// **Single-tap "Ask Personal AI."** The SAME provider-independent
    /// `PersonalAIModelProviding` router Personal AI Chat uses
    /// (`PersonalAIContainer.live.modelProvider` — Apple/FoundationModels
    /// → remote Personal AI when enabled → the deterministic heuristic
    /// fallback), reused here rather than a second G2-only implementation.
    /// `nil` is a safe, backward-compatible default: every existing call
    /// site (production's non-Ask-AI wiring history, every existing test)
    /// keeps compiling and behaving unchanged; a turn that somehow reaches
    /// `askPersonalAIAnswerReplies` with this `nil` fails gracefully
    /// (`[]`), never a crash.
    private let askPersonalAIProvider: (any PersonalAIModelProviding)?
    /// **The canonical, single-resolution-per-turn cache.** `EvenAIApp`
    /// constructs the local (immediate) and remote (DEBUG async) reply
    /// generators as TWO separate instances of this type — before this,
    /// each independently ran its own `enrichmentBlock`, meaning Personal
    /// AI context was resolved twice per turn, on its own timeout, with no
    /// guarantee both resolutions agreed. Sharing ONE `PersonalAIContextCache`
    /// instance between both (`EvenAIApp` passes the identical cache to
    /// both constructions) makes the FIRST caller for a given turn the one
    /// true resolution — every generator that can produce the final
    /// visible reply for that turn (`FoundationModelsReplyGenerator`,
    /// `LightweightLocalReplyGenerator`, `PersonalAIModelReplyGenerator`)
    /// now reads the SAME resolved context, not three independent
    /// opportunities for it to silently diverge or go missing. Defaults to
    /// a fresh, single-use cache so every existing call site (tests, the
    /// two SwiftUI-preview `AIConversationEngine` constructions) keeps
    /// compiling and behaving unchanged — only `EvenAIApp`'s real
    /// production wiring passes a cache explicitly shared between both
    /// instances.
    private let contextCache: PersonalAIContextCache
    /// **Personal AI → G2 V2 — the one isolated boundary.** See
    /// `PersonalAIKnowledgeAdapter`'s own doc comment for the full
    /// architecture. `nil` (the default) is the exact pre-V2 shape: every
    /// existing call site (tests, the local/immediate decorator instance —
    /// see `EvenAIApp.init()`) keeps compiling and behaving byte-for-byte
    /// unchanged. Only `EvenAIApp`'s REMOTE decorator construction passes
    /// one — the local/immediate pass stays exactly as fast as the accepted
    /// baseline; only the already-asynchronous, already-grace-windowed
    /// remote pass ever waits on knowledge resolution.
    private let knowledgeAdapter: (any PersonalAIKnowledgeResolving)?

    init(
        base: any SuggestedReplyGenerating,
        contextBuilder: any PersonalAIContextBuilding,
        ownerID: @escaping @Sendable () -> String?,
        conversationProfile: @escaping @Sendable () -> ConversationProfile,
        config: PersonalAIReplyEnrichmentConfig = .default,
        askPersonalAIProvider: (any PersonalAIModelProviding)? = nil,
        contextCache: PersonalAIContextCache = PersonalAIContextCache(),
        knowledgeAdapter: (any PersonalAIKnowledgeResolving)? = nil
    ) {
        self.base = base
        self.contextBuilder = contextBuilder
        self.ownerID = ownerID
        self.conversationProfile = conversationProfile
        self.config = config
        self.askPersonalAIProvider = askPersonalAIProvider
        self.contextCache = contextCache
        self.knowledgeAdapter = knowledgeAdapter
    }

    func generateReplies(for turn: ConversationTurn, context: SuggestedReplyContext) async throws -> [SuggestedReply] {
        // Caller already cancelled → this whole turn is obsolete. Never a base call.
        try Task.checkCancellation()

        let ownerAtStart = ownerID()

        // --- Single-tap "Ask Personal AI" (explicit invocation) --------
        // Checked FIRST, ahead of the narrow `ProfileQuestionDetector`
        // gate below: an explicit physical tap is the intent signal, not
        // the question's own phrasing — per the read-only audit's finding
        // that a general question ("Який мій пріоритет у Aurora?") never
        // matched `ProfileQuestionDetector`'s closed phrase table and so
        // fell through to ordinary suggested-reply drafting. `turn
        // .isAskPersonalAIQuery` is set exclusively by
        // `AIConversationEngine.prepareAndDispatch(final:)` consuming an
        // armed single-tap — never inferred from text here.
        if turn.isAskPersonalAIQuery {
            do {
                return try await askPersonalAIAnswerReplies(turn: turn, context: context, ownerAtStart: ownerAtStart)
            } catch is CancellationError {
                DiagnosticTrace.log("G2_ASK_AI_RESULT", "cancelled turnID=\(turn.id)")
                throw CancellationError()
            } catch {
                // Fail gracefully — never fall through to ordinary
                // suggested-reply drafting for an explicitly-invoked
                // Personal AI question.
                #if DEBUG
                DiagnosticTrace.log("G2_ASK_AI_RESULT", "produced=false turnID=\(turn.id) reason=\(type(of: error))")
                #endif
                return []
            }
        }

        // --- Direct Personal AI intent gate ---------------------------
        // Conservative and deterministic: reuses the SAME multilingual
        // profile-question detector (`ProfileQuestionDetector`) Personal AI
        // Chat already answers "Як мене звати?"/"What's my name?" from.
        // Checked first, on the raw turn text alone — negligible cost for
        // the overwhelming majority of turns, which are ordinary
        // conversation and simply don't match. Only a high-confidence
        // self/profile question routes here; second-person small talk
        // ("what's YOUR name?"), greetings, and every other statement fall
        // through unchanged to the existing enrichment + reply path below.
        // See `directAnswerReplies` for why this never falls through to
        // `base` once a direct question is recognised.
        let directAsks = ProfileQuestionDetector().aspects(in: turn.originalText)
        #if DEBUG
        // Physical G2 trace. No user content — a boolean/count/enum label
        // only, never the transcript or a memory value.
        DiagnosticTrace.log("G2_DIRECT_INTENT", "evaluated=\(!directAsks.isEmpty) turnID=\(turn.id) aspectCount=\(directAsks.count) reason=\(directAsks.isEmpty ? "noMatch" : "profileQuestion")")
        DiagnosticTrace.log("G2_ROUTE", "\(directAsks.isEmpty ? "conversation" : "personalAI") turnID=\(turn.id)")
        #endif
        if !directAsks.isEmpty {
            do {
                return try await directAnswerReplies(asks: directAsks, turn: turn, context: context, ownerAtStart: ownerAtStart)
            } catch is CancellationError {
                DiagnosticTrace.log("PERSONAL_AI_DIRECT_ANSWER", "cancelled turnID=\(turn.id)")
                throw CancellationError()
            } catch {
                // Fail gracefully — never fall through to "draft a reply to
                // say", which is the wrong semantic for a question that was
                // never addressed to another person.
                DiagnosticTrace.log("PERSONAL_AI_DIRECT_ANSWER", "failed turnID=\(turn.id) reason=\(type(of: error))")
                return []
            }
        }

        // --- RECOVERY: ordinary-turn ambient enrichment DISABLED --------
        // Physical acceptance of this path (canonical-context refactor +
        // production semantic-scorer/fallback work + anti-fabrication
        // hardening, several rounds) still failed on-device: G2 Suggested
        // Replies for ordinary conversation remained unreliable — sometimes
        // missing a known fact, sometimes (via the DEBUG remote tier)
        // inventing an unsupported one. Per explicit instruction, this is
        // no longer patched incrementally. The two gates above (single-tap
        // Ask Personal AI; `ProfileQuestionDetector`'s narrow direct-answer
        // question route) are UNCHANGED and still fully active — only
        // AMBIENT enrichment of an ordinary conversational turn's suggested
        // replies is turned off here, unconditionally, restoring exactly
        // the `enrichment == nil` fallback this type already used for
        // every failure case: `base.generateReplies` with the
        // un-enriched context, byte-for-byte the pre-Phase-3 behavior.
        //
        // Nothing below this point is deleted: `enrichmentBlock`,
        // `resolvePersonalContext`, `PersonalAIContextCache`, and every
        // retrieval/grounding/anti-fabrication mechanism they call remain
        // in place, still directly unit-tested, available for a future
        // caller — just not this ambient path anymore.
        //
        // --- V2: PersonalAIKnowledgeAdapter — OPTIONAL enrichment ------
        // `knowledgeAdapter` is `nil` everywhere except `EvenAIApp`'s
        // REMOTE decorator construction (see this type's own doc comment
        // on the property). When absent, or when resolution finds/returns
        // nothing, this is IDENTICAL to the line above — the exact
        // accepted baseline, byte-for-byte. `resolve(_:)` never throws
        // (see `PersonalAIKnowledgeResolving`'s own contract) and is
        // scoped to THIS call only — nothing shared, nothing cached across
        // turns — so a slow/late resolution can only ever affect THIS
        // turn's own result, never a later one.
        guard let knowledgeAdapter else {
            return try await base.generateReplies(for: turn, context: context)
        }
        let knowledge = await knowledgeAdapter.resolve(
            PersonalKnowledgeQuery(
                currentUtterance: turn.originalText,
                translatedUtterance: turn.ukrainianTranslation,
                recentConversation: context.recentTurns.map(\.originalText),
                now: Date()
            )
        )
        try Task.checkCancellation()
        #if DEBUG
        DiagnosticTrace.log(
            "G2_PERSONAL_KNOWLEDGE",
            "turnID=\(turn.id) retrievalAttempted=yes selectedCount=\(knowledge.facts.count)"
        )
        #endif
        guard !knowledge.isEmpty else {
            #if DEBUG
            DiagnosticTrace.log("G2_PERSONAL_ENRICHMENT", "turnID=\(turn.id) knowledgeInjected=no factCount=0")
            #endif
            return try await base.generateReplies(for: turn, context: context)
        }

        var enriched = context
        enriched.personalAIContext = PersonalAIKnowledgeRenderer.replyBlock(
            from: knowledge, profile: conversationProfile()
        )
        #if DEBUG
        DiagnosticTrace.log("G2_PERSONAL_ENRICHMENT", "turnID=\(turn.id) knowledgeInjected=yes factCount=\(knowledge.facts.count)")
        #endif
        return try await base.generateReplies(for: turn, context: enriched)
    }

    /// The rendered prose block plus its structured companion — see
    /// `SuggestedReplyContext.personalAIRelevantFact`'s own doc comment for
    /// why a generator needs both. `internal` (not `private`) so
    /// `PersonalAIContextCache` — a sibling type in this file, shared by
    /// reference between this decorator's local and remote instances — can
    /// name it too.
    struct EnrichmentResult {
        var block: String
        var relevantFact: MemoryRecord?
    }

    /// The canonical, single-resolution-per-turn entry point. The FIRST
    /// caller for a given `turn.id` (in production, almost always the
    /// immediate local pass, since it always runs before the DEBUG remote
    /// pass is even scheduled) actually resolves via `resolvePersonalContext`;
    /// every other caller for that SAME turn — the remote pass, running as
    /// a separate `PersonalAIContextEnrichingSuggestedReplyGenerator`
    /// instance sharing this decorator's `contextCache` — reuses that exact
    /// result instead of independently re-querying retrieval. A thrown
    /// error (timeout/cancellation) is never cached, so a second caller
    /// that arrives after a first caller's timeout still gets its own
    /// fresh attempt rather than inheriting a stale failure.
    private func enrichmentBlock(
        for turn: ConversationTurn,
        base: SuggestedReplyContext,
        ownerAtStart: String?
    ) async throws -> EnrichmentResult? {
        let (result, wasCached) = try await contextCache.resolve(turnID: turn.id) {
            try await self.resolvePersonalContext(for: turn, base: base, ownerAtStart: ownerAtStart)
        }
        #if DEBUG
        DiagnosticTrace.log(
            "G2_CANONICAL_CONTEXT",
            "turnID=\(turn.id) relevantPersonalKnowledgeCount=\(result?.relevantFact == nil ? 0 : 1) "
                + "hasHighConfidenceGrounding=\(result?.relevantFact != nil ? "yes" : "no") "
                + "providerCandidates=foundationModels,remote,lightweight resolvedFromCache=\(wasCached ? "yes" : "no")"
        )
        #endif
        // A cached hit skipped `resolvePersonalContext`'s own owner check
        // (it only runs on a genuine cache miss) — re-validate here too, so
        // an account switch between the first and second caller for the
        // same turn still discards the second caller's use of it, exactly
        // as the uncached path always has.
        guard ownerID() == ownerAtStart else { return nil }
        return result
    }

    /// The rendered enrichment result, or `nil` when there is nothing usable
    /// (memory disabled, no personalisation, account switched mid-build).
    /// Throws `CancellationError` on caller cancellation and
    /// `EnrichmentTimedOut` when the build exceeds `config.enrichmentTimeout`.
    private func resolvePersonalContext(
        for turn: ConversationTurn,
        base: SuggestedReplyContext,
        ownerAtStart: String?
    ) async throws -> EnrichmentResult? {
        let request = PersonalAIContextRequest(
            surface: config.surface,
            userMessage: turn.originalText,
            recentConversation: base.recentTurns
                .suffix(config.maxRecentConversationLines)
                .map(\.originalText),
            conversationID: nil,
            tokenBudget: config.contextTokenBudget,
            now: Date()
        )

        let builder = contextBuilder
        let personal = try await Self.withEnrichmentTimeout(config.enrichmentTimeout) {
            await builder.buildContext(request)
        }

        // Re-validate BEFORE the result can influence anything.
        try Task.checkCancellation()
        guard ownerID() == ownerAtStart else {
            DiagnosticTrace.log("PERSONAL_AI_ENRICH", "discarded turnID=\(turn.id) reason=ownerChanged")
            return nil
        }
        #if DEBUG
        // Consolidated — this line used to duplicate itself under a second
        // tag (`G2_MEMORY`) right after the `hasPersonalization` guard
        // below; same information, kept once, now that `G2_CANONICAL_CONTEXT`
        // (in `enrichmentBlock`, the cache-aware caller) is the higher-level
        // summary a physical trace should read first.
        DiagnosticTrace.log("G2_MEMORY_ENRICHMENT", "retrievalInvoked=true resultCount=\(personal.relevantMemories.count) turnID=\(turn.id)")
        #endif
        guard !personal.memoryDisabled, personal.hasPersonalization else { return nil }

        let rendered = PersonalAIReplyContextRenderer.replyBlock(
            from: personal,
            profile: conversationProfile()
        )
        guard !rendered.isEmpty else { return nil }

        // The SAME single most-relevant record for the CURRENT turn's own
        // text, structured — for `LightweightLocalReplyGenerator` (no NLU,
        // cannot read `rendered`). Reuses `HeuristicPersonalAIModelProvider
        // .connectsToMessage` — the exact relevance judgment Personal AI
        // Chat's own non-LLM tier already uses — and the same
        // project → person → general-memory priority that tier applies, so
        // this is not a second, independently-tuned relevance mechanism.
        let lexicallyConnected = [personal.relevantProjects, personal.relevantPeople, personal.relevantMemories]
            .lazy
            .compactMap { records in records.first { HeuristicPersonalAIModelProvider.connectsToMessage($0, turn.originalText) } }
            .first

        // Cross-language/paraphrase gap (physical regression: retrieval's
        // `MemoryRetriever` semantic fallback now finds "Моє хобі —
        // плавання." for "What do you do in your free time?", but
        // `connectsToMessage` above is STILL lexical-only and can never
        // agree — so `LightweightLocalReplyGenerator`, the tier physically
        // confirmed to win when Apple Intelligence is unavailable, stayed
        // exactly as ungrounded as before that fix). `MemoryRetriever`'s
        // own semantic-candidate branch (see its own doc comment) is
        // ALREADY current-turn-gated the same way this needs to be — it
        // only admits anything through this path when the LEXICAL/recent-
        // context gate found NOTHING and the CURRENT utterance itself asks
        // about the listener (`PersonalQuestionShape.asksAboutTheListener`).
        // Re-checking that exact same condition here (not a new, looser
        // one) is how this stays safe: it only trusts the top-ranked
        // candidate as a current-turn fallback in PRECISELY the situation
        // where retrieval's own admission was already current-turn-scoped,
        // never for a record that merely rode in on stale recent-context
        // continuity (`MemoryRetriever`'s `recentContextConnection` path,
        // which this check cannot distinguish from — so it stays deferred
        // to `lexicallyConnected` first, and only used as a fallback).
        // Concrete bug found via a production-composition test with
        // MULTIPLE stored facts (the realistic case — a real user
        // accumulates many): taking the top-SCORED candidate blindly
        // (`.first`) could pick a record `LightweightLocalReplyGenerator`
        // structurally cannot turn into a reply at all (e.g. a `.profile`
        // name fact — already owned by the separate direct-answer gate
        // above, which never runs for an ordinary question like this one —
        // scores highest on `confirmed`/`importance` alone), silently
        // starving out a lower-ranked but ACTUALLY usable one (the hobby
        // fact) that was sitting right behind it in the same bounded set.
        // Preferring the first EXTRACTABLE candidate — reusing the exact
        // same three extractors `LightweightLocalReplyGenerator` itself
        // uses, not a new relevance judgment — fixes that without
        // widening what's admitted or loosening any guard above.
        let semanticFallback: MemoryRecord? = {
            guard lexicallyConnected == nil, PersonalQuestionShape.asksAboutTheListener(turn.originalText) else { return nil }
            let candidates = personal.relevantProjects + personal.relevantPeople + personal.relevantMemories
            let extractable = candidates.first {
                HeuristicMemoryExtractor.copulaValue(in: $0.canonicalContent) != nil
                    || HeuristicMemoryExtractor.temporalEventValue(in: $0.canonicalContent) != nil
                    || HeuristicMemoryExtractor.projectValue(in: $0.canonicalContent) != nil
            }
            return extractable ?? candidates.first
        }()

        let relevantFact = lexicallyConnected ?? semanticFallback

        // TEMPORARY runtime-forensic trace (physical G2 memory-grounding
        // investigation). `generatorContextMemoryCount` is what actually
        // reaches `context.personalAIContext` (the prose block an LLM tier
        // reads); `structuredFactSelected` is whether `personalAIRelevantFact`
        // (what the non-LLM `LightweightLocalReplyGenerator` tier can read)
        // was ALSO set — these can legitimately differ (see that type's own
        // doc comment: its selection is lexical-only `connectsToMessage`,
        // narrower than what the prose block may now carry via the
        // semantic/cross-language retrieval fallback). Temporal/supersession
        // filtering isn't a separate step to report on here — it already
        // happened upstream, inside `MemoryRetriever`/`MemoryMaintenance`,
        // before any of these records existed in `personal` at all.
        #if DEBUG
        DiagnosticTrace.log(
            "G2_MEMORY_CONTEXT",
            "generatorContextMemoryCount=\(personal.relevantMemories.count + personal.relevantProjects.count + personal.relevantPeople.count) "
                + "bounded=yes structuredFactSelected=\(relevantFact != nil ? "yes" : "no") "
                + "structuredFactSource=\(lexicallyConnected != nil ? "lexical" : (semanticFallback != nil ? "semanticFallback" : "none")) "
                + "structuredFactCategory=\(relevantFact?.category.rawValue ?? "none") turnID=\(turn.id)"
        )
        #endif
        return EnrichmentResult(block: rendered, relevantFact: relevantFact)
    }

    /// High-confidence direct Personal AI questions ("Як мене звати?",
    /// "What's my name?") bypass reply drafting entirely and answer
    /// directly from the user's own stored `.profile` facts — never
    /// invented, never routed through a "suggest something to say" prompt.
    /// Reuses `HeuristicPersonalAIModelProvider.directProfileAnswer`, the
    /// exact deterministic, multilingual, non-fabricating mechanism
    /// Personal AI Chat already answers these from: no second memory
    /// system, no duplicated profile logic, no new detector.
    ///
    /// Deliberately kept to the deterministic heuristic tier rather than
    /// the full on-device/remote model waterfall `PersonalAIModelProviding`
    /// offers: `directProfileAnswer`'s answers are short, template-bounded
    /// sentences that fit G2's tiny display by construction, where a model
    /// tier's answer length and latency are unbounded and this path must
    /// never put continuous listening or the reply budget at risk to reach
    /// one. Extending this to a length-capped model-tier answer is a future
    /// increment once physical hardware testing has validated the budget,
    /// mirroring how `PersonalAIModelReplyGenerator` already treats its own
    /// model tier for ordinary G2 replies.
    ///
    /// Returns `[]` — never throws for "nothing found" — whenever memory is
    /// disabled, nothing on file answers the question, or the answer would
    /// not fit G2's existing reply character budget: a recognised direct
    /// question must never fabricate an answer and must never fall back to
    /// a generic conversational reply, so "no answer" always means no
    /// replies at all for this turn, not a wrong-semantic substitute.
    private func directAnswerReplies(
        asks: Set<ProfileAspect>,
        turn: ConversationTurn,
        context: SuggestedReplyContext,
        ownerAtStart: String?
    ) async throws -> [SuggestedReply] {
        let request = PersonalAIContextRequest(
            surface: config.surface,
            userMessage: turn.originalText,
            recentConversation: context.recentTurns
                .suffix(config.maxRecentConversationLines)
                .map(\.originalText),
            conversationID: nil,
            tokenBudget: config.contextTokenBudget,
            now: Date()
        )

        let builder = contextBuilder
        let personal = try await Self.withEnrichmentTimeout(config.enrichmentTimeout) {
            await builder.buildContext(request)
        }

        // Re-validate BEFORE the result can influence anything — same
        // discipline as `enrichmentBlock`.
        try Task.checkCancellation()
        guard ownerID() == ownerAtStart else {
            DiagnosticTrace.log("PERSONAL_AI_DIRECT_ANSWER", "discarded turnID=\(turn.id) reason=ownerChanged")
            return []
        }
        guard !personal.memoryDisabled else { return [] }

        let profileFacts = personal.relevantMemories.filter { $0.category == .profile }
        #if DEBUG
        // Counts only — never a fact's content.
        DiagnosticTrace.log("G2_MEMORY", "retrievalInvoked=true resultCount=\(profileFacts.count) turnID=\(turn.id) route=personalAI")
        DiagnosticTrace.log("G2_PROVIDER", "selected=heuristic turnID=\(turn.id)")
        #endif
        let targetLanguage = HeuristicPersonalAIModelProvider.explicitLanguageOverride(personal)
            ?? HeuristicPersonalAIModelProvider.detectedResponseLanguage(turn.originalText)
        guard let primary = HeuristicPersonalAIModelProvider.directProfileAnswer(asks: asks, facts: profileFacts, language: targetLanguage) else {
            // Recognised as a direct question but nothing on file answers
            // it — never fabricate, never fall back to a generic reply.
            DiagnosticTrace.log("PERSONAL_AI_DIRECT_ANSWER", "noAnswer turnID=\(turn.id)")
            #if DEBUG
            DiagnosticTrace.log("G2_DIRECT_ANSWER", "produced=false turnID=\(turn.id)")
            #endif
            return []
        }
        #if DEBUG
        DiagnosticTrace.log("G2_DIRECT_ANSWER", "produced=true turnID=\(turn.id)")
        #endif
        // The Ukrainian gloss every `SuggestedReply` carries — same
        // deterministic templates, just rendered in Ukrainian, so this
        // needs no translation step. Identical to `primary` when the
        // question was already Ukrainian.
        let ukrainian = HeuristicPersonalAIModelProvider.directProfileAnswer(asks: asks, facts: profileFacts, language: .uk) ?? primary

        // G2's existing display budget — dropped, never truncated, exactly
        // matching `PersonalAIModelReplyGenerator`'s own discipline for
        // ordinary replies. A profile-answer sentence is short by
        // construction; this is a safety net, not the primary control.
        guard primary.count <= GlassesTextPaginator.suggestedReplyCharacterBudget,
              ukrainian.count <= GlassesTextPaginator.suggestedReplyUkrainianCharacterBudget
        else {
            DiagnosticTrace.log("PERSONAL_AI_DIRECT_ANSWER", "droppedOverBudget turnID=\(turn.id)")
            return []
        }

        DiagnosticTrace.log("PERSONAL_AI_DIRECT_ANSWER", "applied turnID=\(turn.id) aspects=\(asks.map(\.rawValue).sorted())")
        return [SuggestedReply(originalLanguageText: primary, ukrainianText: ukrainian, ordering: 0, isDirectAnswer: true)]
    }

    /// **Single-tap "Ask Personal AI."** Unlike `directAnswerReplies`
    /// (narrow, template-only, gated on `ProfileQuestionDetector`), this
    /// answers an ARBITRARY question — the explicit tap is the whole gate,
    /// per this type's own doc comment on `turn.isAskPersonalAIQuery`. It
    /// reuses exactly the pipeline AI Chat already uses successfully:
    /// build full Personal AI context (`.personalChat` surface and token
    /// budget, matching Chat's own scope — an explicitly-invoked question
    /// is a Chat-shaped interaction, not a G2 reply-enrichment one), then
    /// hand it to `askPersonalAIProvider` — the SAME `PersonalAIModelProviding`
    /// router Chat calls (`FallbackPersonalAIModelProvider`: Apple/
    /// FoundationModels → remote Personal AI when enabled → the
    /// deterministic heuristic tier, which never fabricates and never
    /// returns the generic-conversation phrasing that started this whole
    /// investigation). No length-drop safety net here (unlike
    /// `directAnswerReplies`'s template-bounded answers): a longer natural
    /// answer paginates across swipeable pages via `GlassesPresentationLayer
    /// .pages(for:)`'s own `isDirectAnswer` branch — it is not squeezed
    /// against a second suggestion the way an ordinary reply is.
    ///
    /// Returns `[]` — never throws for "nothing found" — whenever memory
    /// is disabled, the provider has nothing configured, or the answer
    /// comes back empty: an explicit Ask AI question must never fabricate
    /// and must never fall back to a generic conversational reply.
    private func askPersonalAIAnswerReplies(
        turn: ConversationTurn,
        context: SuggestedReplyContext,
        ownerAtStart: String?
    ) async throws -> [SuggestedReply] {
        guard let provider = askPersonalAIProvider else {
            #if DEBUG
            DiagnosticTrace.log("G2_ASK_AI_RESULT", "produced=false turnID=\(turn.id) reason=noProvider")
            #endif
            return []
        }

        let request = PersonalAIContextRequest(
            surface: .personalChat,
            userMessage: turn.originalText,
            // Deliberately empty — an Ask AI question is a standalone
            // query against Personal AI memory, not blended with whatever
            // ambient conversation (possibly someone else's speech, or
            // already-filtered Ukrainian) happened right before the tap.
            recentConversation: [],
            conversationID: nil,
            tokenBudget: Self.askPersonalAITokenBudget,
            now: Date()
        )
        let builder = contextBuilder
        let personal = try await Self.withEnrichmentTimeout(config.enrichmentTimeout) {
            await builder.buildContext(request)
        }

        try Task.checkCancellation()
        guard ownerID() == ownerAtStart else {
            DiagnosticTrace.log("PERSONAL_AI_ASK_AI", "discarded turnID=\(turn.id) reason=ownerChanged")
            return []
        }
        #if DEBUG
        DiagnosticTrace.log("G2_ASK_AI_MEMORY", "retrievalInvoked=true resultCount=\(personal.relevantMemories.count) turnID=\(turn.id) memoryDisabled=\(personal.memoryDisabled)")
        #endif
        guard !personal.memoryDisabled else {
            #if DEBUG
            DiagnosticTrace.log("G2_ASK_AI_RESULT", "produced=false turnID=\(turn.id) reason=memoryDisabled")
            #endif
            return []
        }

        let result: PersonalAIGenerationResult
        do {
            result = try await provider.generate(PersonalAIGenerationRequest(
                personalContext: personal,
                messages: [],
                userMessage: turn.originalText
            ))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            #if DEBUG
            DiagnosticTrace.log("G2_ASK_AI_PROVIDER", "failed turnID=\(turn.id) errorType=\(type(of: error))")
            DiagnosticTrace.log("G2_ASK_AI_RESULT", "produced=false turnID=\(turn.id) reason=providerFailed")
            #endif
            return []
        }
        #if DEBUG
        DiagnosticTrace.log("G2_ASK_AI_PROVIDER", "selected=\(result.provider.rawValue) turnID=\(turn.id)")
        #endif

        let answer = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty else {
            #if DEBUG
            DiagnosticTrace.log("G2_ASK_AI_RESULT", "produced=false turnID=\(turn.id) reason=emptyAnswer")
            #endif
            return []
        }

        #if DEBUG
        DiagnosticTrace.log("G2_ASK_AI_RESULT", "produced=true turnID=\(turn.id)")
        #endif
        // No separate Ukrainian gloss is generated — the provider is
        // already asked to (and, for the heuristic tier, deterministically
        // does) answer in the question's own language, which for every
        // example this feature targets ("Як мене звати?", "Який мій
        // пріоритет у Aurora?", …) is already Ukrainian. Answering a
        // non-Ukrainian Ask AI question would show the same text in both
        // fields rather than a translated gloss — a known, minor,
        // documented limitation, not a fabricated translation.
        return [SuggestedReply(originalLanguageText: answer, ukrainianText: answer, ordering: 0, isDirectAnswer: true)]
    }

    /// Matches Personal AI Chat's own context budget (see
    /// `PersonalAIReplyEnrichmentConfig.contextTokenBudget`'s doc comment:
    /// "Smaller than Personal AI Chat's 1200 — a G2 reply prompt needs
    /// only what is relevant to the latest phrase.") An Ask AI question is
    /// explicitly a Chat-shaped interaction, not a reply-drafting one, so
    /// it gets Chat's own budget rather than the tuned-down G2 default.
    private static let askPersonalAITokenBudget = 1200

    struct EnrichmentTimedOut: Error {}

    /// Race `work` against `timeout`. On the caller's task being cancelled,
    /// `Task.sleep` throws `CancellationError` and that propagates unchanged
    /// (so cancellation is never misread as a timeout). On the timeout
    /// elapsing, throws `EnrichmentTimedOut`. Either way the work task is
    /// cancelled and its result — if any — discarded.
    static func withEnrichmentTimeout<T: Sendable>(
        _ timeout: Duration,
        _ work: @escaping @Sendable () async -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { await work() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw EnrichmentTimedOut()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw EnrichmentTimedOut() }
            return first
        }
    }
}

// MARK: - Tuning

/// **The one place** the Phase 3 Personal AI enrichment tuning values live.
/// Initial values are from `PHASE3_PERSONAL_AI_G2_PLAN.md`; they are *starting
/// points* to be adjusted from real-hardware measurement (Slice 5), and are
/// injectable so a test can pin behaviour without waiting real seconds.
/// No `700` / `4` literal appears anywhere else.
struct PersonalAIReplyEnrichmentConfig: Sendable, Equatable {

    /// Approximate token ceiling for the assembled Personal AI context block.
    /// Handed straight to `PersonalAIContextRequest.tokenBudget`; the existing
    /// `PersonalAIContextRenderer` does the priority-aware, lowest-first
    /// trimming. Smaller than Personal AI Chat's 1200 — a G2 reply prompt
    /// needs only what is relevant to the latest phrase.
    var contextTokenBudget: Int

    /// Hard bound on how long the context build (retrieval + assembly) may run
    /// before the decorator abandons it and delegates to the base generator.
    /// **Strictly inside** `AIConversationEngine.repliesTimeout` (15 s) — a
    /// slow retrieval can never extend the reply budget the engine already
    /// enforces, and never affects translation or listening.
    var enrichmentTimeout: Duration

    /// The retrieval surface — always `.g2Replies` for this path, so
    /// `.g2Replies`-scoped rules/memories apply and `.personalChat`-scoped ones
    /// do not.
    var surface: PersonalAISurface

    /// How many recent turns' text to pass as retrieval context. The engine
    /// already caps `recentTurns` to 6; trimmed here because reply relevance
    /// depends overwhelmingly on the latest phrase.
    var maxRecentConversationLines: Int

    static let `default` = PersonalAIReplyEnrichmentConfig(
        contextTokenBudget: 700,
        enrichmentTimeout: .seconds(4),
        surface: .g2Replies,
        // Trimmed 4 → 3: physical testing showed replies over-anchoring on
        // an early turn. Three lines is enough to resolve a back-reference
        // ("what time?"); more just keeps a stale topic alive.
        maxRecentConversationLines: 3
    )
}

// MARK: - Rendering the enrichment block

/// Wraps `PersonalAIContext.systemPromptText` (already priority-ordered and
/// budgeted by `PersonalAIContextRenderer`) with short reply-framing guidance
/// and one profile line. Adds **no** memory content of its own — it only
/// frames what the builder produced.
enum PersonalAIReplyContextRenderer {

    /// **Content-grounded suggestions, not just wording.** An earlier
    /// version of this framing forbade using retrieved memory to decide a
    /// reply's TOPIC at all ("use them ONLY to word a reply... never to
    /// decide which topic") — meaning a stored fact like "my project is
    /// Aurora, priority: low latency" could never actually surface as "I'm
    /// working on Aurora" when someone asked what project the wearer was
    /// on; it could, at best, nudge phrasing. That restriction is gone
    /// here. What still protects relevance and current-turn dominance:
    /// `MemoryRetriever`'s own admission gate already ONLY lets topically-
    /// connected memory reach this block at all (see that type's own doc
    /// comment) — this framing never has to "decide" relevance among a
    /// firehose of unrelated facts, only whether to use what retrieval
    /// already filtered down. The conditional wording below ("if... use
    /// it; if not, ignore it") is what keeps the model from forcing an
    /// irrelevant note into an unrelated reply.
    static func replyBlock(from context: PersonalAIContext, profile: ConversationProfile) -> String {
        guard context.hasPersonalization, !context.memoryDisabled,
              !context.systemPromptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return "" }

        return [
            "Private notes about the person you are drafting replies for. If what the other person just said is genuinely asking about something these notes cover, use that specific fact as the actual content of the reply — not just its wording. If the notes don't relate to what was just said, ignore them completely. Never invent anything beyond what is written here, and never mention that you have these notes.",
            context.systemPromptText,
            profileGuidance(for: profile),
        ]
        .filter { !$0.isEmpty }
        .joined(separator: "\n\n")
    }

    /// Phase 3 does not redesign `ConversationProfile`. `.auto` uses the
    /// conversation guidance (its more common resolution); a later slice may
    /// pass the engine's `effectiveDisplayProfile` if physical testing shows
    /// it matters. Kept deliberately thin — the reply count / length / format
    /// rules live in `PersonalAIModelReplyGenerator.instruction`; this line
    /// only reinforces the setting the reply is spoken into.
    static func profileGuidance(for profile: ConversationProfile) -> String {
        switch profile {
        case .meeting:
            return "Setting: a meeting or group discussion."
        case .conversation, .auto:
            return "Setting: a one-to-one conversation."
        }
    }
}

/// **Personal AI → G2 V2.** `PersonalAIKnowledgeAdapter`'s small counterpart
/// to `PersonalAIReplyContextRenderer.replyBlock` — frames `ResolvedPersonalFact`
/// values (never a `MemoryRecord`, never storage/provenance) as the SAME
/// "private notes" block shape `PersonalAIModelReplyGenerator`'s prompt
/// already expects, using the identical, already-tested anti-fabrication
/// framing sentence. Deliberately does not depend on `PersonalAIContext`,
/// `PersonalAIContextRenderer`, rules, or style — those all stay behind the
/// adapter boundary; this only turns a short list of already-resolved
/// values into text.
enum PersonalAIKnowledgeRenderer {
    static func replyBlock(from knowledge: ResolvedPersonalKnowledge, profile: ConversationProfile) -> String {
        guard !knowledge.isEmpty else { return "" }
        let facts = knowledge.facts.map { "- \($0.value)" }.joined(separator: "\n")
        return [
            "Private notes about the person you are drafting replies for. If what the other person just said is genuinely asking about something these notes cover, use that specific fact as the actual content of the reply — not just its wording. If the notes don't relate to what was just said, ignore them completely. Never invent anything beyond what is written here, and never mention that you have these notes.",
            facts,
            PersonalAIReplyContextRenderer.profileGuidance(for: profile),
        ]
        .filter { !$0.isEmpty }
        .joined(separator: "\n\n")
    }
}

/// **The canonical, single-resolution-per-turn Personal AI context cache.**
///
/// Architectural fix (physical regression: two independent
/// `PersonalAIContextEnrichingSuggestedReplyGenerator` instances — one
/// wrapping the immediate local tier, one wrapping the DEBUG-only remote
/// tier — each ran their OWN `resolvePersonalContext`, meaning Personal AI
/// context resolution was, in the product-architecture sense the task that
/// introduced this type described it, "optional enrichment attached only
/// to certain providers" rather than a hard, shared precondition of normal
/// G2 Conversation). `EvenAIApp` now constructs ONE `PersonalAIContextCache`
/// and passes the SAME instance into both generator constructions — the
/// first one to reach a given turn resolves it via retrieval; the second
/// (almost always the remote pass, which is scheduled strictly after the
/// local pass already ran) reuses that exact result. Every tier that can
/// produce the final visible G2 reply — `FoundationModelsReplyGenerator`,
/// `LightweightLocalReplyGenerator` (both inside the local pass's `base`),
/// and `PersonalAIModelReplyGenerator` (the remote pass) — now reads
/// identical Personal AI context for the same turn, never three
/// independent opportunities for it to diverge or silently go missing.
///
/// An `actor` — safe to share across the local pass (synchronous within one
/// turn's generation) and the remote pass (a separately scheduled `Task`)
/// without any manual locking. Bounded (`maxEntries`) so a long-running G2
/// session never grows this unboundedly; entries are evicted oldest-first.
/// A thrown resolution (timeout/cancellation) is deliberately never cached
/// — see `resolve(turnID:_:)`'s own doc comment.
actor PersonalAIContextCache {
    private var entries: [ConversationTurn.ID: PersonalAIContextEnrichingSuggestedReplyGenerator.EnrichmentResult?] = [:]
    private var order: [ConversationTurn.ID] = []
    private let maxEntries: Int

    init(maxEntries: Int = 8) {
        self.maxEntries = maxEntries
    }

    /// Returns the cached resolution for `turnID` if one already exists —
    /// second-caller-reuses-first-caller's-result is the entire point of
    /// this type. Otherwise runs `resolve` and caches only a SUCCESSFUL
    /// (non-throwing) result: a thrown error is never cached, so a second
    /// caller for the same turn (e.g. the remote pass, if the local pass's
    /// own resolution timed out) still gets its own fresh attempt instead
    /// of inheriting a stale failure that may not recur.
    ///
    /// The second element of the returned tuple is `true` exactly when this
    /// call reused an existing cache entry rather than invoking `resolve` —
    /// diagnostic-only, never behavior-affecting.
    func resolve(
        turnID: ConversationTurn.ID,
        _ resolve: () async throws -> PersonalAIContextEnrichingSuggestedReplyGenerator.EnrichmentResult?
    ) async throws -> (PersonalAIContextEnrichingSuggestedReplyGenerator.EnrichmentResult?, wasCached: Bool) {
        if let cached = entries[turnID] {
            return (cached, true)
        }
        let result = try await resolve()
        entries[turnID] = result
        order.append(turnID)
        if order.count > maxEntries {
            let oldest = order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
        return (result, false)
    }
}
