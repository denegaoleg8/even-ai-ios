import Foundation

/// **Personal AI → G2 V2 — the one isolated boundary.**
///
/// ```
/// Shared Personal AI Memory
///         ↓
/// PersonalAIKnowledgeAdapter
///         ↓
/// ResolvedPersonalKnowledge
///         ↓
/// accepted G2 Suggested Reply generation (UNCHANGED)
/// ```
///
/// The accepted G2 generators (`PersonalAIModelReplyGenerator`,
/// `LocalSuggestedReplyGenerator`/`FoundationModelsReplyGenerator`) never see
/// a `MemoryRecord`, a store, a retriever, a scorer, or a category's storage
/// representation — only this file's two small, immutable, `Sendable` value
/// types. Everything about how a fact was found (retrieval, lifecycle,
/// supersession, expiry) stays entirely behind `resolve(_:)`.
///
/// ## What "resolve" actually means today
///
/// There is no production, on-device, cross-language embedding scorer in
/// this codebase (`PersonalAIContainer.live` still wires `NoSemanticScorer`
/// — confirmed unchanged; see that type's own doc comment). This adapter
/// does **not** claim to compute a semantic relevance score. What it
/// genuinely does, reusing the exact production retrieval path AI Chat
/// itself uses (`PersonalAIContextBuilding` → `MemoryRetriever`, both
/// unmodified):
///
/// 1. Runs the SAME lifecycle-correct retrieval AI Chat's own `.personalChat`
///    surface uses — active/non-expired/non-superseded records only, exactly
///    as `DefaultPersonalAIContextBuilder` already guarantees; nothing here
///    reimplements that.
/// 2. When ordinary lexical/topical matching finds nothing but the current
///    utterance is grammatically shaped as a question ABOUT the listener
///    (`PersonalQuestionShape.asksAboutTheListener` — a WH-starter +
///    second-person-marker check, language-general, no topic keywords),
///    `MemoryRetriever`'s own existing bounded fallback (`semanticCandidateBound`
///    records) admits a small, capped set of the account's own currently-active
///    facts *without* per-record relevance filtering.
/// 3. This adapter converts whatever came back into `ResolvedPersonalFact`s
///    and stops — it does **not** itself judge which fact is relevant to
///    THIS question or translate anything. That judgment — including the
///    cross-language case ("Моє хобі — плавання." read against "What do you
///    do in your free time?") — happens exactly where it already safely does
///    for the physically-accepted baseline: inside the ONE real-LLM
///    generation call `PersonalAIModelReplyGenerator` makes, which already
///    reads a rendered "private notes" block and already carries the
///    unconditional anti-fabrication instruction (never mention facts not
///    genuinely supported). A real language model's own multilingual
///    understanding — not a keyword table, not a synonym table — is what
///    makes the cross-language match. See `PersonalAIContextEnrichingSuggestedReplyGenerator`'s
///    "PersonalAIKnowledgeAdapter" doc comment for how the two connect.
///
/// If a genuinely production-ready cross-language embedding scorer is added
/// to `MemoryRetriever` later (`SemanticMemoryScoring`, currently only
/// `NoSemanticScorer` in production), this adapter picks it up automatically
/// — it asks `contextBuilder` for a context exactly as AI Chat does, with no
/// scorer-specific code of its own to change.
struct PersonalKnowledgeQuery: Sendable, Equatable {
    var currentUtterance: String
    /// The Ukrainian gloss of `currentUtterance`, if already available from
    /// the translation stage — passed through as background only; retrieval
    /// itself always keys off `currentUtterance` (matching
    /// `DefaultPersonalAIContextBuilder`'s existing single-`userMessage`
    /// contract, not duplicated retrieval).
    var translatedUtterance: String?
    /// Oldest-first, already the same bounded recent window
    /// `generateSuggestedReplies` builds for the base generators — never a
    /// second, independently-sized history.
    var recentConversation: [String]
    var now: Date

    init(
        currentUtterance: String,
        translatedUtterance: String? = nil,
        recentConversation: [String] = [],
        now: Date = .now
    ) {
        self.currentUtterance = currentUtterance
        self.translatedUtterance = translatedUtterance
        self.recentConversation = recentConversation
        self.now = now
    }
}

/// One normalized, already-lifecycle-filtered fact — never a `MemoryRecord`,
/// never a store id, never an embedding, never provenance beyond the
/// `category` label generation may find useful for tone.
struct ResolvedPersonalFact: Sendable, Equatable {
    /// The durable statement itself, exactly as the user stated/confirmed it
    /// (the SAME `canonicalContent` AI Chat already shows back to the user)
    /// — not a further-extracted sub-value. Keeping the full statement (not
    /// just an isolated value) is what lets the generation-time LLM call
    /// resolve cross-language phrasing correctly; a pre-extracted English
    /// fragment would have already thrown that away.
    var value: String
    var category: MemoryCategory
    /// 0…1 — `MemoryRecord.confidence`, an existing, already-populated trust
    /// signal (never fabricated here).
    var confidence: Double
    /// When this fact stops being presented as current (`MemoryRecord
    /// .expiresAt`, unchanged) — `nil` for a fact with no expiry.
    var validUntil: Date?
}

struct ResolvedPersonalKnowledge: Sendable, Equatable {
    var facts: [ResolvedPersonalFact]
    static let empty = ResolvedPersonalKnowledge(facts: [])
    var isEmpty: Bool { facts.isEmpty }
}

/// The seam `PersonalAIContextEnrichingSuggestedReplyGenerator` depends on —
/// a protocol (not a concrete type) so tests can inject a scripted resolver
/// without touching the real store, matching every other injection seam in
/// this decorator.
protocol PersonalAIKnowledgeResolving: Sendable {
    /// Never throws — a failure, timeout, or "nothing relevant" all collapse
    /// to `.empty`. The caller's only decision is "did I get facts or not";
    /// there is no error case for it to handle, by design (see the CORE
    /// INVARIANT on `PersonalAIKnowledgeAdapter` itself: adapter failure
    /// must be indistinguishable from "no relevant knowledge exists").
    func resolve(_ query: PersonalKnowledgeQuery) async -> ResolvedPersonalKnowledge
}

/// The one production implementation. Wraps the SAME `PersonalAIContextBuilding`
/// instance AI Chat's own surface uses (`PersonalAIContainer.live.contextBuilder`
/// — one shared store, one shared retrieval implementation, no second memory
/// path) — never constructs its own store, retriever, or scorer.
struct PersonalAIKnowledgeAdapter: PersonalAIKnowledgeResolving {
    private let contextBuilder: any PersonalAIContextBuilding
    /// Bounded — retrieval must never stall an ordinary G2 turn. Tighter
    /// than the old ambient-enrichment budget (4 s) specifically because
    /// this now gates the REMOTE pass's own generation call, which has its
    /// own downstream timeout budget to spend (`RemotePersonalAIModelProvider`
    /// / `remoteRepliesTimeout`) — retrieval must leave it room.
    private let timeout: Duration
    /// How many resolved facts generation ever sees — small and fixed,
    /// matching `MemoryRetriever.semanticCandidateBound`'s own "a capable
    /// model may judge a handful of candidates, never a memory dump" limit;
    /// re-applied here in case a future scorer changes what
    /// `contextBuilder` returns upstream.
    private let maxFacts: Int

    init(
        contextBuilder: any PersonalAIContextBuilding,
        timeout: Duration = .seconds(2),
        maxFacts: Int = 3
    ) {
        self.contextBuilder = contextBuilder
        self.timeout = timeout
        self.maxFacts = maxFacts
    }

    func resolve(_ query: PersonalKnowledgeQuery) async -> ResolvedPersonalKnowledge {
        guard !query.currentUtterance.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .empty
        }
        let request = PersonalAIContextRequest(
            surface: .g2Replies,
            userMessage: query.currentUtterance,
            recentConversation: query.recentConversation,
            now: query.now
        )
        let context: PersonalAIContext?
        do {
            context = try await Self.withTimeout(timeout) {
                await contextBuilder.buildContext(request)
            }
        } catch {
            // Timeout or cancellation — never surfaced as failure to the
            // caller; see this type's own protocol-conformance doc comment.
            return .empty
        }
        guard let context, !context.memoryDisabled else { return .empty }

        let records = (context.relevantMemories + context.relevantProjects + context.relevantPeople)
            .prefix(maxFacts)
        let facts = records.map {
            ResolvedPersonalFact(
                value: $0.canonicalContent,
                category: $0.category,
                confidence: $0.confidence,
                validUntil: $0.expiresAt
            )
        }
        return ResolvedPersonalKnowledge(facts: Array(facts))
    }

    /// Same bounded-race pattern already used elsewhere in this pipeline
    /// (`AIConversationEngine.generateRepliesWithTimeout`,
    /// `DefaultPersonalAIContextBuilder`'s own `semanticContext(...)`
    /// timeout) — not new infrastructure, the same established idiom.
    private static func withTimeout<T: Sendable>(
        _ duration: Duration,
        _ operation: @Sendable @escaping () async -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try await Task.sleep(for: duration)
                throw CancellationError()
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }
}
