import Foundation
import os

/// The one implementation of `PersonalAIContextBuilding`. Personal AI Chat
/// and the future G2 personalization seam both call this — the only thing
/// that differs is `PersonalAIContextRequest.surface`.
///
/// Pipeline: load store → archive expired records → retrieve relevant memory
/// → resolve active rules (scope + priority) → project style → render a
/// token-budgeted block. Every step is a separate, independently tested
/// type; this composes them.
struct DefaultPersonalAIContextBuilder: PersonalAIContextBuilding {

    private let store: any PersonalMemoryStore
    private let retriever: MemoryRetriever
    private let interpreter: CommandInterpreter
    private static let profileQuestions = ProfileQuestionDetector()
    /// Optional cross-lingual semantic layer. `nil` / inert
    /// (`NoSemanticScorer`) → retrieval is purely lexical, exactly as
    /// before. When active, the builder embeds the query and folds a
    /// semantic score into ranking via `MemoryRetriever.SemanticContext`.
    private let semanticScorer: (any SemanticMemoryScoring)?
    /// Derived vector storage for the semantic layer. Rebuildable; never
    /// authoritative. Only touched when `semanticScorer` is active.
    private let vectorIndex: EmbeddingVectorIndex?

    init(
        store: any PersonalMemoryStore,
        retriever: MemoryRetriever = MemoryRetriever(),
        interpreter: CommandInterpreter = CommandInterpreter(),
        semanticScorer: (any SemanticMemoryScoring)? = nil,
        vectorIndex: EmbeddingVectorIndex? = nil
    ) {
        self.store = store
        self.retriever = retriever
        self.interpreter = interpreter
        self.semanticScorer = semanticScorer
        self.vectorIndex = vectorIndex
    }

    /// The wired semantic layer, but only when it is real (non-inert) and
    /// has vector storage — otherwise `nil` and retrieval stays lexical.
    private var activeSemantic: (scorer: any SemanticMemoryScoring, index: EmbeddingVectorIndex)? {
        guard let semanticScorer, semanticScorer.isActive, let vectorIndex else { return nil }
        return (semanticScorer, vectorIndex)
    }

    /// How many unmatched recent notes an explicit question may be offered.
    static let unmatchedRecentNoteBound = 6

    /// Surfaces that get F3 semantic additions — Personal AI only.
    static let semanticSurfaces: Set<PersonalAISurface> = [.personalChat, .voiceAssistant]

    func buildContext(_ request: PersonalAIContextRequest) async -> PersonalAIContext {
        let memoryEnabled = await store.isMemoryEnabledGlobally()
        let excludedConversation = request.conversationID.map { id in
            Task { await store.isConversationExcluded(id) }
        }

        // Memory disabled globally, or this conversation opted out → no
        // retrieved memory at all. Rules still apply (they are the user's
        // explicit instructions, not "memory about them"), but nothing is
        // recalled.
        let conversationExcluded = await (excludedConversation?.value ?? false)
        let disabled = !memoryEnabled

        // 1. Maintenance: archive expired records so they can never be retrieved.
        let allRecords = await store.allMemories()
        let toArchive = MemoryMaintenance.archivingExpired(in: allRecords, now: request.now)
        if !toArchive.isEmpty {
            await store.upsert(toArchive)
        }
        let liveRecords = allRecords.map { record -> MemoryRecord in
            if let archived = toArchive.first(where: { $0.id == record.id }) { return archived }
            return record
        }
        // A question is never an earlier statement. Unpunctuated G2 questions
        // ("Яку каву я люблю") were archived as if the user had said them,
        // then quoted back as the answer — on G2 and in AI Chat. Such records
        // already in a store are left untouched, just never retrieved.
        .filter { !Self.isArchivedQuestion($0) }

        // 2. Rules — always evaluated, never retrieval-gated.
        let rules = await store.allRules()
            .filter { $0.isActive(now: request.now, surface: request.surface) }
            .sorted { $0.priority < $1.priority }

        // 3. Current-message instruction (highest priority tier).
        let currentInstruction = Self.currentInstruction(in: request.userMessage, interpreter: interpreter)

        // Is this turn asking to recall a stored profile / identity fact
        // ("what is my name?", "де я живу?")? If so, `.profile` records are
        // let past retrieval's generic topical-connection gate and rendered
        // as **known user facts** — a Personal AI must answer identity
        // questions with no semantic model, even cross-lingually.
        let profileLookup = request.profileLookup || !Self.profileQuestions.aspects(in: request.userMessage).isEmpty

        // Personal AI surfaces only: a question about the user's own
        // height / weight (see the measurement lookup in step 4).
        let askedMeasurement = Self.semanticSurfaces.contains(request.surface)
            ? PersonalSelfStatement.askedMeasurement(in: request.userMessage)
            : nil
        // Same for the user's family ("Скільки в мене дітей?") and
        // occupation ("Ким я працюю?" — "Я юрист" shares no word with it).
        let askedFamily = Self.semanticSurfaces.contains(request.surface)
            ? PersonalSelfStatement.askedFamily(in: request.userMessage)
            : nil
        let askedOccupation = Self.semanticSurfaces.contains(request.surface)
            && Self.profileQuestions.aspects(in: request.userMessage).contains(.occupation)

        // 4. Retrieval.
        var scored: [ScoredMemory] = []
        // F3 — records found by meaning, ADDED to lexical retrieval (never
        // replacing or reordering it). Personal AI surfaces only (AI Chat,
        // G2 Personal AI questions, Voice): Live Translation's `.g2Replies`
        // stays exactly lexical.
        var semanticAdded: [ScoredMemory] = []
        if !disabled && !conversationExcluded {
            let query = RetrievalQuery(
                text: request.userMessage,
                recentContext: request.recentConversation,
                surface: request.surface,
                projectHints: request.projectHints.map { $0.lowercased() },
                personHints: request.personHints.map { $0.lowercased() },
                now: request.now,
                profileLookup: profileLookup
            )

            // 4a. Cross-lingual semantic layer (additive, best-effort). Only
            //     runs when a real scorer is wired — never when memory is
            //     disabled or the conversation is excluded (this whole block
            //     is already gated on that). Any failure leaves
            //     `semanticContext == nil` and retrieval is purely lexical.
            //     Live Assistant (`semanticQuery`, `.g2Replies` only through
            //     the G2 listener answerer) opts in per request; every other
            //     `.g2Replies` request stays exactly lexical.
            let semanticText: String? = Self.semanticSurfaces.contains(request.surface)
                ? request.userMessage
                : request.semanticQuery
            let semanticContext = semanticText != nil
                ? await Self.semanticContext(
                    for: semanticText ?? "",
                    candidates: liveRecords.filter { $0.isRetrievable(now: request.now) },
                    using: activeSemantic
                )
                : nil

            // Lexical retrieval is exactly what it was without F3.
            scored = retriever.retrieve(query, from: liveRecords, semantic: nil)
            // A Personal AI question about the user's own height / weight
            // ("Якого я зросту?") shares no word with the stored statement
            // ("Я 170 см ростом"); the newest record of that measurement is
            // the answer — found by its own shape, with or without E5.
            // The answering records lead the list (moved to the front when
            // lexical retrieval already had them further down): the renderer
            // shows only the first few known facts.
            let eligible = liveRecords.filter {
                $0.isRetrievable(now: request.now) && $0.scope.appliesTo(surface: request.surface) && $0.category != .rules
            }
            var answering: [MemoryRecord] = []
            if let kind = askedMeasurement,
               let newest = eligible.filter({ PersonalSelfStatement.measurement(in: $0.canonicalContent) == kind })
                   .max(by: { $0.updatedAt < $1.updatedAt }) {
                answering.append(newest)
            }
            if askedFamily != nil || askedOccupation {
                answering += eligible
                    .filter { record in
                        if let kinds = askedFamily, let kind = PersonalSelfStatement.family(in: record.canonicalContent) { return kinds.contains(kind) }
                        return askedOccupation && PersonalSelfStatement.isOccupationStatement(record.canonicalContent)
                    }
                    .sorted { $0.updatedAt > $1.updatedAt }
                    .prefix(3)
            }
            if !answering.isEmpty {
                let ids = Set(answering.map(\.id))
                scored.removeAll { ids.contains($0.record.id) }
                scored.insert(contentsOf: answering.map { ScoredMemory(record: $0, score: 1, components: ["selfFact": 1], matchesCurrentMessage: true) }, at: 0)
            }
            if let semanticContext {
                var excluded = Set(scored.map(\.record.id))
                let rankByMeaning: Bool
                if Self.semanticSurfaces.contains(request.surface) {
                    // A direct question about the user ("Якого я зросту?",
                    // "How tall am I?") is offered the closest records by
                    // meaning; any other turn only records that clearly
                    // stand out. See `MemoryRetriever.semanticMatches`.
                    rankByMeaning = PersonalQuestionShape.asksAboutOneself(request.userMessage)
                } else {
                    // Live Assistant: the other person asks the wearer
                    // ("How tall are you?", "Wie groß bist du?"). Measured
                    // (stage 0): without a subject filter E5 offered the
                    // brother's / colleague's / friend's facts for 13/23
                    // questions to the wearer — "Where are you from?" got
                    // the friend's Odesa INSTEAD of the wearer's Poltava.
                    // A record about someone else is never added by meaning
                    // unless the question itself names a relation.
                    let question = semanticText ?? ""
                    let analysis = G2ListenerQuestion.analyze(question)
                    rankByMeaning = analysis.isQuestion && analysis.addressesListener
                    if !MemorySubject.namesARelation(question) {
                        excluded.formUnion(liveRecords.filter { MemorySubject.isAboutSomeoneElse($0.canonicalContent) }.map(\.id))
                    }
                }
                semanticAdded = MemoryRetriever.semanticMatches(
                    query, from: liveRecords, semantic: semanticContext,
                    excluding: excluded,
                    rankByMeaning: rankByMeaning
                )
            }

            // Runtime-forensic trace — content-free: category + a one-way
            // hash per selected record, never canonicalContent itself,
            // never the whole store. Answers directly, from a real device
            // run: was the semantic scorer active at all (it ships inert —
            // `NoSemanticScorer` — so this should read "none"/"no" in
            // production today), and what (if anything) survived to the
            // context builder.
            //
            // PRODUCTION RUNTIME INVESTIGATION: this used to be logged for
            // `.g2Replies` only. Physical report: AI Chat's OWN surface
            // (`.personalChat`) showed `retrieved=0/0` (see `PERSONAL_AI_CHAT`'s
            // own trace, `PersonalAIService.send`) for a genuinely stored
            // fact — with NO equivalent line to show whether that was
            // because `candidateCount` (the store's own retrievable-record
            // count, BEFORE any relevance filtering) was already 0 at this
            // exact point, or because retrieval ran but selected nothing.
            // Widened to `.personalChat` too — same fields, same content-free
            // discipline, no new mechanism — so this exact question is
            // directly answerable from the next physical AI Chat trace.
            #if DEBUG
            if request.surface == .g2Replies || request.surface == .personalChat {
                DiagnosticTrace.log(
                    "PERSONAL_AI_MEMORY_RETRIEVAL",
                    "surface=\(request.surface.rawValue) candidateCount=\(liveRecords.filter { $0.isRetrievable(now: request.now) }.count) "
                        + "storeRecordCount=\(liveRecords.count) "
                        + "semanticScorer=\(activeSemantic?.scorer.modelIdentifier ?? "none") "
                        + "semanticAttempted=\(semanticContext != nil ? "yes" : "no") "
                        + "selectedCount=\(scored.count) semanticAdded=\(semanticAdded.count) "
                        + "selectedCategories=\(scored.map { $0.record.category.rawValue }) "
                        + "selectedHashes=\(scored.map { DiagnosticTrace.safeHash($0.record.canonicalContent) })"
                )
            }
            #endif

            // Mark retrieved records as used (recency signal for next time).
            let usedIDs = Set(scored.map { $0.record.id })
            let touched = liveRecords.filter { usedIDs.contains($0.id) }.map { rec -> MemoryRecord in
                var r = rec
                r.lastUsedAt = request.now
                return r
            }
            if !touched.isEmpty { await store.upsert(touched) }
        }

        let retrieved = scored.map { $0.record }
        let projects = retrieved.filter { $0.category == .projects }
        let people = retrieved.filter { $0.category == .people }
        // The current conversation's own statements are left out only while
        // they are still in the recent history sent alongside — AI Chat
        // reopens one persistent conversation, so a statement that scrolled
        // out of that window is reachable through retrieval alone.
        let excerpts: [ConversationExcerpt] = scored
            .filter { $0.record.category == .conversationArchive && !Self.isVisibleInRecentHistory($0.record, request: request) }
            .prefix(3)
            .map { ConversationExcerpt(
                conversationID: $0.record.sourceConversationIDs.first ?? UUID(),
                timestamp: $0.record.createdAt,
                text: $0.record.canonicalContent,
                relevance: $0.score
            ) }
        // On a profile question, the retrieved `.profile` facts are the
        // answer — pull them out so the renderer shows them as known facts,
        // not buried in "may be relevant" prose. Retrieval has already
        // enforced active / non-deleted / correct-owner / in-scope / not
        // expired, and `disabled` suppresses retrieval entirely.
        let knownProfileFacts = (profileLookup || askedMeasurement != nil || askedFamily != nil) ? retrieved.filter { $0.category == .profile } : []
        let knownProfileIDs = Set(knownProfileFacts.map(\.id))
        let otherMemories = retrieved.filter {
            ![.projects, .people, .conversationArchive].contains($0.category) && !knownProfileIDs.contains($0.id)
        }

        // 4c. Unmatched recent notes (explicit Personal AI questions only).
        //     Lexical retrieval can't connect a reworded question to a note
        //     sharing none of its words ("Яку базу даних ми обрали?" ↔
        //     "…вирішили використовувати PostgreSQL…"), and no semantic
        //     model ships. The same answer `MemoryRetriever`'s bounded
        //     `.g2Replies` fallback gives: hand a capable model a few
        //     candidates and let it judge relevance — here only when
        //     NOTHING matched, labelled as unmatched, never in
        //     `relevantMemories` (so no tier states them as facts and the
        //     turn doesn't count as personalized).
        // F2 fires when nothing lexically matched THE QUESTION ITSELF — a
        // record admitted only by continuity with earlier turns doesn't
        // answer it, and used to block this fallback ("Якого я зросту?"
        // after talking about work got only the work note). F3 never
        // suppresses it. A note already shown is not repeated.
        let semanticIDs = Set(semanticAdded.map(\.record.id))
        let retrievedIDs = Set(retrieved.map(\.id))
        let questionMatchedMemory = scored.contains { $0.matchesCurrentMessage }
        let unmatchedNotes: [MemoryRecord] = (request.offersUnmatchedRecentNotes && !disabled && !conversationExcluded && !questionMatchedMemory)
            ? liveRecords
                .filter { $0.isRetrievable(now: request.now) && $0.scope.appliesTo(surface: request.surface) && $0.category != .rules }
                .filter { !semanticIDs.contains($0.id) && !retrievedIDs.contains($0.id) }
                .sorted { $0.updatedAt > $1.updatedAt }
                .prefix(Self.unmatchedRecentNoteBound)
                .map { $0 }
            : []

        // 5. Style.
        let profile = await store.styleProfile()
        let styleInstructions = disabled ? "" : Self.renderStyle(profile)

        // 6. Render.
        let rendered = PersonalAIContextRenderer.render(.init(
            currentInstruction: currentInstruction,
            rules: rules,
            knownProfileFacts: knownProfileFacts,
            projects: projects,
            people: people,
            otherMemories: otherMemories,
            excerpts: excerpts,
            unmatchedNotes: unmatchedNotes,
            semanticMatches: semanticAdded.map(\.record),
            styleInstructions: styleInstructions,
            tokenBudget: request.tokenBudget,
            memoryDisabled: disabled
        ))

        var trace = rendered.trace
        trace.insert("retrieved=\(retrieved.count)/\(liveRecords.filter { $0.isRetrievable(now: request.now) }.count)", at: 0)
        if !semanticAdded.isEmpty { trace.insert("semantic=\(semanticAdded.count)", at: 1) }
        trace.append("surface=\(request.surface.rawValue)")
        // Whether E5 could run at all (a real scorer + index wired) — tells
        // "E5 found nothing" apart from "E5 is not active on this build".
        trace.append("semanticLayer=\(activeSemantic != nil ? "active" : "inactive")")
        if conversationExcluded { trace.append("conversationExcluded") }
        if !toArchive.isEmpty { trace.append("archivedExpired=\(toArchive.count)") }

        return PersonalAIContext(
            activeRules: rules,
            relevantMemories: retrieved + semanticAdded.map(\.record),
            relevantProjects: projects,
            relevantPeople: people,
            historicalExcerpts: excerpts,
            styleInstructions: styleInstructions,
            systemPromptText: rendered.text,
            memoryDisabled: disabled,
            buildTrace: trace,
            unmatchedNoteCount: unmatchedNotes.count,
            semanticMatches: semanticAdded.map(\.record)
        )
    }

    // MARK: - Helpers

    /// Time the whole semantic pre-step is allowed before the builder gives
    /// up and returns purely-lexical results. Independent of (and much
    /// tighter than) the Phase 3 G2 enrichment timeout — this one protects
    /// the Personal AI Chat path too, where nothing else bounds the wait.
    private static let semanticBudget: Duration = .seconds(2)

    /// Embeds the query and loads candidate vectors so `MemoryRetriever` can
    /// fold in a cross-lingual score. Opportunistically re-embeds up to a
    /// bounded number of stale candidates and prunes vectors for records
    /// that are gone — the "lazy re-embed on retrieval touch" from the plan,
    /// entirely on the read path. Returns `nil` (⇒ lexical-only) whenever the
    /// semantic layer is absent, inert, times out, or anything throws.
    private static func semanticContext(
        for userMessage: String,
        candidates: [MemoryRecord],
        using active: (scorer: any SemanticMemoryScoring, index: EmbeddingVectorIndex)?
    ) async -> MemoryRetriever.SemanticContext? {
        guard let (scorer, index) = active, !candidates.isEmpty else { return nil }

        let work: @Sendable () async -> MemoryRetriever.SemanticContext? = {
            // Keep the index tidy; retrieval already filters non-retrievable
            // records, so this is housekeeping only.
            await index.pruneMissing(keeping: Set(candidates.map(\.id)))
            await index.refreshStale(among: candidates, using: scorer, limit: 32)

            guard let queryVector = try? await scorer.embed([userMessage]).first, !queryVector.isEmpty else { return nil }
            let recordVectors = await index.vectors(for: candidates.map(\.id))
            guard !recordVectors.isEmpty else { return nil }
            return MemoryRetriever.SemanticContext(queryVector: queryVector, recordVectors: recordVectors)
        }

        enum Outcome: Sendable { case finished(MemoryRetriever.SemanticContext?), budgetExceeded }
        let started = ContinuousClock.now
        let outcome = await withTaskGroup(of: Outcome.self) { group in
            group.addTask { .finished(await work()) }
            group.addTask { try? await Task.sleep(for: semanticBudget); return .budgetExceeded }
            let first = await group.next() ?? .budgetExceeded   // whichever finishes first
            group.cancelAll()
            return first
        }
        switch outcome {
        case .finished(let context):
            return context
        case .budgetExceeded:
            // This turn falls back to lexical + F2 retrieval only (no
            // cross-lingual rescue). Typical cause: the model was still
            // loading or a large stale backlog was being embedded.
            let elapsed = ContinuousClock.now - started
            let ms = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
            let budgetMs = semanticBudget.components.seconds * 1000
            DiagnosticTrace.log("SEMANTIC_BUDGET_EXCEEDED", "budgetMs=\(budgetMs) elapsedMs=\(ms) candidates=\(candidates.count) model=\(scorer.modelIdentifier) fallback=lexical")
            AppLogger.personalAI.notice("SEMANTIC_BUDGET_EXCEEDED budgetMs=\(budgetMs, privacy: .public) elapsedMs=\(ms, privacy: .public) candidates=\(candidates.count, privacy: .public) fallback=lexical")
            return nil
        }
    }

    static func currentInstruction(in message: String, interpreter: CommandInterpreter) -> String? {
        for command in interpreter.interpret(message) {
            switch command {
            case .addRule(let text, _): return text
            case .setStyle(let directive): return HeuristicMemoryExtractor.canonicalize(directive)
            default: continue
            }
        }
        return nil
    }

    static func isArchivedQuestion(_ record: MemoryRecord) -> Bool {
        guard record.category == .conversationArchive else { return false }
        let text = record.canonicalContent.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasSuffix("?") || PersonalQuestionShape.opensWithQuestionWord(text)
    }

    /// A conversation-archive record from THIS conversation whose text is
    /// still among `request.recentConversation` — the model already sees it
    /// there, so repeating it as an "earlier conversation" adds nothing.
    static func isVisibleInRecentHistory(_ record: MemoryRecord, request: PersonalAIContextRequest) -> Bool {
        guard let conversationID = request.conversationID,
              record.sourceConversationIDs.first == conversationID
        else { return false }
        return request.recentConversation.contains { $0.contains(record.canonicalContent) }
    }

    static func renderStyle(_ p: PersonalAIStyleProfile) -> String {
        guard p.hasSignal else { return "" }
        var parts: [String] = []
        if let lang = p.preferredLanguage {
            parts.append("reply in \(Self.languageName(lang))")
        }
        switch p.responseLength {
        case .short: parts.append("keep it short")
        case .long: parts.append("be thorough")
        case .medium, .unspecified: break
        }
        if let d = p.directness, StyleDimensionMeta.isTrusted(p.evidence["directness"]) {
            parts.append(d >= 0.6 ? "be direct" : "be gentle")
        }
        if let f = p.formality, StyleDimensionMeta.isTrusted(p.evidence["formality"]) {
            parts.append(f >= 0.6 ? "keep it professional" : "keep it casual")
        }
        if let t = p.technicalDepth, t >= 0.6 { parts.append("go technical when useful") }
        if let pr = p.proactiveness, pr >= 0.6 { parts.append("suggest concrete next steps") }
        switch p.formatting {
        case .bullets: parts.append("use bullet points")
        case .prose: parts.append("write in prose, not lists")
        case .unspecified: break
        }
        if !p.phrasesToAvoid.isEmpty {
            parts.append("never use: " + p.phrasesToAvoid.map { "\"\($0)\"" }.joined(separator: ", "))
        }
        if !p.preferredVocabulary.isEmpty {
            parts.append("prefer the terms: " + p.preferredVocabulary.joined(separator: ", "))
        }
        return parts.isEmpty ? "" : parts.joined(separator: "; ") + "."
    }

    static func languageName(_ code: String) -> String {
        Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code
    }
}

private extension StyleDimensionMeta {
    static func isTrusted(_ meta: StyleDimensionMeta?) -> Bool {
        guard let meta else { return false }
        return meta.isTrusted
    }
}
