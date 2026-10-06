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

    /// Bound on how many records the `.g2Replies` listener-question fallback
    /// below may admit past the lexical gate, per turn. Small and fixed —
    /// "a capable model may judge a handful of candidates," never "dump the
    /// memory store."
    static let semanticCandidateBound = 3

    func retrieve(
        _ query: RetrievalQuery,
        from records: [MemoryRecord],
        semantic semanticContext: SemanticContext? = nil
    ) -> [ScoredMemory] {
        let queryText = ([query.text] + query.recentContext).joined(separator: " ")
        let queryTokens = TextSimilarity.tokenSet(queryText)

        // Every eligible record with its score AND its topical-connection
        // verdict: the admission rule below is unchanged, and the
        // `.g2Replies` fallback after it can see the non-connected records.
        struct Scored {
            var memory: ScoredMemory
            var hasTopicalConnection: Bool
        }
        let scored: [Scored] = records.compactMap { record in
            guard record.isRetrievable(now: query.now) else { return nil }
            guard record.scope.appliesTo(surface: query.surface) else { return nil }
            guard record.category != .rules else { return nil } // rules are injected unconditionally, not retrieved

            var components: [String: Double] = [:]

            // Semantic — current message weighted fully, recent context at 0.4.
            let semMain = TextSimilarity.semanticSimilarity(query.text, record.canonicalContent)
            let semContext = query.recentContext.isEmpty ? 0 :
                TextSimilarity.semanticSimilarity(query.recentContext.joined(separator: " "), record.canonicalContent)
            let semEntities = record.entities.isEmpty ? 0 :
                (queryTokens.isDisjoint(with: Set(record.entities.flatMap { TextSimilarity.tokens($0) })) ? 0 : 0.5)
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

            // A record with genuinely zero topical connection is never
            // carried by importance/recency alone — that is the "don't
            // pollute the prompt" guarantee.
            let hasTopicalConnection = semantic > 0.05 || projectHit || personHit || profileLookupHit

            let raw = components.values.reduce(0, +)
            let maxPossible = weights.semantic + weights.categoryPrior + weights.recency
                + weights.importance + weights.confirmed + weights.pinned
                + weights.projectMatch + weights.personMatch
            let score = raw / maxPossible

            return Scored(memory: ScoredMemory(record: record, score: score, components: components), hasTopicalConnection: hasTopicalConnection)
        }

        let connectedResult = scored
            .filter(\.hasTopicalConnection)
            .map(\.memory)
            .filter { $0.score >= query.minScore }
            .sorted { $0.score > $1.score }
            .prefix(query.limit)
            .map { $0 }
        guard connectedResult.isEmpty else { return connectedResult }

        switch query.surface {
        case .g2Replies:
            // G2 listener-question fallback. No embedding model ships in
            // production (`NoSemanticScorer`), so a lexical miss cannot judge
            // "Моє хобі — плавання." relevant to "What do you do in your free
            // time?". When NOTHING survived the gate and the utterance asks
            // about the listener (`PersonalQuestionShape.asksAboutTheListener`),
            // a small bounded set of the account's facts is passed on for the
            // capable reply model to judge.
            guard PersonalQuestionShape.asksAboutTheListener(query.text) else { return connectedResult }
            let candidates = scored.map(\.memory)
            // A listener question that NAMES a topic ("What are your
            // hobbies?") gets the records stated about that topic first —
            // otherwise the bound is filled purely by score, which lets
            // higher-importance `.profile` facts take every slot for every
            // question, so a hobby/preference never reaches generation. Only
            // when a topic is named AND at least one record matches it does
            // this narrow anything; every other listener question keeps the
            // broad bounded selection.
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
            let onTopic = scored.map(\.memory).filter {
                PersonalTopicMatch.factSubject(of: $0.record.canonicalContent, matches: topic)
            }
            return Self.boundedFallback(onTopic, query: query)
        case .voiceAssistant:
            return connectedResult
        }
    }

    /// The bounded fallback selection: the `semanticCandidateBound`
    /// highest-scoring candidates, then the usual `minScore` / `limit`.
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
        case .rules, .conversationArchive:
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
/// table and defers to the downstream generation-time LLM. Deliberately NOT a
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
    /// hardware. Dropping the requirement is the sole change — the WH-starter +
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
        guard let first = tokens.first, whStarters.contains(first) else { return false }
        return tokens.contains { firstPersonMarkers.contains($0) }
    }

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
/// question names? Topic-agnostic: compares the fact's subject head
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
