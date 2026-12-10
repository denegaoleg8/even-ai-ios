import Foundation

/// Converts one `ConversationTurn` into the ordered pages G2 should show
/// — pure, deterministic, and reuses `GlassesTextPaginator` (below, in
/// `MentraGlassesTransport.swift`) for the same character-budget rules
/// already applied to everything else G2 displays, rather than inventing
/// a second set of size constants. This is the sole reason it lives in
/// `Infrastructure/Glasses` rather than `Core/Domain`: it depends on
/// `GlassesTextPaginator`, and the Dependency Rule (`ARCHITECTURE.md`)
/// only allows that dependency direction, not the reverse.
///
/// ## The "translation disappears when replies arrive" bug this fixes
///
/// The previous design produced TWO DIFFERENT page sets for one turn: a
/// translation-only set for the first display call, and a completely
/// separate `replyLeadingPages(for:)` set (replies first, translation
/// pages after) for the automatic "replies just finished" update. Because
/// `MentraGlassesTransport.displayPages(_:)` always resets to page 1 of
/// whatever set it's given, going from "page 1 = translation" to "page 1 =
/// reply 1" meant the translation the user was just reading visibly
/// vanished, replaced by reply content — exactly the physical symptom
/// reported ("translated text appears first, then it disappears,
/// suggested replies replace it").
///
/// The fix: there is now only ONE page format per turn, produced by this
/// one function, used for BOTH the initial translation-only display call
/// and the later "replies arrived" update call. Every page carries the
/// SAME header — the original spoken phrase and its Ukrainian translation
/// — with a reply (if any) shown below it. Before any replies exist, the
/// header is the only page. Once replies arrive, calling this function
/// again for the same turn produces one page per reply, each still
/// carrying the identical header — so redisplaying never removes the
/// translation, it only adds a reply section beneath it. Swiping (see
/// `MentraGlassesTransport`'s touch-event handling, unchanged) still just
/// moves through whatever page set is currently active — which now means
/// "moves between replies," never "moves away from the translation,"
/// since the translation is baked into every page.
enum GlassesPresentationLayer {
    /// `[]` for a turn with no translation (Ukrainian speech, or a turn
    /// whose translation is empty/whitespace-only) — no page at all,
    /// matching the product rule that G2 only ever shows a genuinely
    /// translated foreign-language turn.
    ///
    /// With no replies yet (or once generation finishes with nothing
    /// usable), the result is the single-page (or, for a very long
    /// phrase/translation, multi-page) header alone — "Source +
    /// translation, no reply section yet" is an explicitly allowed
    /// display state (see this type's doc comment and
    /// `AIConversationEngine`'s turn/display state model), not a
    /// placeholder needing special-casing here.
    ///
    /// ## Glanceable Conversation-mode reply layout
    ///
    /// Physical G2 testing of remote Personal AI replies found full-sentence
    /// suggestions spilling across several swipe pages — you had to page
    /// through to read one suggestion. Conversation mode is a glanceable
    /// surface, so with replies present this now produces:
    ///
    /// - **one PRIMARY page** carrying up to **2** suggestions as short,
    ///   numbered *source-language* lines under the translation header
    ///   (the full `original + UA:` header when it fits the page budget,
    ///   else a compact `UA: <translation>` line so the two replies still
    ///   fit un-paginated) — this is what auto-displays, and both primary
    ///   suggestions are readable without a swipe;
    /// - **one MEANINGS page** after it (swipe-away) pairing each of those
    ///   replies with its Ukrainian gloss, for a quick meaning check;
    /// - a **legacy fallback** to the old one-bilingual-reply-per-page
    ///   layout only when even the compact header plus two short replies
    ///   cannot fit (a very long translation) — still never truncating.
    ///
    /// The `.prefix(2)` cap here is the final display choke point: however
    /// many replies a generator produced, Conversation mode shows two.
    /// Reply text is expected to already be glasses-sized
    /// (`GlassesTextPaginator.suggestedReplyCharacterBudget`, enforced by
    /// the reply prompt and `PersonalAIModelReplyGenerator`); an
    /// over-budget reply that slips through is not silently trimmed — it
    /// falls to the paginating legacy path.
    ///
    /// With no replies, the result is the single-page (or, for a very long
    /// phrase/translation, multi-page) header alone — unchanged.
    static func pages(
        for turn: ConversationTurn,
        maxCharactersPerPage: Int = GlassesTextPaginator.defaultMaxCharactersPerPage
    ) -> [String] {
        #if DEBUG
        // Physical G2 trace — fires unconditionally on every call, so
        // "this line never appears for turnID=X" is itself diagnostic
        // (the turn never reached presentation at all).
        DiagnosticTrace.log("G2_PRESENTATION", "directAnswer=\(turn.suggestedReplies.contains(where: \.isDirectAnswer)) turnID=\(turn.id) hasTranslation=\(!(turn.ukrainianTranslation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)")
        #endif
        // **Physical-retest forensic fix.** A direct Personal AI answer
        // (`SuggestedReply.isDirectAnswer`) is self-contained — it already
        // carries its own source text AND Ukrainian gloss, produced by
        // `directAnswerReplies` independently of whatever this turn's own
        // `ukrainianTranslation` is. It must not be gated on that field:
        // `ConversationTurn.liveConversationTurn` structurally forces
        // `ukrainianTranslation` to `nil` whenever `detectedLanguage` is
        // Ukrainian (by design — there is nothing to translate), and a
        // mis-detected source language can just as easily leave it empty
        // or wrong. Before this fix, EITHER case meant the guard below
        // discarded a correctly-computed direct answer wholesale — proven
        // by `PersonalAIG2ReplyEnrichmentCompositionTests
        // .productionCompositionUkrainianDirectQuestion`, which failed
        // against the pre-fix code with `pages == []` despite the reply
        // itself being generated correctly. This is very likely the actual
        // mechanism behind "the personalized answer never appears on G2" —
        // the OLD reply from a prior turn simply never gets replaced.
        //
        // Scoped to turns WITHOUT a translation (an Ask Personal AI turn
        // never has one; a misdetected one may not). A translated turn
        // keeps its normal layout — the conversation header (what was said
        // + its translation) stays, and the direct answer is labelled
        // "Personal AI:" inside the reply block below.
        if !hasTranslation(turn),
           let direct = turn.suggestedReplies.first(where: \.isDirectAnswer),
           !direct.originalLanguageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let block = "Personal AI:\n\(direct.originalLanguageText)\nUA: \(direct.ukrainianText)"
            #if DEBUG
            DiagnosticTrace.log("G2_DIRECT_ANSWER", "presented=true turnID=\(turn.id) path=translationIndependent")
            #endif
            guard block.count > maxCharactersPerPage else { return [block] }
            return GlassesTextPaginator.pages(for: block, maxCharactersPerPage: maxCharactersPerPage, overlapWordCount: 0)
        }

        guard let translation = turn.ukrainianTranslation?.trimmingCharacters(in: .whitespacesAndNewlines),
              !translation.isEmpty
        else {
            #if DEBUG
            if turn.suggestedReplies.contains(where: \.isDirectAnswer) {
                DiagnosticTrace.log("G2_DIRECT_ANSWER", "presented=false turnID=\(turn.id) reason=emptyDirectAnswerText")
            }
            #endif
            return []
        }

        let header = conversationHeader(originalText: turn.originalText, translation: translation)
        let validReplies = Array(
            turn.suggestedReplies
                .sorted { $0.ordering < $1.ordering }
                .filter { !$0.originalLanguageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .prefix(2)
        )

        guard !validReplies.isEmpty else {
            #if DEBUG
            if turn.suggestedReplies.contains(where: \.isDirectAnswer) {
                // A direct answer was produced for this turn but did not
                // survive into `validReplies` (e.g. trimmed as empty, or
                // this turn has no translation yet so `pages(for:)` never
                // even reaches this far in a normal call — see the guard at
                // the top of this function). Physical-retest forensic
                // diagnostic (Part D).
                DiagnosticTrace.log("G2_DIRECT_ANSWER", "presented=false turnID=\(turn.id) reason=filteredBeforeDisplay")
            }
            #endif
            return GlassesTextPaginator.pages(for: header, maxCharactersPerPage: maxCharactersPerPage)
        }
        #if DEBUG
        if let direct = validReplies.first(where: \.isDirectAnswer) {
            DiagnosticTrace.log("G2_DIRECT_ANSWER", "presented=true turnID=\(turn.id) isDirectAnswer=\(direct.isDirectAnswer)")
        }
        #endif

        // A single reply: one bilingual page, header + reply, no numbering
        // — same shape as before minus the "Reply 1:" label. A direct
        // Personal AI answer ("Як мене звати?" → "Тебе звати Олег.") is
        // always exactly one reply (see `directAnswerReplies`) and lands
        // here naturally; it gets its own label so it never reads as a
        // thing to say to the other person.
        if validReplies.count == 1, let only = validReplies.first {
            let block = only.isDirectAnswer
                ? "Personal AI:\n\(only.originalLanguageText)\nUA: \(only.ukrainianText)"
                : "\(only.originalLanguageText)\nUA: \(only.ukrainianText)"
            let combined = header + "\n\n" + block
            guard combined.count > maxCharactersPerPage else { return [combined] }
            return GlassesTextPaginator.pages(for: combined, maxCharactersPerPage: maxCharactersPerPage, overlapWordCount: 0)
        }

        // Two replies. PAGE 0 stays clean and glanceable — the translation
        // header plus two numbered *source-language* suggestions, nothing
        // else (physical testing validated this; it must not regress to a
        // busier layout). The Ukrainian glosses are the immediately-
        // following page. Falls back to the legacy one-bilingual-reply-per-
        // page layout only when even a compact `UA:` header plus two short
        // source lines cannot fit (a very long translation).
        let compactHeader = "UA: \(translation)"
        let numberedSource = validReplies.enumerated()
            .map { "\($0.offset + 1). \($0.element.originalLanguageText)" }
            .joined(separator: "\n")

        let primary: String
        if "\(header)\n\n\(numberedSource)".count <= maxCharactersPerPage {
            primary = "\(header)\n\n\(numberedSource)"
        } else if "\(compactHeader)\n\n\(numberedSource)".count <= maxCharactersPerPage {
            primary = "\(compactHeader)\n\n\(numberedSource)"
        } else {
            return legacyReplyPages(header: header, validReplies: validReplies, maxCharactersPerPage: maxCharactersPerPage)
        }

        // The glosses page — the immediately-following swipe page. A clear
        // "Translations" heading plus the SAME numbering as page 0, so it
        // reads unmistakably as "the same two replies, now with Ukrainian".
        let meanings = "Translations\n\n" + validReplies.enumerated()
            .map { "\($0.offset + 1). \($0.element.originalLanguageText)\nUA: \($0.element.ukrainianText)" }
            .joined(separator: "\n\n")
        let meaningsPages = meanings.count <= maxCharactersPerPage
            ? [meanings]
            : GlassesTextPaginator.pages(for: meanings, maxCharactersPerPage: maxCharactersPerPage, overlapWordCount: 0)

        return [primary] + meaningsPages
    }

    /// How many pages of `pages(for:)` / `meetingPages(for:)` output are
    /// "reply region" — i.e. NOT the trailing history look-back page that
    /// `conversationPages`/`meetingConversationPages` append. Page indices
    /// below this are a reply/gloss page for the live turn (`.followLive`
    /// / `.browsingReplies`); at or above it is history. Needed because the
    /// glanceable layout no longer emits exactly one page per reply, so the
    /// engine can't use `turn.suggestedReplies.count` as the boundary.
    static func replyRegionPageCount(
        for turn: ConversationTurn,
        meeting: Bool,
        maxCharactersPerPage: Int = GlassesTextPaginator.defaultMaxCharactersPerPage
    ) -> Int {
        (meeting
            ? meetingPages(for: turn, maxCharactersPerPage: maxCharactersPerPage)
            : pages(for: turn, maxCharactersPerPage: maxCharactersPerPage)
        ).count
    }

    /// The pre-glanceable-layout reply rendering — one page per reply,
    /// each `header + reply (source + Ukrainian)`, paginated on overflow
    /// rather than truncated. Retained only as the fallback for a turn
    /// whose translation is too long for the compact 2-up primary page.
    private static func legacyReplyPages(header: String, validReplies: [SuggestedReply], maxCharactersPerPage: Int) -> [String] {
        validReplies.flatMap { reply -> [String] in
            let combined = header + "\n\n" + "\(reply.originalLanguageText)\nUA: \(reply.ukrainianText)"
            guard combined.count > maxCharactersPerPage else { return [combined] }
            return GlassesTextPaginator.pages(for: combined, maxCharactersPerPage: maxCharactersPerPage, overlapWordCount: 0)
        }
    }

    /// The G2 conversation timeline (major redesign pass, Conversation
    /// Mode) — `pages(for:)`'s output (current turn + its replies, page
    /// 0 always "live"), with ONE bounded page of look-back context
    /// appended at the very end if `previousTurn` has a translation.
    /// Deliberately just one prior turn, not an arbitrary-depth scroll:
    /// G2 is a fixed 576×288 canvas with no native scroll surface — the
    /// product's own instruction is "render a WINDOW of it," not attempt
    /// infinite history on-device. Appended AFTER replies (not before),
    /// so "page 0 = live" stays a simple, unconditional invariant
    /// `AIConversationEngine`'s follow-live tracking depends on
    /// (`GlassesNavigationEvent.pageChanged(index: 0)` always means "back
    /// on the live turn," regardless of how many reply pages exist for
    /// it) — swiping past all replies is what reaches history context,
    /// mirroring Even's own "Teleprompt" reference UX (auto-forward
    /// content, manual swipe for anything else).
    static func conversationPages(
        for currentTurn: ConversationTurn,
        previousTurn: ConversationTurn?,
        maxCharactersPerPage: Int = GlassesTextPaginator.defaultMaxCharactersPerPage
    ) -> [String] {
        var result = pages(for: currentTurn, maxCharactersPerPage: maxCharactersPerPage)
        guard !result.isEmpty else { return result } // no translation yet — no page at all, same as pages(for:)
        if let previousTurn, let contextPage = historyViewportPage(for: previousTurn, maxCharactersPerPage: maxCharactersPerPage) {
            result.append(contextPage)
        }
        return result
    }

    /// Meeting Mode's variant of `pages(for:)` — restores "replies must
    /// ALSO exist" for Meeting Mode without violating its own priority
    /// order ("live speech > translation/history > replies"): unlike
    /// `pages(for:)`, where a reply is merged directly onto page 0 (so it
    /// becomes what's immediately, automatically shown), here page 0 is
    /// ALWAYS the plain header alone — identical to what was already on
    /// screen before replies existed — with reply pages appended
    /// AFTERWARD as additional, swipeable content. Since
    /// `GlassesTransport.displayPages(_:)` resets to page 0 of whatever
    /// set it's given, redisplaying this set never changes what's
    /// actively shown; it only makes the replies newly REACHABLE by
    /// swiping past the header, exactly the "show compact suggested
    /// replies without replacing conversation history" requirement.
    /// `[]` under the same "no translation yet" condition as `pages(for:)`.
    ///
    /// Meeting keeps up to **3** replies (professional options / follow-up
    /// questions worth having a choice of), each on its own swipe page — but
    /// those pages now carry only the compact `UA: <translation>` line, not
    /// the full `original + UA:` header, so a short professional reply is
    /// glanceable on one page instead of paginating. Page 0 is still the
    /// full, unchanged header. Reply brevity is enforced upstream by the
    /// Meeting reply prompt / `PersonalAIModelReplyGenerator`; an
    /// over-budget reply that slips through paginates rather than truncates.
    static func meetingPages(
        for turn: ConversationTurn,
        maxCharactersPerPage: Int = GlassesTextPaginator.defaultMaxCharactersPerPage
    ) -> [String] {
        // Same translation-independence fix as `pages(for:)` above — see
        // its doc comment for the proven mechanism this addresses — and the
        // same scope: only for a turn without a translation.
        if !hasTranslation(turn),
           let direct = turn.suggestedReplies.first(where: \.isDirectAnswer),
           !direct.originalLanguageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let block = "Personal AI:\n\(direct.originalLanguageText)\nUA: \(direct.ukrainianText)"
            guard block.count > maxCharactersPerPage else { return [block] }
            return GlassesTextPaginator.pages(for: block, maxCharactersPerPage: maxCharactersPerPage, overlapWordCount: 0)
        }

        guard let translation = turn.ukrainianTranslation?.trimmingCharacters(in: .whitespacesAndNewlines),
              !translation.isEmpty
        else {
            return []
        }
        let header = conversationHeader(originalText: turn.originalText, translation: translation)
        let headerPages = GlassesTextPaginator.pages(for: header, maxCharactersPerPage: maxCharactersPerPage)
        let validReplies = validSortedReplies(for: turn)
        guard !validReplies.isEmpty else { return headerPages }
        let replyPages = self.replyPages(translation: translation, validReplies: validReplies, maxCharactersPerPage: maxCharactersPerPage)
        return headerPages + replyPages
    }

    /// Meeting Mode's counterpart to `conversationPages(for:previousTurn:)`
    /// — `meetingPages(for:)`'s output (header page(s) first, unchanged by
    /// replies existing; then reply pages, if any) with the same one
    /// bounded page of look-back context appended at the end.
    static func meetingConversationPages(
        for currentTurn: ConversationTurn,
        previousTurn: ConversationTurn?,
        maxCharactersPerPage: Int = GlassesTextPaginator.defaultMaxCharactersPerPage
    ) -> [String] {
        var result = meetingPages(for: currentTurn, maxCharactersPerPage: maxCharactersPerPage)
        guard !result.isEmpty else { return result }
        if let previousTurn, let contextPage = historyViewportPage(for: previousTurn, maxCharactersPerPage: maxCharactersPerPage) {
            result.append(contextPage)
        }
        return result
    }

    /// Meeting Mode's reply set: at most 3, sorted by `ordering`, empty
    /// dropped BEFORE the cap so an empty reply never costs a slot.
    private static func validSortedReplies(for turn: ConversationTurn) -> [SuggestedReply] {
        Array(
            turn.suggestedReplies
                .sorted { $0.ordering < $1.ordering }
                .filter { !$0.originalLanguageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .prefix(3)
        )
    }

    /// Whether the turn carries a non-empty Ukrainian translation — the
    /// condition every translated layout below already guards on.
    private static func hasTranslation(_ turn: ConversationTurn) -> Bool {
        !(turn.ukrainianTranslation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Meeting Mode: one swipe page per reply, each carrying the compact
    /// `UA: <translation>` line (translation stays visible on every page —
    /// same invariant as before) plus the reply's source text and gloss.
    /// Paginates on overflow rather than truncating.
    private static func replyPages(translation: String, validReplies: [SuggestedReply], maxCharactersPerPage: Int) -> [String] {
        let compactHeader = "UA: \(translation)"
        return validReplies.flatMap { reply -> [String] in
            let replyBlock = reply.isDirectAnswer
                ? "Personal AI:\n\(reply.originalLanguageText)\nUA: \(reply.ukrainianText)"
                : "\(reply.originalLanguageText)\nUA: \(reply.ukrainianText)"
            let combined = compactHeader + "\n\n" + replyBlock
            guard combined.count > maxCharactersPerPage else { return [combined] }
            return GlassesTextPaginator.pages(for: combined, maxCharactersPerPage: maxCharactersPerPage, overlapWordCount: 0)
        }
    }

    /// A single dedicated page for one turn's history-viewport content —
    /// used both by `conversationPages(for:previousTurn:)` (to append the
    /// live turn's trailing look-back page) AND, on demand, directly by
    /// `AIConversationEngine.renderHistoryViewport(anchorTurnID:)` when
    /// `.browsingHistory` is entered/re-entered — so history always
    /// renders identically regardless of which of those two call sites
    /// produced it. `nil` if `turn` has no usable translation (Ukrainian
    /// speech, a failed/removed turn — shouldn't happen since only
    /// committed, translated turns ever reach `agentContextStore`, but
    /// defensive regardless).
    static func historyViewportPage(for turn: ConversationTurn, maxCharactersPerPage: Int = GlassesTextPaginator.defaultMaxCharactersPerPage) -> String? {
        guard let translation = turn.ukrainianTranslation?.trimmingCharacters(in: .whitespacesAndNewlines),
              !translation.isEmpty
        else {
            return nil
        }
        let page = "Previous:\n" + conversationHeader(originalText: turn.originalText, translation: translation)
        guard page.count > maxCharactersPerPage else { return page }
        // Rare overflow — degrade to a hard truncation rather than
        // multi-page-splitting a page whose whole point is being ONE
        // compact look-back summary; unlike the live turn's own header,
        // this isn't the primary content, so losing its tail to fit one
        // page is an acceptable, rare degradation.
        return String(page.prefix(maxCharactersPerPage))
    }

    /// A single, unpaginated page for a still-in-progress (partial) or
    /// just-finalized utterance being streamed to G2 in place — major
    /// performance pass ("translation should begin appearing as close to
    /// real time as technically possible"). Deliberately NOT run through
    /// `GlassesTextPaginator`/multi-page splitting: a streaming update
    /// has no reply section to swipe to yet, so there is nothing for
    /// pagination to serve, and a growing partial changing every ~150ms
    /// isn't a stable enough target for a swipeable multi-page layout
    /// anyway — this always sends exactly one page.
    ///
    /// `translation == nil` (no language known yet for this utterance, or
    /// the debounced translate call hasn't resolved yet) renders `source`
    /// alone — the same "Source, no translation section yet" allowance
    /// `pages(for:)` already makes for "no replies yet," extended one
    /// level earlier in the turn's lifecycle.
    static func streamingPage(source: String, translation: String?) -> String {
        let trimmedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let translation = translation?.trimmingCharacters(in: .whitespacesAndNewlines), !translation.isEmpty else {
            return trimmedSource
        }
        return conversationHeader(originalText: trimmedSource, translation: translation)
    }

    /// The persistent header shown on every page for a turn: the original
    /// spoken phrase, then its Ukrainian translation — see this type's
    /// doc comment for why this is now baked into every page rather than
    /// living on a page of its own.
    private static func conversationHeader(originalText: String, translation: String) -> String {
        "\(originalText)\n\nUA: \(translation)"
    }
}
