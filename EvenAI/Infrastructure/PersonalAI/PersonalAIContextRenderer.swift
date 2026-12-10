import Foundation

/// Turns the structured pieces the context builder assembled into the
/// compact, token-budgeted block a model provider consumes. Sections are
/// emitted in `PersonalAIPriority` order and trimmed lowest-priority-first
/// to fit the budget, so "current instruction > active rule > retrieved
/// memory > learned style > default" is enforced structurally, not by hope.
enum PersonalAIContextRenderer {

    struct Input {
        var currentInstruction: String?      // command detected in this very message
        var rules: [Rule]
        /// Retrieved `.profile` / identity facts that directly answer *this*
        /// turn's question ("what is my name?"). Rendered as **known user
        /// facts**, unhedged, high-priority — never as "may be relevant"
        /// prose. Only populated when the builder judged this a profile
        /// question; empty otherwise.
        var knownProfileFacts: [MemoryRecord] = []
        var projects: [MemoryRecord]
        var people: [MemoryRecord]
        var otherMemories: [MemoryRecord]
        var excerpts: [ConversationExcerpt]
        /// Recent notes offered when nothing matched — see
        /// `PersonalAIContextRequest.offersUnmatchedRecentNotes`.
        var unmatchedNotes: [MemoryRecord] = []
        /// F3 semantic additions — rendered in their own, labelled section.
        var semanticMatches: [MemoryRecord] = []
        var styleInstructions: String
        var tokenBudget: Int
        var memoryDisabled: Bool
    }

    static func render(_ input: Input) -> (text: String, trace: [String]) {
        var trace: [String] = []
        var sections: [(priority: Int, text: String)] = []

        // The current-message instruction and the user's standing rules are
        // explicit instructions, not "memory about the user" — they are
        // rendered even when recall is turned off. Only retrieved
        // memories / style / archive excerpts are suppressed by
        // `memoryDisabled`.
        if input.memoryDisabled {
            trace.append("memoryDisabled")
        }

        if let instruction = input.currentInstruction, !instruction.isEmpty {
            sections.append((0, "The user just gave you this instruction — follow it for this reply, above any stored preference:\n• \(instruction)"))
        }

        if !input.rules.isEmpty {
            let lines = input.rules.prefix(12).map { "• \($0.text)" }.joined(separator: "\n")
            sections.append((1, "Standing instructions from the user (always follow):\n\(lines)"))
            trace.append("rules=\(input.rules.count)")
        }

        // Known profile / identity facts that answer this very question.
        // Rendered as fact, not "may be relevant" prose, and placed high so a
        // small on-device model answers directly instead of greeting.
        //
        // Each bullet is stored in first person, exactly as the user said it
        // ("my name is Oleg" — see `HeuristicMemoryExtractor.canonicalize`,
        // which never rewrites grammatical person). A bare "• my name is
        // Oleg" bullet under a header sentence relies entirely on that one
        // header for correct attribution — physical testing showed a small
        // on-device model does not reliably honour it and echoes the
        // bullet's own first-person phrasing back as its own claim (the
        // "My name is Oleg" regression). Quoting each bullet as something
        // the user said is unambiguous per-line, with no per-language
        // grammar rewriting needed, and generalizes to every memory
        // category — never hard-coded to a name or to one language.
        if !input.memoryDisabled, !input.knownProfileFacts.isEmpty {
            let lines = input.knownProfileFacts.prefix(4)
                .map { "• The user has said: \u{201C}\($0.canonicalContent)\u{201D}" }
                .joined(separator: "\n")
            sections.append((1, "Known facts about the user — the user is asking about themselves; answer directly and plainly from these (never restate a bullet in the first person, as if it were your own — it describes the USER, e.g. \"my name is Oleg\" means the user's name is Oleg, not yours):\n\(lines)"))
            trace.append("knownProfile=\(input.knownProfileFacts.count)")
        }

        if input.memoryDisabled {
            sections.append((2, "Personal memory is turned off — do not rely on stored facts about the user; answer from this conversation and the instructions above only."))
        }

        if !input.memoryDisabled, !input.projects.isEmpty {
            let lines = input.projects.prefix(4).map { "• \($0.canonicalContent)" }.joined(separator: "\n")
            sections.append((2, "Relevant project context:\n\(lines)"))
            trace.append("projects=\(input.projects.count)")
        }

        if !input.memoryDisabled, !input.people.isEmpty {
            let lines = input.people.prefix(4).map { "• \($0.canonicalContent)" }.joined(separator: "\n")
            sections.append((2, "Relevant people:\n\(lines)"))
            trace.append("people=\(input.people.count)")
        }

        // Same first-person-attribution risk as `knownProfileFacts` above —
        // preferences/knowledge/etc. are stored in the user's own words too
        // ("I prefer dark mode"), so every bullet is quoted the same way.
        if !input.memoryDisabled, !input.otherMemories.isEmpty {
            let lines = input.otherMemories.prefix(8)
                .map { "• The user has said: \u{201C}\($0.canonicalContent)\u{201D}" }
                .joined(separator: "\n")
            sections.append((2, "Other things you know about the user that may be relevant:\n\(lines)"))
            trace.append("memories=\(input.otherMemories.count)")
        }

        if !input.memoryDisabled, !input.excerpts.isEmpty {
            let lines = input.excerpts.prefix(3)
                .map { "• (\(Self.relativeDay($0.timestamp))) the user said: \u{201C}\($0.text)\u{201D}" }
                .joined(separator: "\n")
            sections.append((2, "From earlier conversations:\n\(lines)"))
            trace.append("excerpts=\(input.excerpts.count)")
        }

        let memoryMatched = !input.knownProfileFacts.isEmpty || !input.projects.isEmpty || !input.people.isEmpty
            || !input.otherMemories.isEmpty || !input.excerpts.isEmpty
        let hasSemantic = !input.memoryDisabled && !input.semanticMatches.isEmpty
        // The builder decides when these are offered (nothing matched the
        // question itself — records carried in only by earlier turns don't
        // count), so they are shown whenever given.
        if !input.memoryDisabled, !input.unmatchedNotes.isEmpty {
            let lines = input.unmatchedNotes.prefix(6)
                .map { "• The user has said: \u{201C}\($0.canonicalContent)\u{201D}" }
                .joined(separator: "\n")
            let lead = (hasSemantic || memoryMatched) ? "" : "\(noMemoryMatchedNote) "
            sections.append((2, "\(lead)Recent notes from the user, NOT matched to this message — use one only if it genuinely answers it:\n\(lines)"))
            trace.append("unmatchedNotes=\(input.unmatchedNotes.count)")
        }

        // F3 — appended last among equal-priority sections, so under budget
        // pressure it is dropped before anything lexical retrieval or the F2
        // fallback contributed (F3 only ever adds to what was there).
        if hasSemantic {
            let lines = input.semanticMatches.prefix(3)
                .sorted { $0.updatedAt > $1.updatedAt }
                .map { "• (\(Self.relativeDay($0.updatedAt))) the user said: \u{201C}\($0.canonicalContent)\u{201D}" }
                .joined(separator: "\n")
            sections.append((2, "\(semanticMatchesLead)\n\(lines)"))
            trace.append("semanticMatches=\(input.semanticMatches.count)")
        }

        if !input.memoryDisabled, !input.styleInstructions.isEmpty {
            sections.append((3, "Response style: \(input.styleInstructions)"))
            trace.append("style")
        }

        // Budget trim — drop from the bottom (lowest priority) until it fits.
        var ordered = sections.sorted { $0.priority < $1.priority }
        func assembled() -> String { ordered.map(\.text).joined(separator: "\n\n") }
        // An empty retrieval is stated, never left implicit — otherwise
        // "you are the user's persistent Personal AI… use what you know"
        // invites a model to improvise memories it was never given.
        let emptyNote = (!input.memoryDisabled && !memoryMatched && input.unmatchedNotes.isEmpty && !hasSemantic) ? noMemoryMatchedNote : nil
        if emptyNote != nil { trace.append("noMemoryMatched") }
        let fixedTokens = antiGenericGuidanceTokens + approxTokens(memoryGroundingGuidance) + approxTokens(emptyNote ?? "")
        while approxTokens(assembled()) > max(0, input.tokenBudget - fixedTokens), ordered.count > 1 {
            let removed = ordered.removeLast()
            trace.append("dropped_for_budget(priority=\(removed.priority))")
        }

        // The anti-generic-reply guidance is appended AFTER the trim and is
        // never dropped — it is the production mechanism that keeps replies
        // from collapsing to "thanks for sharing" / "that's interesting".
        var body = ordered.map(\.text)
        if let emptyNote { body.append(emptyNote) }
        body.append(antiGenericGuidance)
        // The only memory rule a remote model receives (its instructions ARE
        // this text) — Foundation Models carries the same rule in its own
        // session instructions.
        if !input.memoryDisabled { body.append(memoryGroundingGuidance) }
        trace.append("guidance")

        let text = "You are the user's persistent Personal AI. " + body.joined(separator: "\n\n")
        trace.append("approxTokens=\(approxTokens(text))")
        return (text, trace)
    }

    static let antiGenericGuidance = "Use what you know naturally — connect the user's message to relevant context, draw implications, and ask a genuinely useful follow-up when appropriate. Do not narrate that you are using memory, and never reply with empty acknowledgements like \"thanks for sharing\" or \"that's interesting\" when you have something substantive to say. When the user asks a direct question about themselves and a known fact above answers it, state that answer plainly — do not deflect and do not ask for what you already know."

    static var antiGenericGuidanceTokens: Int { approxTokens(antiGenericGuidance) }

    static let noMemoryMatchedNote = "Nothing in the user's stored memory matched this message."

    /// F3 section header. These notes were found by meaning, not by matching
    /// words, so they may be only loosely related — and a note may describe
    /// someone else the user mentioned (a relative, a colleague).
    static let semanticMatchesLead = "Possibly related notes from the user's memory, found by meaning rather than exact words (newest first). A note may be only loosely related, or may describe someone else the user mentioned (a relative, a colleague) — use one only if it genuinely answers this message, and if two disagree the newest is correct:"

    static let memoryGroundingGuidance = "You know the user only from the text above. If it doesn't answer a question about them, say you don't have that in memory yet — never guess."

    static func approxTokens(_ s: String) -> Int { max(0, s.count / 4) }

    static func relativeDay(_ date: Date) -> String {
        let days = Int(Date().timeIntervalSince(date) / 86_400)
        switch days {
        case ..<1: return "today"
        case 1: return "yesterday"
        case 2..<7: return "\(days) days ago"
        case 7..<30: return "\(days / 7) week(s) ago"
        default: return "\(days / 30) month(s) ago"
        }
    }
}
