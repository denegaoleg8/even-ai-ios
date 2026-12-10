import Foundation
import OSLog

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
    /// **Shared knowledge → G2 conversation answers.** When set, a question
    /// the OTHER person asks the wearer in an ordinary G2 conversation turn
    /// ("How old are you?") is answered from the shared Personal AI memory —
    /// see `G2ListenerQuestionAnswerer`. `nil` (the default) keeps every
    /// existing call site byte-for-byte unchanged; production wires it on the
    /// local/immediate decorator only (`EvenAIApp.makeLocalG2ReplyGenerator`).
    private let listenerAnswerer: G2ListenerQuestionAnswerer?

    init(
        base: any SuggestedReplyGenerating,
        contextBuilder: any PersonalAIContextBuilding,
        ownerID: @escaping @Sendable () -> String?,
        conversationProfile: @escaping @Sendable () -> ConversationProfile,
        config: PersonalAIReplyEnrichmentConfig = .default,
        contextCache: PersonalAIContextCache = PersonalAIContextCache(),
        knowledgeAdapter: (any PersonalAIKnowledgeResolving)? = nil,
        listenerAnswerer: G2ListenerQuestionAnswerer? = nil
    ) {
        self.base = base
        self.contextBuilder = contextBuilder
        self.ownerID = ownerID
        self.conversationProfile = conversationProfile
        self.config = config
        self.contextCache = contextCache
        self.knowledgeAdapter = knowledgeAdapter
        self.listenerAnswerer = listenerAnswerer
    }

    func generateReplies(for turn: ConversationTurn, context: SuggestedReplyContext) async throws -> [SuggestedReply] {
        // Caller already cancelled → this whole turn is obsolete. Never a base call.
        try Task.checkCancellation()

        let ownerAtStart = ownerID()

        // --- Single-tap "Ask Personal AI" -----------------------------
        // Answered only by the JARVIS pipeline (`AIConversationEngine`
        // hands it to `PersonalAIQuestionAnswering`); a suggested-reply
        // generator never answers it — nor reaches here for it.
        guard !turn.isAskPersonalAIQuery else { return [] }

        // A first-person profile question heard here ("What's my name?") is
        // the OTHER person asking about THEMSELVES — never answered with the
        // wearer's facts. The wearer asks Personal AI with a tap (above).

        // --- Shared knowledge: a question asked TO the wearer -----------
        // The one ordinary-turn shape that MUST use personal memory: the
        // other person asks the wearer something about themselves ("How old
        // are you?", "What is the goal of Atlas?"). Answered from the shared
        // store, grounded, or not at all — `.noGroundedFact` /
        // `.notAListenerQuestion` fall through to the unchanged path below.
        // Ambient enrichment of statements/small talk stays disabled.
        if let listenerAnswerer {
            do {
                let outcome = try await listenerAnswerer.answer(turn: turn)
                let delivered: (SuggestedReply, String)? = {
                    switch outcome {
                    case .answered(let reply, let source): return (reply, source)
                    case .notInMemory(let reply): return (reply, "notInMemory")
                    case .noGroundedFact, .notAListenerQuestion: return nil
                    }
                }()
                if let (reply, source) = delivered {
                    try Task.checkCancellation()
                    if ownerID() == ownerAtStart {
                        DiagnosticTrace.log("G2_LISTENER_RESULT", "turnID=\(turn.id) delivered=yes source=\(source)")
                        return [reply]
                    }
                    DiagnosticTrace.log("G2_LISTENER_RESULT", "turnID=\(turn.id) delivered=no reason=ownerChanged")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Retrieval timeout — ordinary drafting below, never a guess.
                DiagnosticTrace.log("G2_LISTENER_FALLBACK", "turnID=\(turn.id) reason=\(type(of: error))")
            }
        }

        // --- RECOVERY: ordinary-turn ambient enrichment DISABLED --------
        // Physical acceptance of this path (canonical-context refactor +
        // production semantic-scorer/fallback work + anti-fabrication
        // hardening, several rounds) still failed on-device: G2 Suggested
        // Replies for ordinary conversation remained unreliable — sometimes
        // missing a known fact, sometimes (via the DEBUG remote tier)
        // inventing an unsupported one. Per explicit instruction, this is
        // no longer patched incrementally. The listener-question answerer
        // above is still fully active — only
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

// MARK: - G2 conversation assistant: answering a question asked TO the wearer

/// **Shared knowledge → G2 conversation answers.**
///
/// The ordinary G2 conversation pipeline (Live Translation, no tap) used to
/// read NO personal memory at all: `generateReplies`' "RECOVERY" block hands
/// every ordinary turn to the base generator unenriched. So "How old are
/// you?" from the other person could never be answered from "I am 50 years
/// old" told to AI Chat — the product's core promise.
///
/// This answerer closes that gap for exactly one well-defined turn shape: a
/// QUESTION asked by the other person whose answer is a fact about the
/// wearer (or something they own/work on, e.g. a project named in memory).
/// It does not re-enable ambient enrichment for statements or small talk.
///
/// - Retrieval: the SAME `PersonalAIContextBuilding` (same store, owner,
///   surface rules) AI Chat uses — no second memory system.
/// - Generation: the SAME `PersonalAIModelProviding` router AI Chat uses
///   (Apple Foundation Models → remote when enabled → heuristic). A
///   language-model tier receives ONLY the retrieved notes plus a strict
///   "answer as the wearer, first person, from these notes or NONE" framing;
///   its answer is validated (no number absent from the notes, no meta talk,
///   bounded length). The heuristic tier cannot follow that framing, so its
///   output is never used here.
/// - Floor: `G2ListenerAnswerComposer` — deterministic, grounded, newest-wins
///   selection; answers in EN/DE/PL/UK without any model.
/// - No grounded fact → `.noGroundedFact`; the caller falls through to the
///   ordinary (unenriched, anti-fabrication-instructed) reply drafting,
///   exactly the pre-existing behavior. Nothing is ever invented here.
struct G2ListenerQuestionAnswerer: Sendable {

    enum Outcome: Sendable, Equatable {
        case answered(SuggestedReply, source: String)
        /// A self-fact question ("How old are you?") whose answer is not in
        /// memory: an honest note for the wearer, shown instead of ordinary
        /// drafting — which could invent a plausible value.
        case notInMemory(SuggestedReply)
        case noGroundedFact(reason: String)
        case notAListenerQuestion
    }

    private let contextBuilder: any PersonalAIContextBuilding
    private let modelProvider: (any PersonalAIModelProviding)?
    private let modelTimeout: Duration
    private let retrievalTimeout: Duration

    /// Bound on how many retrieved records are handed to a model tier / the
    /// composer — "a capable model judges a handful", never the whole store.
    static let candidateBound = 6

    init(
        contextBuilder: any PersonalAIContextBuilding,
        modelProvider: (any PersonalAIModelProviding)?,
        modelTimeout: Duration = .seconds(6),
        retrievalTimeout: Duration = .seconds(3)
    ) {
        self.contextBuilder = contextBuilder
        self.modelProvider = modelProvider
        self.modelTimeout = modelTimeout
        self.retrievalTimeout = retrievalTimeout
    }

    func answer(turn: ConversationTurn) async throws -> Outcome {
        let question = turn.originalText
        let analysis = G2ListenerQuestion.analyze(question)
        let turnID = turn.id.uuidString
        guard analysis.isQuestion else { return .notAListenerQuestion }
        let language = G2ListenerQuestion.answerLanguage(detectedLanguage: turn.detectedLanguage, text: question)

        Self.log("G2_LISTENER_QUESTION", "turnID=\(turnID) classified=question addressesListener=\(analysis.addressesListener) concept=\(analysis.concept?.rawValue ?? "none") language=\(language)")

        // 1. Retrieval — the shared builder, expanded with the concept's own
        //    vocabulary so "How old are you?" can reach "I turned 50".
        let request = PersonalAIContextRequest(
            surface: .g2Replies,
            userMessage: ([question] + (analysis.concept?.retrievalExpansion ?? [])).joined(separator: " "),
            recentConversation: [],
            conversationID: nil,
            tokenBudget: 700,
            now: Date(),
            profileLookup: analysis.concept.map { $0 != .leisure } ?? false,
            // E5 by meaning for the RAW question (no concept vocabulary):
            // "How tall are you?" / "Wie groß bist du?" reach "Мій зріст —
            // 170 см". Added after lexical records; never another person's
            // fact unless the question names that relation.
            semanticQuery: question
        )
        let builder = contextBuilder
        let personal = try await PersonalAIContextEnrichingSuggestedReplyGenerator.withEnrichmentTimeout(retrievalTimeout) {
            await builder.buildContext(request)
        }
        try Task.checkCancellation()
        guard !personal.memoryDisabled else {
            Self.log("G2_LISTENER_FALLBACK", "turnID=\(turnID) reason=memoryDisabled")
            return .noGroundedFact(reason: "memoryDisabled")
        }
        // The model judges lexical + meaning candidates; the deterministic
        // floor sees ONLY the lexical ones — E5 never selects an answer by
        // itself (measured: E5 candidates changed the composer's pick).
        // A question to the wearer ("Are you 45?") is answered from the
        // wearer's own facts only — never "Моєму братові 45 років." Lexical
        // retrieval admits such records by shared words; they are dropped
        // here unless the question names the relation ("How old is your
        // brother?") or the person ("Do you know Anna?").
        let retrieved = analysis.addressesListener
            ? MemorySubject.wearerFacts(personal.relevantMemories, forQuestionToWearer: question)
            : personal.relevantMemories
        let candidates = Array(retrieved.prefix(Self.candidateBound))
        let semanticIDs = Set(personal.semanticMatches.map(\.id))
        let lexicalCandidates = Array(retrieved.filter { !semanticIDs.contains($0.id) }.prefix(Self.candidateBound))
        let categories = Set(candidates.map(\.category.rawValue)).sorted().joined(separator: ",")
        Self.log("G2_LISTENER_RETRIEVAL", "turnID=\(turnID) surface=g2Replies candidateCount=\(candidates.count) otherPersonDropped=\(personal.relevantMemories.count - retrieved.count) lexicalCount=\(lexicalCandidates.count) semanticCount=\(candidates.count - candidates.filter { !semanticIDs.contains($0.id) }.count) categories=[\(categories)]")

        let deterministic = G2ListenerAnswerComposer.compose(question: question, analysis: analysis, candidates: lexicalCandidates, language: language)
        Self.log("G2_LISTENER_SELECTION", "turnID=\(turnID) deterministicMatch=\(deterministic?.match.rawValue ?? "none") crossLanguage=\(deterministic?.crossLanguage ?? false)")

        // A question that neither addresses the wearer nor names something in
        // memory (entity) is not this route's business.
        guard analysis.addressesListener || deterministic?.match == .entity || analysis.concept != nil else {
            Self.log("G2_LISTENER_FALLBACK", "turnID=\(turnID) reason=notAddressedToWearer")
            return .notAListenerQuestion
        }
        guard !candidates.isEmpty else {
            if let concept = analysis.concept { return notInMemory(concept, language: language, turnID: turnID, reason: "noCandidates") }
            Self.log("G2_LISTENER_FALLBACK", "turnID=\(turnID) reason=noCandidates")
            return .noGroundedFact(reason: "noCandidates")
        }

        // 2. Model tier (semantic judgment + natural phrasing + translation).
        var modelDeclined = false
        if let modelProvider {
            switch await modelAnswer(question: question, language: language, candidates: candidates, preferred: deterministic?.record, provider: modelProvider, turnID: turnID) {
            case .accepted(let reply, let provider):
                Self.log("G2_LISTENER_ANSWER", "turnID=\(turnID) produced=yes source=model provider=\(provider) grounded=yes")
                return .answered(reply, source: "model:\(provider)")
            case .declined:
                modelDeclined = true
            case .unavailable:
                break
            }
        }

        // 3. Deterministic grounded floor.
        if let deterministic, !(modelDeclined && deterministic.match == .lexical) {
            Self.log("G2_LISTENER_ANSWER", "turnID=\(turnID) produced=yes source=deterministic match=\(deterministic.match.rawValue) grounded=yes")
            return .answered(
                SuggestedReply(originalLanguageText: deterministic.answer, ukrainianText: deterministic.ukrainianGloss, ordering: 0, isDirectAnswer: true),
                source: "deterministic:\(deterministic.match.rawValue)"
            )
        }
        let reason = modelDeclined ? "modelDeclinedNoStrongMatch" : "noGroundedFact"
        if let concept = analysis.concept { return notInMemory(concept, language: language, turnID: turnID, reason: reason) }
        Self.log("G2_LISTENER_FALLBACK", "turnID=\(turnID) reason=\(reason)")
        return .noGroundedFact(reason: reason)
    }

    private func notInMemory(_ concept: G2ListenerQuestion.Concept, language: HeuristicPersonalAIModelProvider.ResponseLanguage, turnID: String, reason: String) -> Outcome {
        Self.log("G2_LISTENER_ANSWER", "turnID=\(turnID) produced=notInMemory concept=\(concept.rawValue) reason=\(reason)")
        let note: String = {
            switch language {
            case .en: return "(Not in your Personal AI memory yet)"
            case .de: return "(Noch nicht in deinem Personal-AI-Gedächtnis)"
            case .pl: return "(Jeszcze nie ma tego w pamięci Personal AI)"
            case .uk: return "(Цього ще немає в пам'яті Personal AI)"
            }
        }()
        return .notInMemory(SuggestedReply(
            originalLanguageText: note,
            ukrainianText: "Цього ще немає в пам'яті Personal AI — розкажіть про це в AI Chat.",
            ordering: 0,
            isDirectAnswer: true
        ))
    }

    // MARK: Model tier

    private enum ModelVerdict {
        case accepted(SuggestedReply, provider: String)
        case declined
        case unavailable
    }

    private func modelAnswer(
        question: String,
        language: HeuristicPersonalAIModelProvider.ResponseLanguage,
        candidates: [MemoryRecord],
        preferred: MemoryRecord?,
        provider: any PersonalAIModelProviding,
        turnID: String
    ) async -> ModelVerdict {
        // Newest first so "prefer the newest note" is literal; the record the
        // deterministic layer judged best leads when present.
        var ordered = candidates.sorted { $0.updatedAt > $1.updatedAt }
        if let preferred, let index = ordered.firstIndex(where: { $0.id == preferred.id }) {
            ordered.insert(ordered.remove(at: index), at: 0)
        }
        let notes = ordered.map { "- \($0.canonicalContent)" }.joined(separator: "\n")
        let context = PersonalAIContext(
            activeRules: [],
            relevantMemories: ordered,
            relevantProjects: [],
            relevantPeople: [],
            historicalExcerpts: [],
            styleInstructions: "",
            systemPromptText: "Notes the user previously told you about themselves (newest first; if two notes disagree, the newest is correct):\n\(notes)",
            memoryDisabled: false,
            buildTrace: ["g2ListenerNotes=\(ordered.count)"]
        )
        let framed = Self.framedRequest(question: question, language: language)
        Self.log("G2_LISTENER_CONTEXT_DELIVERED", "turnID=\(turnID) noteCount=\(ordered.count) ctxLen=\(context.systemPromptText.count) promptLen=\(framed.count)")

        let generated: PersonalAIGenerationResult?
        do {
            generated = try await PersonalAIContextEnrichingSuggestedReplyGenerator.withEnrichmentTimeout(modelTimeout) {
                try? await provider.generate(PersonalAIGenerationRequest(
                    personalContext: context, messages: [], userMessage: framed, maxOutputTokens: 120
                ))
            }
        } catch {
            Self.log("G2_LISTENER_MODEL", "turnID=\(turnID) outcome=unavailable errorType=\(type(of: error))")
            return .unavailable
        }
        guard let result = generated else {
            Self.log("G2_LISTENER_MODEL", "turnID=\(turnID) outcome=unavailable reason=allTiersFailed")
            return .unavailable
        }
        guard result.provider != .heuristic else {
            // The heuristic tier answers Chat-shaped questions about the
            // user; it cannot follow the "answer as the wearer" framing.
            Self.log("G2_LISTENER_MODEL", "turnID=\(turnID) outcome=unavailable provider=heuristic")
            return .unavailable
        }
        switch G2ListenerModelAnswer.validate(result.text, notes: ordered) {
        case .accepted(let answer, let gloss):
            return .accepted(SuggestedReply(originalLanguageText: answer, ukrainianText: gloss, ordering: 0, isDirectAnswer: true), provider: result.provider.rawValue)
        case .declined:
            Self.log("G2_LISTENER_MODEL", "turnID=\(turnID) outcome=declined provider=\(result.provider.rawValue)")
            return .declined
        case .rejected(let why):
            Self.log("G2_LISTENER_MODEL", "turnID=\(turnID) outcome=rejected reason=\(why) provider=\(result.provider.rawValue)")
            return .unavailable
        }
    }

    static func framedRequest(question: String, language: HeuristicPersonalAIModelProvider.ResponseLanguage) -> String {
        let languageName: String = {
            switch language {
            case .en: return "English"
            case .de: return "German"
            case .pl: return "Polish"
            case .uk: return "Ukrainian"
            }
        }()
        return """
            I am in a live spoken conversation. The other person just asked me: "\(question)"
            Write the exact short answer I should say back, using ONLY the notes about me above. \
            Speak as me, in first person, in \(languageName), in one natural sentence of at most 15 words. \
            Do not add any detail that is not in the notes. Do not mention notes, memory, or AI. \
            If the notes do not answer the question, reply with exactly: NONE
            Format:
            ANSWER: <the sentence>
            UK: <the same sentence in Ukrainian>
            """
    }

    private static func log(_ tag: String, _ message: String) {
        DiagnosticTrace.log(tag, message)
        AppLogger.personalAI.notice("\(tag, privacy: .public) \(message, privacy: .public)")
    }
}

/// Parses and validates a model tier's answer. Content-free verdicts only.
enum G2ListenerModelAnswer {
    enum Verdict: Equatable {
        case accepted(answer: String, ukrainianGloss: String)
        case declined
        case rejected(String)
    }

    static func validate(_ raw: String, notes: [MemoryRecord]) -> Verdict {
        var answer = ""
        var gloss = ""
        for line in raw.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.uppercased().hasPrefix("ANSWER:") { answer = String(t.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            else if t.uppercased().hasPrefix("UK:") { gloss = String(t.dropFirst(3)).trimmingCharacters(in: .whitespaces) }
        }
        if answer.isEmpty { answer = raw.trimmingCharacters(in: .whitespacesAndNewlines) }
        let upper = answer.uppercased()
        if upper.isEmpty || upper == "NONE" || upper.hasPrefix("NONE") { return .declined }
        let lower = answer.lowercased()
        let meta = ["memory", "my notes", "the notes", "as an ai", "i don't have", "i do not have", "пам'ят", "нотат", "gedächtnis", "pamięci"]
        if meta.contains(where: lower.contains) { return .declined }
        guard answer.count <= 200 else { return .rejected("tooLong") }
        let noteNumbers = Set(notes.flatMap { numbers(in: $0.canonicalContent) })
        guard numbers(in: answer).isSubset(of: noteNumbers) else { return .rejected("ungroundedNumber") }
        if gloss.isEmpty || !numbers(in: gloss).isSubset(of: noteNumbers) { gloss = answer }
        return .accepted(answer: answer, ukrainianGloss: gloss)
    }

    static func numbers(in text: String) -> Set<String> {
        Set(text.components(separatedBy: CharacterSet.decimalDigits.inverted).filter { !$0.isEmpty })
    }
}

/// Grammatical shape of a G2 utterance: is it a question, is it addressed to
/// the wearer, and does it ask about a well-known self-fact concept. Shape
/// only (EN/DE/PL — the languages G2 hears from the other person); it never
/// decides relevance — retrieval + `G2ListenerAnswerComposer` do.
enum G2ListenerQuestion {

    enum Concept: String, Sendable {
        case age, origin, residence, occupation, name, leisure

        /// Words appended to the retrieval query so a lexical retriever can
        /// reach a fact phrased differently from the question.
        var retrievalExpansion: [String] {
            switch self {
            case .age: return ["age", "years", "old", "turned", "birthday", "років", "jahre", "alt", "lat"]
            case .origin: return ["originally", "country", "come"]
            case .residence: return ["live", "based", "city"]
            case .occupation: return ["work", "worked", "job", "profession", "background", "career", "role"]
            case .name: return ["name"]
            case .leisure: return ["hobby", "free", "time", "enjoy", "like", "love"]
            }
        }
    }

    struct Analysis: Sendable, Equatable {
        var isQuestion: Bool
        var addressesListener: Bool
        var concept: Concept?
    }

    static func analyze(_ text: String) -> Analysis {
        let l = CommandInterpreter.normalize(text.lowercased()).trimmingCharacters(in: .whitespacesAndNewlines)
        let words = l.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let originalWords = text.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let isQuestion = l.hasSuffix("?") || (words.first.map(questionStarters.contains) ?? false)
        let formalGerman = originalWords.dropFirst().contains { ["Sie", "Ihnen", "Ihr", "Ihre", "Ihren"].contains($0) }
        let addresses = formalGerman || words.contains(where: secondPerson.contains)
        let bare = l.trimmingCharacters(in: CharacterSet(charactersIn: "?.!, "))
        let concept: Concept? = !isQuestion ? nil
            : exactOccupationQuestions.contains(bare) ? .occupation
            : conceptPhrases.first { _, phrases in phrases.contains(where: l.contains) }?.0
        return Analysis(isQuestion: isQuestion, addressesListener: addresses, concept: concept)
    }

    static func answerLanguage(detectedLanguage: String?, text: String) -> HeuristicPersonalAIModelProvider.ResponseLanguage {
        switch detectedLanguage?.prefix(2).lowercased() {
        case "en": return .en
        case "de": return .de
        case "pl": return .pl
        case "uk": return .uk
        default: return HeuristicPersonalAIModelProvider.detectedResponseLanguage(text)
        }
    }

    private static let questionStarters: Set<String> = [
        "what", "whats", "how", "where", "which", "who", "when", "why", "do", "does", "did", "are", "is", "have", "has", "can", "could", "would", "were", "tell",
        "was", "wie", "wo", "woher", "wohin", "welche", "welcher", "welches", "wer", "wann", "warum", "bist", "sind", "hast", "haben", "kannst", "machst", "arbeitest", "wohnst", "kommst",
        "co", "jak", "gdzie", "skąd", "skad", "jaki", "jaka", "jakie", "kim", "czym", "ile", "czy", "kiedy", "dlaczego",
        // Ukrainian — never heard as the other person's language, but the
        // wearer's own G2 tap-session utterances use it (see
        // `rememberG2Statement`: a question must never be stored as a fact).
        "що", "чому", "як", "коли", "де", "хто", "який", "яка", "яке", "які", "чи", "скільки", "навіщо", "куди", "звідки", "ким", "чим",
    ]

    private static let secondPerson: Set<String> = [
        "you", "your", "youre", "yours", "yourself",
        "du", "dein", "deine", "deinen", "deiner", "deines", "dir", "dich",
        "ty", "twój", "twoj", "twoja", "twoje", "twoim", "twojej", "ciebie", "cię", "cie", "tobie", "pan", "pani",
        "jesteś", "jestes", "masz", "mieszkasz", "pracujesz", "zajmujesz", "pochodzisz", "lubisz", "robisz",
    ]

    /// "What do you do?" asks for an occupation only as the whole question —
    /// "What do you do on Sunday?" does not.
    private static let exactOccupationQuestions: Set<String> = [
        "what do you do", "so what do you do", "and what do you do", "what do you do then",
        "was machst du", "was machen sie", "co robisz", "a co robisz",
    ]

    /// Ordered: leisure before occupation ("what do you do in your free time").
    private static let conceptPhrases: [(Concept, [String])] = [
        (.age, ["how old are you", "how old r you", "your age", "wie alt bist du", "wie alt sind sie", "dein alter", "ihr alter",
                "ile masz lat", "ile pan ma lat", "ile pani ma lat", "ile ma pan lat", "ile ma pani lat", "w jakim jesteś wieku", "w jakim jestes wieku"]),
        (.origin, ["where are you from", "where do you come from", "where you from", "where are you originally from", "what country are you from", "which country are you from",
                   "woher kommst du", "woher kommen sie", "woher bist du", "woher sind sie",
                   "skąd jesteś", "skad jestes", "skąd pochodzisz", "skad pochodzisz", "skąd pan jest", "skąd pani jest"]),
        (.residence, ["where do you live", "where are you based", "wo wohnst du", "wo wohnen sie", "wo lebst du", "wo leben sie", "gdzie mieszkasz", "gdzie pan mieszka", "gdzie pani mieszka"]),
        (.leisure, ["your free time", "your spare time", "you do for fun", "your hobby", "your hobbies", "you do on weekend", "you do at the weekend",
                    "deine freizeit", "ihrer freizeit", "deiner freizeit", "dein hobby", "deine hobbys", "ihr hobby", "ihre hobbys",
                    "w wolnym czasie", "twoje hobby", "pana hobby", "pani hobby"]),
        (.occupation, ["what do you do for work", "what do you do for a living", "your job", "your profession", "your occupation", "your background", "did you do before", "what was your job", "where do you work", "for a living", "what did you work",
                       "beruflich", "von beruf", "dein beruf", "ihr beruf", "was arbeitest du", "wo arbeitest du", "was haben sie früher", "was hast du früher",
                       "czym się zajmujesz", "czym sie zajmujesz", "gdzie pracujesz", "twój zawód", "twoj zawod", "czym się pan zajmuje", "czym się pani zajmuje", "kim jesteś z zawodu", "co robisz zawodowo"]),
        (.name, ["your name", "who are you", "wie heißt du", "wie heisst du", "wie heißen sie", "wie heissen sie", "dein name", "ihr name", "jak masz na imię", "jak masz na imie", "jak się nazywasz", "jak sie nazywasz"]),
    ]
}

/// Deterministic, grounded answer composer — the floor that works with no
/// language model. Selects ONE retrieved record by evidence (concept →
/// entity → topic → lexical), newest wins among equals, and renders it as a
/// first-person sentence. Never produces a value that is not in the record.
enum G2ListenerAnswerComposer {

    enum Match: String, Sendable { case concept, entity, topic, lexical }

    struct Composed: Sendable {
        var answer: String
        var ukrainianGloss: String
        var record: MemoryRecord
        var match: Match
        var crossLanguage: Bool
    }

    static func compose(
        question: String,
        analysis: G2ListenerQuestion.Analysis,
        candidates: [MemoryRecord],
        language: HeuristicPersonalAIModelProvider.ResponseLanguage
    ) -> Composed? {
        let usable = candidates.filter { $0.category != .rules }
        guard !usable.isEmpty else { return nil }

        // 1. Concept evidence (age/origin/…): newest record carrying it.
        if let concept = analysis.concept {
            let matching = usable.filter { carries(concept, $0.canonicalContent) }
            if let newest = matching.max(by: { $0.updatedAt < $1.updatedAt }) {
                if concept == .age, let age = PersonalSelfStatement.ageValue(in: newest.canonicalContent) {
                    return Composed(answer: ageSentence(age, language), ukrainianGloss: ageSentence(age, .uk), record: newest, match: .concept, crossLanguage: false)
                }
                return render(newest, match: .concept, language: language)
            }
            // A recognized concept with no record carrying it: the answer is
            // not on file. Never substitute an unrelated record.
            return nil
        }

        let asked = HeuristicPersonalAIModelProvider.recallTokens(question)

        // 2. Entity named in the question ("What is the goal of Atlas?").
        let entityHits = usable.filter { record in
            let entityTokens = Set(record.entities.flatMap { TextSimilarity.tokens($0) })
            return !entityTokens.isEmpty && !entityTokens.isDisjoint(with: asked)
        }
        if let best = bestByOverlap(entityHits, asked) { return render(best, match: .entity, language: language) }

        // 3. Topic named after a second-person possessive ("your hobby").
        if analysis.addressesListener, let topic = PersonalQuestionShape.listenerQuestionTopic(question),
           let hit = usable.filter({ PersonalTopicMatch.factSubject(of: $0.canonicalContent, matches: topic) }).max(by: { $0.updatedAt < $1.updatedAt }) {
            return render(hit, match: .topic, language: language)
        }

        // 4. Shared content word — only for a question addressed to the wearer.
        if analysis.addressesListener {
            let overlapping = usable.filter { !HeuristicPersonalAIModelProvider.recallTokens($0.canonicalContent).isDisjoint(with: asked) }
            if let best = bestByOverlap(overlapping, asked) { return render(best, match: .lexical, language: language) }
        }
        return nil
    }

    private static func bestByOverlap(_ records: [MemoryRecord], _ asked: Set<String>) -> MemoryRecord? {
        records.max { a, b in
            let oa = HeuristicPersonalAIModelProvider.recallTokens(a.canonicalContent).intersection(asked).count
            let ob = HeuristicPersonalAIModelProvider.recallTokens(b.canonicalContent).intersection(asked).count
            return oa == ob ? a.updatedAt < b.updatedAt : oa < ob
        }
    }

    static func carries(_ concept: G2ListenerQuestion.Concept, _ content: String) -> Bool {
        let l = CommandInterpreter.normalize(content.lowercased())
        let isAge = PersonalSelfStatement.ageValue(in: content) != nil
        switch concept {
        case .age: return isAge
        case .origin: return PersonalSelfStatement.statesOrigin(content)
        case .residence: return !isAge && ProfileQuestionDetector.storageMarkers(for: .location).contains(where: l.contains)
        case .name: return ProfileQuestionDetector.parseName(fromFactContent: content) != nil
        case .occupation:
            guard !isAge, !PersonalSelfStatement.statesOrigin(content) else { return false }
            return (ProfileQuestionDetector.storageMarkers(for: .occupation) + occupationEvidence).contains(where: l.contains)
        case .leisure: return leisureEvidence.contains(where: l.contains)
        }
    }

    private static let occupationEvidence = [
        "background", "profession", "career", "worked as", "worked in", "worked for", "i worked",
        "працював", "працювала", "за фахом", "за професією", "beruf", "zawód", "zawod", "pracowałem", "pracowałam",
    ]

    private static let leisureEvidence = [
        "hobby", "hobbies", "хобі", "free time", "spare time", "вільний час", "вільного часу", "freizeit", "wolnym czasie",
        "i enjoy", "i like to", "i love to", "я люблю", "мені подобається", "ich mag", "ich liebe", "lubię", "lubie", "uwielbiam",
    ]

    /// First-person sentence from the record. Same language → the user's own
    /// words, tidied ("I am" → "I'm"). Different language and no template →
    /// the stored words verbatim (flagged `crossLanguage`); translating
    /// without a model would be guessing.
    private static func render(_ record: MemoryRecord, match: Match, language: HeuristicPersonalAIModelProvider.ResponseLanguage) -> Composed {
        let content = record.canonicalContent.trimmingCharacters(in: .whitespacesAndNewlines)
        let recordLanguage = HeuristicPersonalAIModelProvider.detectedResponseLanguage(content)
        var answer = content
        if recordLanguage == .en, answer.hasPrefix("I am ") { answer = "I'm " + answer.dropFirst(5) }
        if let last = answer.last, !".!?".contains(last) { answer += "." }
        // No deterministic translation: the gloss is the same sentence (a
        // Ukrainian record already IS the wearer's gloss).
        return Composed(answer: answer, ukrainianGloss: answer, record: record, match: match, crossLanguage: recordLanguage != language)
    }

    static func ageSentence(_ age: Int, _ language: HeuristicPersonalAIModelProvider.ResponseLanguage) -> String {
        switch language {
        case .en: return age == 1 ? "I'm 1 year old." : "I'm \(age) years old."
        case .de: return age == 1 ? "Ich bin 1 Jahr alt." : "Ich bin \(age) Jahre alt."
        case .pl:
            let word: String
            if age == 1 { word = "rok" }
            else if (2...4).contains(age % 10), !(12...14).contains(age % 100) { word = "lata" }
            else { word = "lat" }
            return "Mam \(age) \(word)."
        case .uk:
            let word: String
            if age % 10 == 1, age % 100 != 11 { word = "рік" }
            else if (2...4).contains(age % 10), !(12...14).contains(age % 100) { word = "роки" }
            else { word = "років" }
            return "Мені \(age) \(word)."
        }
    }
}
