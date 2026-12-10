import Foundation

/// Ranks memory for one request. The rule the product brief insists on:
/// *do not inject every memory into every request*. Retrieval scores each
/// eligible record and drops everything below `RetrievalQuery.minScore`, so
/// an EvenAI question pulls EvenAI project memory and leaves last week's
/// travel note behind.
///
/// Phase 1 relevance is lexical (`TextSimilarity`). The scoring shape —
/// weighted sum of independent components — is deliberately the same one an
/// embedding-backed Phase 2 would use; only `semanticComponent` changes.
struct MemoryRetriever: Sendable {

    struct Weights: Sendable {
        var semantic = 1.0
        var categoryPrior = 0.35
        var recency = 0.30
        var importance = 0.35
        var confirmed = 0.20
        var projectMatch = 0.9
        var personMatch = 0.7
        var pinned = 0.5
        /// How much a cross-lingual semantic match counts toward a record's
        /// textual relevance, relative to a perfect lexical match. `< 1` so a
        /// semantic hit is a genuine but slightly discounted signal — it
        /// rescues a record the lexical layer missed across a language
        /// boundary without ever outranking an exact same-language match.
        var semanticCrossLingual = 0.85
        static let `default` = Weights()
    }

    var weights: Weights = .default

    init(weights: Weights = .default) {
        self.weights = weights
    }

    /// Precomputed vectors for one retrieval pass. The context builder embeds
    /// the query once (async) and loads candidate vectors from
    /// `EmbeddingVectorIndex`, then hands them here so `retrieve` stays a
    /// synchronous, deterministic pure function. `nil` — the Slice 1 default,
    /// and whenever the semantic layer is inert or failed — means "score
    /// every record lexically", i.e. exactly today's behaviour.
    struct SemanticContext: Sendable {
        var queryVector: [Float]
        var recordVectors: [UUID: [Float]]
    }

    /// Bound on how many records the `.g2Replies` cross-language/paraphrase
    /// fallback below may admit past the lexical gate, per turn. Small and
    /// fixed — "a capable model may judge a handful of candidates," never
    /// "dump the memory store." See that fallback's own comment.
    static let semanticCandidateBound = 3

    // MARK: - F3: semantic additions (on top of lexical retrieval)

    /// At most this many records are added by meaning per turn.
    static let semanticMatchLimit = 3
    /// With at least `semanticZPopulation` vectors, a record must stand out
    /// from the rest of the store by this many standard deviations. Real E5
    /// cosines all sit in ~0.72–0.91, so only a RELATIVE gate separates the
    /// answer from the rest. Calibrated with the shipped model on
    /// tools/e5-trim/eval_corpus.py (README §Calibration): z ≥ 1.25, top 3 →
    /// 23/26 (2B set) and 20/25 (F3 set) found; unanswerable questions get
    /// 1.6 labelled candidates on average.
    static let semanticMinZ = 1.25
    static let semanticZPopulation = 6
    /// Below `semanticZPopulation` a z-score is meaningless: only the best
    /// match (and near-ties) is added, and only with a clearly positive cosine.
    static let semanticSmallStoreMinCosine = 0.5
    static let semanticSmallStoreTieMargin = 0.02
    /// Direct questions about the user (`rankByMeaning`): a candidate need
    /// only be clearly above the store's average similarity.
    static let semanticRankMinZ = 0.5

    private static func meanAndDeviation(_ values: [Double]) -> (mean: Double, sd: Double) {
        var sum = 0.0
        for value in values { sum += value }
        let mean = sum / Double(values.count)
        var squares = 0.0
        for value in values { squares += (value - mean) * (value - mean) }
        return (mean, (squares / Double(values.count)).squareRoot())
    }

    /// F3 — records whose meaning matches the query, NOT already chosen by
    /// lexical retrieval (`excluding`). Never removes or reorders anything;
    /// the caller appends these. Same eligibility as lexical retrieval:
    /// retrievable (active, enabled, not deleted, not expired), in scope for
    /// the surface, never rules. Records without a vector are skipped (they
    /// stay reachable lexically / through the F2 fallback).
    ///
    /// `rankByMeaning` (direct questions about the user): the
    /// `semanticMatchLimit` closest records that are clearly above average
    /// (z ≥ `semanticRankMinZ`; small stores: cosine ≥ 0.5), instead of the
    /// strict relevance gate.
    static func semanticMatches(
        _ query: RetrievalQuery,
        from records: [MemoryRecord],
        semantic: SemanticContext,
        excluding: Set<UUID>,
        rankByMeaning: Bool = false
    ) -> [ScoredMemory] {
        let scored: [(record: MemoryRecord, cosine: Double)] = records.compactMap { record in
            guard record.isRetrievable(now: query.now),
                  record.scope.appliesTo(surface: query.surface),
                  record.category != .rules,
                  let vector = semantic.recordVectors[record.id], !vector.isEmpty
            else { return nil }
            return (record, SemanticRelevance.cosine(semantic.queryVector, vector))
        }
        guard !scored.isEmpty else { return [] }
        typealias Passing = (record: MemoryRecord, cosine: Double, strength: Double)
        var passing: [Passing] = []
        if rankByMeaning {
            // A direct question about the user: the closest records by
            // meaning, with only a loose floor. A memory made mostly of facts
            // about the user is uniform to the model — the answering fact
            // ranks first but rarely stands out by z (measured: "Якого я
            // зросту?" ↔ "Мій зріст — 170 см", top-1 at z 1.05) — and the
            // generator, not this gate, decides which candidate answers.
            if scored.count >= semanticZPopulation {
                let (mean, sd) = Self.meanAndDeviation(scored.map(\.cosine))
                guard sd > 0 else { return [] }
                for item in scored where (item.cosine - mean) / sd >= semanticRankMinZ {
                    passing.append((item.record, item.cosine, item.cosine))
                }
            } else {
                for item in scored where item.cosine >= semanticSmallStoreMinCosine {
                    passing.append((item.record, item.cosine, item.cosine))
                }
            }
        } else if scored.count >= semanticZPopulation {
            var sum = 0.0
            for item in scored { sum += item.cosine }
            let mean = sum / Double(scored.count)
            var squares = 0.0
            for item in scored { squares += (item.cosine - mean) * (item.cosine - mean) }
            let sd = (squares / Double(scored.count)).squareRoot()
            guard sd > 0 else { return [] }
            for item in scored {
                let z = (item.cosine - mean) / sd
                if z >= semanticMinZ { passing.append((item.record, item.cosine, z)) }
            }
        } else {
            var best = 0.0
            for item in scored where item.cosine > best { best = item.cosine }
            for item in scored where item.cosine >= semanticSmallStoreMinCosine && item.cosine >= best - semanticSmallStoreTieMargin {
                passing.append((item.record, item.cosine, item.cosine))
            }
        }
        return passing
            .filter { !excluding.contains($0.record.id) }
            .sorted { $0.strength > $1.strength }
            .prefix(semanticMatchLimit)
            .map { ScoredMemory(record: $0.record, score: $0.cosine, components: ["semanticStrength": $0.strength]) }
    }

    func retrieve(
        _ query: RetrievalQuery,
        from records: [MemoryRecord],
        semantic semanticContext: SemanticContext? = nil
    ) -> [ScoredMemory] {
        let queryText = ([query.text] + query.recentContext).joined(separator: " ")
        let queryTokens = TextSimilarity.tokenSet(queryText)

        // Scored is EVERY eligible record with a score AND its own
        // topical-connection verdict — the raw material for both the
        // existing (unchanged) admission rule below and the new bounded
        // fallback after it. Nothing here changes what gets returned by
        // itself; the two blocks after this closure decide that.
        struct Scored {
            var memory: ScoredMemory
            var hasTopicalConnection: Bool
        }
        let scored: [Scored] = records.compactMap { record in
            guard record.isRetrievable(now: query.now) else { return nil }
            guard record.scope.appliesTo(surface: query.surface) else { return nil }
            guard record.category != .rules else { return nil } // rules are injected unconditionally, not retrieved

            var components: [String: Double] = [:]

            let recordEntityTokens = Set(record.entities.flatMap { TextSimilarity.tokens($0) })

            // Semantic — current message weighted fully, recent context at 0.4.
            let semMain = TextSimilarity.semanticSimilarity(query.text, record.canonicalContent)
            let semContext = query.recentContext.isEmpty ? 0 :
                TextSimilarity.semanticSimilarity(query.recentContext.joined(separator: " "), record.canonicalContent)
            // Entity overlap, split by source: does the CURRENT message name
            // this record's entity, vs. did the recent conversation. The
            // recent-conversation form only ranks; the current-message form
            // also admits (see the topical-connection gate below).
            let currentEntityHit = !recordEntityTokens.isEmpty &&
                !TextSimilarity.tokenSet(query.text).isDisjoint(with: recordEntityTokens)
            let contextEntityHit = !recordEntityTokens.isEmpty &&
                !queryTokens.isDisjoint(with: recordEntityTokens)
            // An entity hit is a floor, not a ceiling: every record about
            // "Atlas" gets it, so on its own it ties them all and the one
            // that actually answers the question ("…обрали PostgreSQL…" for
            // "Яку базу даних ми обрали для Atlas?") can't outrank the rest.
            // The record's own lexical match with the message breaks the tie.
            let semEntities = contextEntityHit ? 0.5 + 0.5 * semMain : 0
            let lexicalSemantic = max(semMain, 0.4 * semContext, semEntities)

            // Cross-lingual rescue: if a query vector and this record's
            // vector are both present, fold their cosine in via
            // `max(lexical, weight · cosine)`. Absent vectors → 0 → identical
            // to the pure-lexical path.
            let crossLingual: Double = {
                guard let semanticContext, let recordVector = semanticContext.recordVectors[record.id] else { return 0 }
                return SemanticRelevance.cosine(semanticContext.queryVector, recordVector)
            }()
            let semantic = SemanticRelevance.blend(
                lexical: lexicalSemantic,
                semantic: crossLingual,
                weight: weights.semanticCrossLingual
            )
            components["semantic"] = semantic * weights.semantic

            // Category prior for this surface.
            let prior = Self.categoryPrior(record.category, surface: query.surface, queryText: queryText)
            components["categoryPrior"] = prior * weights.categoryPrior

            // Recency — exp decay on updatedAt, half-life 30 days.
            let ageDays = max(0, query.now.timeIntervalSince(record.lastUsedAt ?? record.updatedAt) / 86_400)
            let recency = pow(0.5, ageDays / 30.0)
            components["recency"] = recency * weights.recency

            components["importance"] = record.importance * weights.importance
            components["confirmed"] = (record.userConfirmed ? 1.0 : 0.0) * weights.confirmed
            components["pinned"] = (record.pinned ? 1.0 : 0.0) * weights.pinned

            // Project / person hint matches — hard boosts.
            let recordTokens = TextSimilarity.tokenSet(record.canonicalContent)
                .union(record.entities.flatMap { TextSimilarity.tokens($0) })
            let projectHit = query.projectHints.contains { hint in
                !TextSimilarity.tokens(hint).isEmpty &&
                !Set(TextSimilarity.tokens(hint)).isDisjoint(with: recordTokens)
            }
            let personHit = query.personHints.contains { hint in
                !TextSimilarity.tokens(hint).isEmpty &&
                !Set(TextSimilarity.tokens(hint)).isDisjoint(with: recordTokens)
            }
            if projectHit && (record.category == .projects || record.category == .knowledge || record.category == .episodes) {
                components["projectMatch"] = weights.projectMatch
            }
            if personHit && record.category == .people {
                components["personMatch"] = weights.personMatch
            }

            // The user's own profile / identity facts ("my name is…", "I
            // live in…") are always eligible when this turn is a profile
            // question (`RetrievalQuery.profileLookup`) — a Personal AI must
            // be able to answer "what is my name?" with no semantic model,
            // even when the fact is stored in another language. They still
            // obey `minScore` (below), `isRetrievable`, scope and owner, and
            // this never fires for non-profile-question turns.
            let profileLookupHit = query.profileLookup && record.category == .profile

            // ADMISSION GATE. A record with genuinely zero topical connection
            // is never carried by importance/recency alone — the "don't
            // pollute the prompt" guarantee.
            //
            // The current message's own signal always admits (`semMain`, a
            // current-message entity mention, the current query vector's
            // cosine). The **recent conversation** can also admit a *topic*
            // memory (genuine continuity: "…building X" → "problems with X's
            // Y") — but NOT an **identity fact** (`.profile`: name / location
            // / occupation / language). An identity fact is a recall target,
            // not a topic: admitting it on recent-conversation similarity
            // means the user asking "what is my name?" once drags the name
            // into every later unrelated turn (it stays in the 8-message
            // window, and the assistant's own answer re-injects it) — the
            // physical Personal AI Chat regression. `.profile` facts are
            // admitted only by `profileLookup` or a direct current-message
            // hit.
            let currentTurnRelevance = SemanticRelevance.blend(
                lexical: max(semMain, currentEntityHit ? 0.5 : 0),
                semantic: crossLingual,
                weight: weights.semanticCrossLingual
            )
            let recentContextConnection = record.category == .profile ? 0.0 : semantic
            let hasTopicalConnection =
                currentTurnRelevance > 0.05
                || recentContextConnection > 0.05
                || projectHit || personHit || profileLookupHit

            // Summed in a fixed key order: `Dictionary` iteration order
            // differs per instance, and floating-point addition isn't
            // associative — the same record must always get the same score.
            let raw = components.keys.sorted().reduce(0) { $0 + (components[$1] ?? 0) }
            let maxPossible = weights.semantic + weights.categoryPrior + weights.recency
                + weights.importance + weights.confirmed + weights.pinned
                + weights.projectMatch + weights.personMatch
            let score = raw / maxPossible

            let matchesCurrentMessage = currentTurnRelevance > 0.05 || profileLookupHit
            return Scored(
                memory: ScoredMemory(record: record, score: score, components: components, matchesCurrentMessage: matchesCurrentMessage),
                hasTopicalConnection: hasTopicalConnection
            )
        }

        let connected = scored.filter(\.hasTopicalConnection).map(\.memory)

        // Cross-language / paraphrase fallback — per surface: broad and
        // bounded for `.g2Replies`, topic-matched for `.personalChat` (see
        // the `switch` below). No embedding model ships in
        // production (`NoSemanticScorer`) and no bilingual dictionary is
        // an acceptable substitute, so a lexical/semantic-vector miss
        // cannot itself judge "Моє хобі — плавання." relevant to "What do
        // you do in your free time?" — nothing here can. What CAN: the
        // capable model that ultimately drafts the reply already carries
        // an explicit "use it only if it's genuinely relevant, otherwise
        // ignore it completely" instruction (`PersonalAIModelReplyGenerator
        // .instruction` / `FoundationModelsReplyGenerator.instructions`),
        // so the fix is to let a SMALL, BOUNDED set of candidates reach
        // that instruction instead of being silently dropped at the
        // lexical gate — moving the final relevance judgment to where
        // real semantic understanding actually exists today.
        //
        // Two guards keep this from becoming "inject memory into every G2
        // turn regardless of topic":
        //  - only fires when the lexical gate found ABSOLUTELY NOTHING —
        //    a turn that already has a topically-connected record never
        //    reaches here, so this never adds MORE on top of an already-
        //    relevant result;
        //  - only fires when the current utterance is grammatically a
        //    question ABOUT THE LISTENER ("you"/"your" in EN, "du/dein"
        //    in DE, "ty/twój" in PL — see `PersonalQuestionShape`) — a
        //    topic-agnostic, purely grammatical signal, not a keyword or
        //    synonym list, so it generalizes to any future personal
        //    information without naming it. "What's the weather like?"
        //    has no second person at all and never reaches this branch.
        let connectedResult = connected
            .filter { $0.score >= query.minScore }
            .sorted { $0.score > $1.score }
            .prefix(query.limit)
            .map { $0 }
        guard connectedResult.isEmpty else { return connectedResult }

        // PHYSICAL FIX: the trigger above used to be `connected.isEmpty` —
        // checked BEFORE `minScore` filtering. Physical G2 accumulates many
        // turns per session, and `recentContextConnection` (this admission
        // gate's OWN, unmodified, pre-existing signal) can weakly admit a
        // stale, unrelated record from a few turns back into `connected`
        // via nothing more than residual conversational continuity — that
        // alone made `connected.isEmpty` false, so this fallback never got
        // a chance to run, even though NOTHING in `connected` actually
        // cleared `minScore` and the real output was empty anyway
        // (physically confirmed: `candidateCount=11 selectedCount=0` for
        // "What do you do in your free time?", a personal-question-shaped
        // turn this fallback exists specifically to handle). Triggering on
        // "nothing SURVIVED" rather than "nothing was topically connected
        // at all" closes that gap without loosening any other guard below.
        // Personal AI → AI Chat cross-language retrieval (physical report:
        // a Ukrainian fact — "Моє хобі — плавання." — stored via ordinary
        // AI Chat was not retrievable by a later English `.personalChat`
        // query — "What is my hobby?" — in a brand-new chat session, even
        // though persistence itself was proven correct end-to-end). Root
        // cause: this exact fallback already existed, but was scoped to
        // `.g2Replies` only — `.personalChat` had NO scorer (`NoSemanticScorer`
        // in production, unchanged) and NO fallback, so cross-language
        // retrieval there was structurally impossible, by omission, not by
        // any deliberate product decision (confirmed: no test or comment
        // anywhere claimed `.personalChat` should stay lexical-only forever
        // — `aiChatSurfaceUnaffectedByFallback`'s prior assertion recorded
        // only that this fallback, AS IT EXISTED, didn't yet cover AI
        // Chat, not that it never should). Reuses the IDENTICAL mechanism
        // G2 already has — same bound, same "only when nothing survived"
        // trigger, same downstream "use it only if genuinely relevant,
        // otherwise ignore it" instruction at generation time (AI Chat's
        // `modelProvider` already reads `PersonalAIContext.systemPromptText`
        // exactly as it always has) — only the shape check differs, because
        // the pronoun person differs (see `asksAboutOneself`'s own doc
        // comment).
        switch query.surface {
        case .g2Replies:
            guard PersonalQuestionShape.asksAboutTheListener(query.text) else { return connectedResult }
            // Conversation-archive excerpts are context, not facts: they
            // reach G2 only through a topical connection (the gate above),
            // never by filling the broad, topic-less bounded slots.
            let candidates = scored.map(\.memory).filter { $0.record.category != .conversationArchive }
            // A listener question that NAMES a topic ("What are your
            // hobbies?") gets the records stated about that topic first —
            // otherwise the bound is filled purely by score, which lets
            // higher-importance `.profile` facts take every slot for every
            // question, so a hobby/preference never reaches generation. Only
            // when a topic is named AND at least one record matches it does
            // this narrow anything; every other listener question keeps the
            // broad bounded selection exactly as before.
            if let topic = PersonalQuestionShape.listenerQuestionTopic(query.text) {
                let onTopic = candidates.filter {
                    PersonalTopicMatch.factSubject(of: $0.record.canonicalContent, matches: topic)
                }
                let selected = Self.boundedFallback(onTopic, query: query)
                if !selected.isEmpty { return selected }
            }
            return Self.boundedFallback(candidates, query: query)
        case .personalChat:
            // AI Chat (and G2's explicit Ask AI, which deliberately queries as
            // `.personalChat`): unlike G2's ambient replies there is no
            // capable-model relevance judge guaranteed downstream — the
            // heuristic tier states whatever it receives as a fact. So only
            // records whose own stated subject IS the question's topic are
            // admitted: "What is my hobby?" ↔ "Моє хобі — плавання.", never
            // "What is my job?" ↔ that same hobby record. No on-topic record
            // → nothing admitted, so a missing fact yields no candidate
            // rather than an unrelated one.
            guard let topic = PersonalQuestionShape.selfQuestionTopic(query.text) else { return connectedResult }
            // A record whose subject IS the question's topic was found by
            // the question itself.
            let onTopic = scored.map(\.memory).filter {
                PersonalTopicMatch.factSubject(of: $0.record.canonicalContent, matches: topic)
            }.map { memory -> ScoredMemory in
                var matched = memory
                matched.matchesCurrentMessage = true
                return matched
            }
            return Self.boundedFallback(onTopic, query: query)
        case .voiceAssistant:
            // Not yet wired into any live pipeline (see `PersonalAISurface
            // .voiceAssistant`'s own doc comment) and not evidenced/requested
            // here — no fallback for a surface with no real usage to reason
            // about yet, rather than guessing at its eventual shape.
            return connectedResult
        }
    }

    /// The bounded fallback selection shared by both surfaces: the
    /// `semanticCandidateBound` highest-scoring candidates, then the usual
    /// `minScore` / `limit`.
    private static func boundedFallback(_ candidates: [ScoredMemory], query: RetrievalQuery) -> [ScoredMemory] {
        candidates
            .sorted { $0.score > $1.score }
            .prefix(semanticCandidateBound)
            .filter { $0.score >= query.minScore }
            .sorted { $0.score > $1.score }
            .prefix(query.limit)
            .map { $0 }
    }

    // MARK: - Category priors

    /// A light nudge: on the G2 reply surface, `style`/`preferences` matter
    /// more; in Personal AI Chat everything is fair game. `projects`/`people`
    /// get a nudge whenever the query text hints at project/person talk.
    static func categoryPrior(_ category: MemoryCategory, surface: PersonalAISurface, queryText: String) -> Double {
        let l = queryText.lowercased()
        switch category {
        case .style:
            return surface == .g2Replies ? 0.8 : 0.4
        case .preferences:
            return 0.5
        case .projects:
            return ["project", "build", "launch", "ship", "bug", "feature", "deadline", "roadmap", "app", "code"].contains(where: l.contains) ? 0.9 : 0.4
        case .people:
            return 0.4
        case .profile:
            return 0.5
        case .knowledge:
            return 0.45
        case .episodes:
            return 0.35
        case .workingContext:
            return 0.4
        case .conversationArchive:
            // A user statement kept as conversation context (no fact shape).
            // Below every fact category so a fact always outranks it, but
            // non-zero so a topically connected excerpt that has aged a
            // little still clears `minScore`. Admission still requires a
            // topical connection — the prior never admits on its own.
            return 0.3
        case .rules:
            return 0.0
        }
    }
}

/// A topic-agnostic, purely grammatical signal: does this utterance ask
/// the LISTENER about THEMSELVES, not what it asks about. "What are you
/// working on?", "What do you do in your free time?", "What's your
/// favorite coffee?", "What are you doing today?" all share this shape.
/// "What's the weather like?" does not (no second person). "Do you think
/// it will rain later?" does not either, despite containing "you" — it's
/// a yes/no opinion question, not one asking the listener to describe
/// themselves (confirmed as a real false-positive during this feature's
/// own test run, hence the WH-starter requirement below, not just "any
/// question with you/your"). **Still true after the physical punctuation
/// fix below**: "Do you like swimming?" is the SAME yes/no shape as "Do
/// you think it will rain later?" — this detector still, deliberately,
/// does not fire for either. Widening to yes/no-starters ("do/are/can/have
/// you…") was considered and rejected here: distinguishing "asks about a
/// personal attribute" from "asks a yes/no opinion about something else"
/// when both share identical starter grammar is exactly the kind of
/// judgment call this file's own architecture keeps out of a keyword/topic
/// table and defers to the downstream generation-time LLM — see
/// `PersonalAIKnowledgeAdapter`'s own doc comment on how that judgment
/// already happens once a candidate reaches generation. Deliberately NOT a
/// topic, synonym, or translation table — it never inspects what the
/// question is about, only its grammatical shape, so it generalizes to any
/// future personal information without naming it. Covers this app's three primary source
/// languages (EN/DE/PL — G2 never hears Ukrainian as the "heard" language,
/// only as memory's own language), mirroring `LightweightLocalReplyGenerator
/// .Language`'s own three-language scope.
enum PersonalQuestionShape {
    private static let secondPersonMarkers: [String] = [
        "you", "your", "youre", "yours",
        "du", "dein", "deine", "deinen", "deiner", "deines", "dir", "dich",
        "ty", "twoj", "twoja", "twoje", "twoim", "twojej", "ciebie", "cie", "tobie",
    ]

    /// First-person counterpart, for `asksAboutOneself` (`.personalChat`
    /// only — see that function's own doc comment for why the surfaces
    /// need different pronoun person, not just a different surface flag).
    /// Symmetric with `secondPersonMarkers` above, same three languages.
    private static let firstPersonMarkers: [String] = [
        "my", "mine", "myself",
        "ich", "mein", "meine", "meinen", "meiner", "meines", "mir", "mich",
        "ja", "moj", "moja", "moje", "moim", "mojej", "mnie", "siebie",
    ]

    /// WH-question starters ("what"/"how"/"where"/"which" and equivalents)
    /// — NOT yes/no starters ("do you", "are you", "can you", …), which ask
    /// for a yes/no/opinion answer, not a description of the listener.
    private static let whStarters: [String] = [
        "what", "whats", "how", "where", "which",
        "was", "wie", "wo", "welche", "welcher", "welches",
        "co", "jak", "gdzie", "jaki", "jaka", "jakie", "jakim",
    ]

    /// `true` for an utterance that BOTH opens with a WH-starter AND
    /// contains a second-person marker token — narrower than "any question
    /// mentioning you/your" on purpose (see this type's own doc comment
    /// for the false positive that required it).
    ///
    /// **PHYSICAL FIX**: this used to also require `text.hasSuffix("?")`.
    /// Physically confirmed (repeated device console captures, both this
    /// task and earlier): real STT transcripts never carry terminal
    /// punctuation at all — `finalTranscript="What do you do on weekends"`,
    /// `finalTranscript="Have you been here before"`, no question mark on
    /// either, ever. Every existing unit test in this codebase instead
    /// hardcodes a literal `"?"` into its Swift string literal (`"What do
    /// you do in your free time?"`), which is exactly why those tests kept
    /// passing while the identical shape failed physically — the tests
    /// exercised a shape production input never actually has. Requiring
    /// `?` made this detector, in practice, permanently false on real
    /// hardware: `MemoryRetriever`'s own G2 candidate fallback (below)
    /// could never fire, so a genuinely listener-directed personal
    /// question (`selectedCount=0` despite `candidateCount=10`) never
    /// found its own account's facts, no matter how many were stored.
    /// Dropping the requirement is the sole change — the WH-starter +
    /// second-person-marker combination is untouched, still the same
    /// narrow, already-tested, topic-agnostic grammatical signal it always
    /// was; punctuation was never a semantically necessary part of that
    /// signal, only an artifact of how this was first written and tested.
    ///
    /// Deliberately NOT `TextSimilarity.tokens` for the second-person
    /// check — that function's whole job is to STRIP pronouns like
    /// "you"/"your" as stopwords before relevance scoring, which is
    /// exactly what this check needs to see, not discard.
    static func asksAboutTheListener(_ text: String) -> Bool {
        let lower = text.lowercased().trimmingCharacters(in: .whitespaces)
        guard whStarters.contains(where: { lower.hasPrefix($0) }) else { return false }
        let tokens = lower
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        return tokens.contains { secondPersonMarkers.contains($0) }
    }

    /// **`.personalChat`'s own counterpart to `asksAboutTheListener`.**
    /// Same WH-starter requirement, but FIRST-person markers ("my"/"mine"),
    /// not second-person ("you"/"your") — a G2 turn is the OTHER PERSON
    /// asking the wearer "what's YOUR hobby?"; an AI Chat turn is the user
    /// asking their own assistant "what's MY hobby?" — grammatically the
    /// mirror image, not the same shape. `asksAboutTheListener` alone would
    /// never fire for ordinary AI Chat phrasing ("What is my hobby?" has no
    /// "you"/"your" token at all) — this is why widening the SURFACE gate
    /// alone (below, in `retrieve`) would not have been sufficient; the
    /// SHAPE check itself needed a first-person variant too.
    ///
    /// Same topic-agnostic, no-keyword-table discipline as `asksAboutTheListener`
    /// — it inspects grammatical shape only, never what the question is
    /// about, so it generalizes to any future personal fact without naming
    /// one. Scoped to the same three languages `whStarters`/`secondPersonMarkers`
    /// already cover (EN/DE/PL) — no new language added; extending to a
    /// Ukrainian-PHRASED query is a separate, not-yet-evidenced need.
    ///
    /// The WH-starter must be the utterance's whole FIRST WORD, not merely a
    /// prefix of it — "Could my…" (Polish "co"), "Would…"/"Wo…" (German
    /// "wo"), "However my…" ("how"), "Wasn't my…" ("was") are not
    /// WH-questions. (`asksAboutTheListener` is deliberately left as is.)
    static func asksAboutOneself(_ text: String) -> Bool {
        let tokens = words(text)
        guard let first = tokens.first else { return false }
        if whStarters.contains(first) {
            return tokens.contains { firstPersonMarkers.contains($0) || englishSubjectPronouns.contains($0) }
        }
        // "В якому місті я живу?", "З ким я працюю?" — a Ukrainian
        // question word may follow a preposition.
        let ukrainianStarter = ukrainianPrepositions.contains(first) && tokens.count > 1 ? tokens[1] : first
        if ukrainianWhStarters.contains(ukrainianStarter) {
            return tokens.contains { ukrainianFirstPersonMarkers.contains($0) }
        }
        return false
    }

    /// Opens with a question word — an EN/DE/PL WH-word, or any case form of
    /// a Ukrainian question word, possibly after a preposition ("Ким я
    /// працюю", "Яку каву я люблю", "В якому місті я живу"). Needs no "?":
    /// G2's on-device recognizer never adds punctuation, and the
    /// nominative-only lists elsewhere let such a G2 question be stored as a
    /// remembered statement and answered with a template.
    static func opensWithQuestionWord(_ text: String) -> Bool {
        let tokens = words(text)
        guard let first = tokens.first else { return false }
        if whStarters.contains(first) { return true }
        let ukrainianStarter = ukrainianPrepositions.contains(first) && tokens.count > 1 ? tokens[1] : first
        return ukrainianWhStarters.contains(ukrainianStarter)
    }

    /// "How tall am I?", "What do you know about me?" — a question about
    /// oneself with no possessive. Kept out of `firstPersonMarkers` so
    /// `selfQuestionTopic` (which needs a possessive) is unaffected.
    private static let englishSubjectPronouns: Set<String> = ["i", "me"]

    /// Ukrainian self-questions ("Скільки я зростом?", "Яке моє хобі?",
    /// "Де я працював?"). Used only by `asksAboutOneself` — never by
    /// `asksAboutTheListener` — and `selfQuestionTopic` still needs a
    /// possessive from `firstPersonPossessives`, so the topic-matched
    /// retrieval fallback is unchanged.
    /// Every case form of the question words — "Якого я зросту?", "Якої я
    /// думки…", "Скількох…", "Чия…" — not only the nominative.
    private static let ukrainianWhStarters: Set<String> = [
        "що", "чого", "чому", "чим", "як", "коли", "де", "хто", "кого", "кому", "ким", "чи",
        "скільки", "скількох", "скільком", "звідки", "куди", "навіщо", "нащо",
        "який", "яка", "яке", "які", "якого", "якої", "якому", "якій", "яким", "якою", "яку", "яких", "якими",
        "чий", "чия", "чиє", "чиї", "чийого", "чиєї", "чиїм", "чиїх",
        "котрий", "котра", "котре", "котрі", "котрого", "котрої", "котрому", "котрій",
    ]
    private static let ukrainianPrepositions: Set<String> = [
        "в", "у", "з", "із", "зі", "до", "на", "від", "про", "для", "за", "о", "об", "по", "під", "над", "при", "через",
    ]
    private static let ukrainianFirstPersonMarkers: Set<String> = [
        "я", "мене", "мені", "мною", "мій", "моя", "моє", "мої", "мого", "моєї", "моїх", "моєму", "моїй", "моїм", "моїми",
    ]

    /// The words naming WHAT a first-person self-question asks about —
    /// "What is my hobby?" → ["hobby"], "What is my favorite coffee?" →
    /// ["favorite", "coffee"], "Was ist mein Hobby?" → ["hobby"]. `nil` when
    /// the message is not a self-question (`asksAboutOneself`) or names no
    /// topic after a first-person possessive ("What did I tell you about
    /// myself?") — such a question cannot be matched to one specific fact.
    static func selfQuestionTopic(_ text: String) -> [String]? {
        guard asksAboutOneself(text) else { return nil }
        let tokens = words(text)
        guard let index = tokens.firstIndex(where: { firstPersonPossessives.contains($0) }) else { return nil }
        let topic = Array(tokens[(index + 1)...].prefix(3))
        return topic.isEmpty ? nil : topic
    }

    /// The words naming WHAT a listener question asks about — "What are your
    /// hobbies?" → ["hobbies"], "What's your favorite coffee?" →
    /// ["favorite", "coffee"], "Was ist dein Hobby?" → ["hobby"]. `nil` when
    /// no second-person possessive is followed by a word ("What do you do?",
    /// "What are you working on?"). Callers gate on `asksAboutTheListener`
    /// first; this only names the topic, it never decides the shape.
    static func listenerQuestionTopic(_ text: String) -> [String]? {
        let tokens = words(text)
        guard let index = tokens.firstIndex(where: { secondPersonPossessives.contains($0) }) else { return nil }
        let topic = Array(tokens[(index + 1)...].prefix(3))
        return topic.isEmpty ? nil : topic
    }

    /// The possessive subset of `secondPersonMarkers` — "your HOBBY",
    /// "dein HOBBY", "twoje HOBBY".
    private static let secondPersonPossessives: Set<String> = [
        "your", "dein", "deine", "deinen", "deiner", "deines",
        "twoj", "twoja", "twoje", "twoim", "twojej",
    ]

    /// The possessive subset of `firstPersonMarkers` — the word right before
    /// the thing being asked about ("my HOBBY", "mein HOBBY", "moje HOBBY").
    private static let firstPersonPossessives: Set<String> = [
        "my", "mein", "meine", "meinen", "meiner", "meines",
        "moj", "moja", "moje", "moim", "mojej",
    ]

    private static func words(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }
}

/// Does a stored "my <subject> — <value>" fact talk about the topic a
/// self-question names? Topic-agnostic: compares the fact's subject head
/// noun ("Моє **хобі** — плавання.", "My favorite **coffee** is …") with the
/// question's topic words after a script-level normalization — Cyrillic is
/// transliterated letter by letter, plural endings, doubled letters and
/// y/i are folded — so "хобі" ↔ "hobby"/"hobbies" match while "job" ↔
/// "хобі" or "name" ↔ "хобі" never do. No list of topics anywhere; a fact
/// whose subject is a different word in another language (e.g. "кава" vs
/// "coffee") simply does not match, rather than guessing.
enum PersonalTopicMatch {
    static func factSubject(of content: String, matches topic: [String]) -> Bool {
        guard let head = subjectHead(of: content) else { return false }
        let key = comparable(head)
        return topic.contains { comparable($0) == key }
    }

    /// The last word of the fact's subject phrase. Located through
    /// `HeuristicMemoryExtractor.copulaValue` — the same parser that
    /// recognized the fact when it was stored — so this never re-implements
    /// that shape; `nil` for any record not shaped "my <subject> — <value>".
    static func subjectHead(of content: String) -> String? {
        guard let value = HeuristicMemoryExtractor.copulaValue(in: content), !value.isEmpty,
              let range = content.range(of: value, options: [.backwards, .caseInsensitive])
        else { return nil }
        let subjectWords = content[..<range.lowerBound].lowercased()
            .components(separatedBy: CharacterSet.letters.inverted)
            .filter { !$0.isEmpty && !["is", "are"].contains($0) }
        return subjectWords.last
    }

    static func comparable(_ word: String) -> String {
        var s = word.lowercased().map { transliteration[$0] ?? String($0) }.joined()
        s = s.replacingOccurrences(of: "kh", with: "h").replacingOccurrences(of: "ph", with: "f")
        if s.hasSuffix("ies"), s.count > 4 {
            s = String(s.dropLast(3)) + "i"
        } else if s.hasSuffix("s"), !s.hasSuffix("ss"), s.count > 3 {
            s = String(s.dropLast())
        }
        s = s.replacingOccurrences(of: "y", with: "i")
        var folded = ""
        for ch in s where ch != folded.last { folded.append(ch) }
        return folded
    }

    /// Letter-by-letter Cyrillic → Latin (Ukrainian national scheme, plus
    /// the few non-Ukrainian Cyrillic letters). A script table, not a
    /// vocabulary: it never maps one word to another.
    private static let transliteration: [Character: String] = [
        "а": "a", "б": "b", "в": "v", "г": "h", "ґ": "g", "д": "d", "е": "e", "є": "ie",
        "ж": "zh", "з": "z", "и": "y", "і": "i", "ї": "i", "й": "i", "к": "k", "л": "l",
        "м": "m", "н": "n", "о": "o", "п": "p", "р": "r", "с": "s", "т": "t", "у": "u",
        "ф": "f", "х": "h", "ц": "ts", "ч": "ch", "ш": "sh", "щ": "shch", "ь": "", "ю": "iu",
        "я": "ia", "ы": "y", "э": "e", "ё": "io", "ъ": "", "'": "", "’": "", "ʼ": "",
    ]
}

/// Sweeps expired records to `.archived` so `MemoryRetriever` (and therefore
/// every prompt) never sees them. Pure — returns the records to persist;
/// the caller writes them back.
enum MemoryMaintenance {
    static func archivingExpired(in records: [MemoryRecord], now: Date = .now) -> [MemoryRecord] {
        records.filter { $0.status == .active && $0.isExpired(now: now) }
            .map { record in
                var updated = record.touched(now: now)
                updated.status = .archived
                return updated
            }
    }
}

/// Whose fact is a memory record? Live Assistant offers records found by
/// MEANING as candidate answers about the wearer; a record about someone
/// else ("Мій брат працює лікарем", "Моя подруга Марія родом з Одеси",
/// "My colleague Anna loves tennis") must never be one of them.
///
/// A relationship word counts only as a possessed noun phrase ("мій брат",
/// "моєму братові", "my colleague", "dein Bruder", "twoja siostra") or as
/// the record's very first word ("Брат працює…") — so "Я працюю менеджером"
/// or "I am a manager" stays the wearer's own fact. Bounded, topic-free
/// vocabulary: the extractor's `relationalSubjects` as stems (Ukrainian case
/// forms "братові", "подрузі", "сестрою"), plus German / Polish forms the
/// other person's question may use. Used only to keep E5 additions about
/// the wearer; lexical retrieval is untouched.
enum MemorySubject {

    /// Stems matched as `word == stem` or `stem` + at most 3 letters.
    private static let relationStems: [String] = [
        // Ukrainian
        "друг", "друз", "подруг", "подруз", "колег", "менеджер", "керівник", "чоловік", "дружин",
        "син", "дочк", "доньк", "дочц", "доньц", "мам", "тат", "брат", "сестр", "хлопц", "хлопець", "дівчин",
        // German
        "bruder", "brüder", "schwester", "kollege", "kollegin", "freund", "freundin", "sohn", "tochter", "mutter", "vater", "chef",
        // Polish
        "brat", "siostr", "koleg", "koleżank", "przyjaci", "syn", "córk", "matk", "ojc", "ojciec", "żon", "mąż", "męż", "szef",
    ]
    /// Relationship words that can also describe the wearer themself ("Are
    /// you a manager?", "Bist du der Chef?") — they name a relation in a
    /// question only when possessed ("your manager").
    private static let roleWords: Set<String> = [
        "manager", "managers", "boss", "partner", "менеджер", "менеджером", "керівник", "керівником",
        "chef", "szef", "szefem", "чоловік",
    ]
    /// English words: exact, plural or possessive only ("son" must not
    /// match "song").
    private static let englishRelations: Set<String> = [
        "friend", "colleague", "coworker", "manager", "boss", "husband", "wife",
        "son", "daughter", "mother", "mom", "mum", "father", "dad", "brother", "sister",
        "boyfriend", "girlfriend", "partner",
    ]
    /// Ordinary words that happen to share a stem ("другий" — second,
    /// "синій" — blue).
    private static let notRelations: Set<String> = [
        "другий", "друге", "другого", "другому", "другим", "другої", "другою", "другій", "другі", "других",
        "синій", "синя", "синє", "сині", "синього", "синьої", "синьому", "синім",
    ]
    /// First- and second-person possessives (UK / EN / DE / PL).
    private static let possessives: Set<String> = [
        "мій", "моя", "моє", "мої", "мого", "моєї", "моєму", "моїй", "моїм", "мою", "моїх",
        "твій", "твоя", "твоє", "твої", "твого", "твоєї", "твоєму", "твоїй", "твоїм", "твою", "твоїх",
        "наш", "наша", "наше", "наші", "нашого", "нашої", "нашому", "нашій",
        "my", "our", "your",
        "mein", "meine", "meinem", "meinen", "meiner", "dein", "deine", "deinem", "deinen", "deiner",
        "ihr", "ihre", "ihrem", "ihren", "ihrer", "unser", "unsere",
        "mój", "moja", "moje", "mojego", "mojej", "mojemu", "moim", "moją",
        "twój", "twoja", "twoje", "twojego", "twojej", "twojemu", "twoim", "twoją",
        "nasz", "nasza", "naszego", "naszej",
    ]

    static func isRelationWord(_ word: String) -> Bool {
        let w = word.lowercased()
        guard !notRelations.contains(w) else { return false }
        if englishRelations.contains(w) { return true }
        if w.hasSuffix("s"), englishRelations.contains(String(w.dropLast())) { return true }
        return relationStems.contains { w == $0 || (w.hasPrefix($0) && w.count - $0.count <= 3) }
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.letters.inverted)
            .filter { !$0.isEmpty }
    }

    /// A relationship word possessed by someone ("мій брат", "your sister").
    private static func possessedRelation(in words: [String], within limit: Int) -> Bool {
        let window = Array(words.prefix(limit))
        return window.indices.contains { i in
            isRelationWord(window[i]) && (i == 0 || possessives.contains(window[i - 1]))
        }
    }

    /// The record's subject is another person: a possessed relationship
    /// word among its first three words ("Мій брат…", "Моєму братові…",
    /// "My colleague Anna…"), or one opening the record ("Брат працює…").
    static func isAboutSomeoneElse(_ canonicalContent: String) -> Bool {
        possessedRelation(in: words(canonicalContent), within: 3)
    }

    /// The question itself is about a relation ("What does your brother
    /// do?", "Wie alt ist dein Bruder?", "Do you have a sister?", "Masz
    /// brata?") — then such records may answer it. A role word that may
    /// describe the wearer counts only when possessed: "Are you a manager?"
    /// names no relation, "Who is your manager?" does.
    static func namesARelation(_ question: String) -> Bool {
        let all = words(question)
        return all.indices.contains { i in
            guard isRelationWord(all[i]) else { return false }
            if i > 0, possessives.contains(all[i - 1]) { return true }
            return !roleWords.contains(all[i])
        }
    }

    /// The question names a person that the record names too ("Do you know
    /// Anna?" ↔ "My colleague Anna loves tennis") — capitalized words after
    /// the first, at least three letters.
    static func sharesAName(question: String, record: String) -> Bool {
        let names = question.components(separatedBy: CharacterSet.letters.inverted)
            .filter { !$0.isEmpty }
            .dropFirst()
            .filter { $0.count >= 3 && $0.first?.isUppercase == true }
            .map { $0.lowercased() }
        guard !names.isEmpty else { return false }
        let recordWords = Set(words(record))
        return names.contains(where: recordWords.contains)
    }

    /// Records a question addressed to the wearer may be answered from:
    /// another person's facts are dropped unless the question names that
    /// relation or that person. "Are you 45?" must never surface "Моєму
    /// братові 45 років." as the wearer's answer.
    static func wearerFacts(_ records: [MemoryRecord], forQuestionToWearer question: String) -> [MemoryRecord] {
        guard !namesARelation(question) else { return records }
        return records.filter { record in
            !isAboutSomeoneElse(record.canonicalContent) || sharesAName(question: question, record: record.canonicalContent)
        }
    }
}
