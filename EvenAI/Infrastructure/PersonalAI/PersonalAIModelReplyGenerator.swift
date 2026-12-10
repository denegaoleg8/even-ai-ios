import Foundation

/// **Phase 3 — G2 → Personal AI remote reasoning (DEBUG physical-test path).**
///
/// A `SuggestedReplyGenerating` that produces G2 suggested replies by asking
/// the **provider-independent** Personal AI reasoning stack to draft them —
/// the *exact same* `any PersonalAIModelProviding` router
/// (`FallbackPersonalAIModelProvider`) Personal AI Chat uses
/// (`PersonalAIContainer.live.modelProvider`). It then parses that router's
/// free-text answer into `[SuggestedReply]`.
///
/// This type names no AI vendor and holds no credential, endpoint, or vendor
/// SDK — every remote concern (transport, proxy URL, shared secret) lives
/// behind `PersonalAIModelProviding` and its conformers, exactly as it does
/// for Personal AI Chat. It is only ever constructed on the DEBUG
/// remote path, gated by `PersonalAIRemoteDevFlag.isEnabled`; a Release build
/// never builds one, and `AIConversationEngine` treats a `nil`
/// `remoteReplyGenerator` as "run the existing local path only".
///
/// ## Contract with its wrapper
///
/// It is wrapped by `PersonalAIContextEnrichingSuggestedReplyGenerator` (the
/// same decorator the local reply path already uses). By the time
/// `generateReplies` runs, that decorator has built the local Personal AI
/// context and, *when there is something to personalise with*, placed the
/// already-rendered, already-token-budgeted block in
/// `context.personalAIContext`. This type:
///
/// - **generation eligibility is independent of that block.** A rendered
///   block, when present, is still forwarded (never required) — its
///   ABSENCE (memory disabled, nothing relevant retrieved, enrichment
///   timed out, or the decorator's ordinary-turn path not attaching one at
///   all) no longer prevents an ordinary, non-personalized conversational
///   request. Personal fact grounding and remote generation eligibility are
///   two separate concerns; only the anti-fabrication instruction inside
///   `instruction(for:recentTurns:mode:)` — unconditional, present in every
///   request — governs whether a specific personal claim may appear.
/// - **transmits only that rendered block** as `systemPromptText` — never raw
///   `MemoryRecord`s, people, or projects. It is the identical field
///   `RemotePersonalAIModelProvider` already forwards for Chat.
/// - asks for 2–3 short replies, each with a Ukrainian gloss, in a strict
///   line-oriented format shaped by `Mode` (Conversation vs Meeting).
/// - parses, validates, and caps the result. Anything that does not look like
///   a short reply list — or that came back from the non-model `.heuristic`
///   tier — is rejected with a throw, and again the engine keeps the local
///   replies. `AIConversationEngine` additionally re-caps at its own choke
///   point, so G2's size/count limit does not depend on this type alone.
struct PersonalAIModelReplyGenerator: SuggestedReplyGenerating {

    enum Failure: Error, Equatable {
        /// Retained for source/binary compatibility with any external
        /// caller that still matches on it, but nothing in this type
        /// throws it anymore — an absent/empty personalization block no
        /// longer blocks generation (see this type's own doc comment on
        /// "generation eligibility").
        case noPersonalization
        /// The provider answered, but not with a parseable short-reply list.
        case unusableModelOutput
        /// Only the deterministic `.heuristic` last-resort tier answered —
        /// not a real model, so its prose is not treated as G2 replies.
        case nonModelProvider
    }

    /// How the drafting instruction is shaped. Mirrors `ConversationProfile`
    /// but declared here so this Infrastructure type never depends on the
    /// engine's enum. `.auto` is resolved to `.conversation` by the caller.
    enum Mode: Sendable { case conversation, meeting }

    private let provider: any PersonalAIModelProviding
    private let mode: @Sendable () -> Mode

    /// Hard ceilings, enforced here in addition to `AIConversationEngine`'s
    /// own final cap and the renderer's. Conversation is a glanceable
    /// surface — two primary suggestions, both visible on the G2 reply
    /// page at once — so it asks for and keeps exactly 2; Meeting keeps up
    /// to 3 swipeable professional options. A reply whose text overruns the
    /// G2 budget is treated as the model having ignored the brief and is
    /// **dropped, never truncated** — if that leaves nothing, `generateReplies`
    /// throws and the engine keeps the immediate local replies.
    static func maxReplies(for mode: Mode) -> Int { mode == .conversation ? 2 : 3 }

    /// Longest a reply's source text / Ukrainian gloss may be, straight from
    /// the G2 layout budget (`GlassesTextPaginator`) — no number invented
    /// here. Meeting reply pages give one reply the whole width, so they get
    /// a little more room than Conversation's 2-up primary page.
    static func maxSourceCharacters(for mode: Mode) -> Int {
        mode == .conversation
            ? GlassesTextPaginator.suggestedReplyCharacterBudget
            : GlassesTextPaginator.suggestedReplyUkrainianCharacterBudget
    }
    static let maxUkrainianCharacters = GlassesTextPaginator.suggestedReplyUkrainianCharacterBudget

    /// Keep the drafting request small and cheap — a reply prompt needs far
    /// less headroom than a Chat answer, and the replies themselves are tiny.
    static let maxOutputTokens = 200

    init(provider: any PersonalAIModelProviding, mode: @escaping @Sendable () -> Mode) {
        self.provider = provider
        self.mode = mode
    }

    func generateReplies(for turn: ConversationTurn, context: SuggestedReplyContext) async throws -> [SuggestedReply] {
        try Task.checkCancellation()

        // GENERATION ELIGIBILITY vs. PERSONAL FACT GROUNDING — two distinct
        // concepts this type used to conflate. A rendered personalization
        // block, when present, is still forwarded as the private notes in
        // the system message and still lets a reply's CONTENT draw on a
        // genuinely relevant fact (see `instruction`'s own doc comment). Its
        // ABSENCE no longer blocks ordinary conversational generation —
        // remote AI is allowed to draft a natural, generic reply from just
        // the current utterance + recent context, same as it always could
        // when personalization WAS present but irrelevant to the question.
        // Anti-fabrication is enforced by `instruction`'s own unconditional
        // prompt language ("never state a specific personal fact... unless
        // it's in the private notes above or something they just said"),
        // which does not depend on whether a block exists — an empty
        // personalContext simply means there is nothing in "the private
        // notes" to draw from, so that rule alone already forbids inventing
        // one. `Failure.noPersonalization` is kept (not removed) for a
        // caller that still wants to distinguish the two cases, but nothing
        // in this type throws it anymore.
        let block = context.personalAIContext?.trimmingCharacters(in: .whitespacesAndNewlines)
        let personalContext = (block?.isEmpty == false)
            ? Self.personalContext(fromRenderedBlock: block!)
            : PersonalAIContext.empty

        let currentMode = mode()
        let request = PersonalAIGenerationRequest(
            personalContext: personalContext,
            messages: [],
            userMessage: Self.instruction(for: turn, recentTurns: context.recentTurns, mode: currentMode),
            maxOutputTokens: Self.maxOutputTokens
        )

        try Task.checkCancellation()
        let result = try await provider.generate(request)

        guard result.provider != .heuristic else {
            throw Failure.nonModelProvider
        }

        let parsed = Self.parseReplies(
            result.text,
            limit: Self.maxReplies(for: currentMode),
            maxSourceCharacters: Self.maxSourceCharacters(for: currentMode),
            maxUkrainianCharacters: Self.maxUkrainianCharacters
        )
        guard !parsed.isEmpty else { throw Failure.unusableModelOutput }
        return parsed
    }

    // MARK: - Request assembly

    /// Wraps the decorator's rendered block as the *only* content of a
    /// synthetic `PersonalAIContext`. `RemotePersonalAIModelProvider` reads
    /// exactly `systemPromptText`; the structured fields stay empty so no raw
    /// record can be forwarded even if a future provider starts reading them.
    static func personalContext(fromRenderedBlock block: String) -> PersonalAIContext {
        var context = PersonalAIContext.empty
        context.systemPromptText = block
        return context
    }

    /// How many earlier turns of the conversation are shown to the model as
    /// *background*. Deliberately short: enough to resolve a back-reference
    /// ("what time?" → a time just discussed), not enough to let an earlier
    /// topic keep dominating once the subject has changed. The engine/decorator
    /// pass a wider window; this is the final trim before the prompt.
    static let backgroundTurnLines = 3

    /// The drafting instruction. Physical G2 testing showed later replies
    /// perseverating on the FIRST utterance's topic; the fixes here are all
    /// prompt-composition:
    /// - the latest utterance is the dominant, clearly-marked target;
    /// - earlier turns are labelled *background only*, to be used solely for
    ///   back-reference resolution — with an explicit "follow the new subject"
    ///   rule;
    /// - the private notes about the user may supply a reply's actual
    ///   CONTENT (not just wording) when what was just said genuinely asks
    ///   about something the notes cover — see `PersonalAIReplyContextRenderer
    ///   .replyBlock`'s own doc comment for why this is safe: `MemoryRetriever`'s
    ///   admission gate already limits what reaches here to topically-relevant
    ///   memory, so this instruction only has to say "use it when relevant,
    ///   ignore it otherwise," never "decide relevance yourself";
    /// - there is **no worked example** (an earlier version's example was
    ///   itself about "move the meeting to Friday" and biased every request
    ///   toward exactly that topic).
    ///
    /// **Truthfulness (physical regression: fabricated "I love latte."/"I
    /// love reading books." when nothing supported either).** "If the notes
    /// don't relate to what was just said, ignore them completely" stops the
    /// WRONG memory from leaking in, but said nothing about what to do next
    /// — and "answer what they JUST said, never generic filler" alone
    /// pressures a capable model toward inventing a plausible-sounding
    /// personal claim rather than staying honestly general. The explicit
    /// rule below closes that gap generally (no topic list): a specific
    /// personal claim is fine when grounded in the notes or in what was
    /// just said, never when it isn't.
    static func instruction(for turn: ConversationTurn, recentTurns: [ConversationTurn], mode: Mode) -> String {
        let sourceLabel = turn.detectedLanguage ?? "the source language"
        let languageNote = turn.detectedLanguage.map { "the same language as that phrase (\($0))" }
            ?? "the same language as that phrase"
        let sourceBudget = Self.maxSourceCharacters(for: mode)

        var lines: [String] = []
        lines.append("I am in a live face-to-face conversation and must reply out loud, right now.")
        lines.append("")

        let recent = recentTurns
            .suffix(Self.backgroundTurnLines)
            .map(\.originalText)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !recent.isEmpty {
            lines.append("Earlier in this conversation (older to newer) — BACKGROUND ONLY, not what I am replying to:")
            for line in recent { lines.append("· \(line)") }
            lines.append("")
        }

        lines.append(">>> Reply to THIS. The other person JUST said:")
        lines.append("\"\(turn.originalText)\"")
        lines.append("")

        lines.append("""
        Choosing the replies:
        - Answer what they JUST said. If the subject has changed, follow the NEW subject — do NOT keep replying about an earlier topic.
        - Use the earlier lines only when the latest line points back to them (e.g. "What time?" refers to a time just discussed). Otherwise ignore them entirely.
        - The private notes about me (in the system message): if what they JUST said is genuinely asking about something the notes cover, use that specific fact as the actual content of my reply. If the notes don't relate to what was just said, ignore them completely.
        - Never state a specific personal fact about me — a favorite, a hobby, an opinion, a possession, what I'm doing right now, anything like that — unless it's either in the private notes above or something they just said. If I don't actually know it, keep the reply general and honest instead of inventing one. This applies even to something that SOUNDS like a safe, generic guess — "I usually just read and relax" or "I like watching movies and exercising" are STILL invented specific claims about me if nothing above actually says so, not acceptable filler.
        """)
        lines.append("")

        switch mode {
        case .conversation:
            lines.append("""
            Give EXACTLY 2 replies I could say next, in \(languageNote). Each MUST be one \
            short spoken sentence — at most about 6 words (\(sourceBudget) characters). \
            Say only the words I would speak: no preamble ("That sounds…", "I think…", \
            "Well…", "Sure, …"), no explanation, no hedging.
            """)
        case .meeting:
            lines.append("""
            This is a meeting or group discussion. Give 2 or 3 replies or short \
            follow-up questions I could say next, in \(languageNote). Each MUST be one \
            concise, professional sentence or question — at most about 9 words \
            (\(sourceBudget) characters). No preamble, no explanation, no hedging.
            """)
        }
        lines.append("")

        lines.append("""
        Shorter is always better — never exceed the length limit; make it shorter rather than pad it. The Ukrainian translation must be just as short.
        Return ONLY the replies — one per line, nothing else, each line formatted EXACTLY as:
        <reply in \(sourceLabel)> ||| <short Ukrainian translation>
        No numbering, no bullets, no quotes, no blank lines, no commentary.
        """)

        return lines.joined(separator: "\n")
    }

    // MARK: - Response parsing

    /// Tolerant line parser. Per line it strips a stray leading list marker
    /// (`1.` / `- ` / `• `), then splits `source <sep> ukrainian` on the
    /// first of a small set of separators the model tends to use
    /// (`|||` first, then ` — `, ` – `, ` -> `, ` → `, ` / `, ` | `). A line
    /// with no separator but that is followed by a mostly-Cyrillic line
    /// pairs with it (the model sometimes puts the reply and its gloss on
    /// two consecutive lines). Anything with an empty half, a source over
    /// `maxSourceCharacters`, or a Ukrainian over `maxUkrainianCharacters`
    /// is **dropped, never truncated**. Returns at most `limit` replies with
    /// contiguous `ordering`. An empty return means the caller should fall
    /// back — never fabricate.
    static func parseReplies(
        _ text: String,
        limit: Int,
        maxSourceCharacters: Int,
        maxUkrainianCharacters: Int
    ) -> [SuggestedReply] {
        let rawLines = text
            .split(whereSeparator: \.isNewline)
            .map {
                $0.trimmingCharacters(in: .whitespaces)
                    .replacingOccurrences(
                        of: #"^\s*(?:[-*•]|\d{1,2}[.)])\s+"#,
                        with: "",
                        options: .regularExpression
                    )
            }
            .filter { !$0.isEmpty }

        var out: [SuggestedReply] = []
        var index = 0
        while index < rawLines.count && out.count < limit {
            let line = rawLines[index]
            var consumed = 1

            var source: String?
            var ukrainian: String?
            for separator in ["|||", " — ", " – ", " -> ", " → ", " / ", " | "] {
                guard let range = line.range(of: separator) else { continue }
                source = String(line[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                ukrainian = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                break
            }

            // No separator on this line — pair it with the next line if that
            // one is mostly Cyrillic (a gloss the model wrote underneath).
            if source == nil, index + 1 < rawLines.count,
               !Self.isMostlyCyrillic(line), Self.isMostlyCyrillic(rawLines[index + 1]) {
                source = line
                ukrainian = rawLines[index + 1]
                consumed = 2
            }

            index += consumed

            guard let src = source, let ukr = ukrainian,
                  !src.isEmpty, !ukr.isEmpty,
                  src.count <= maxSourceCharacters, ukr.count <= maxUkrainianCharacters
            else { continue }

            out.append(SuggestedReply(originalLanguageText: src, ukrainianText: ukr, ordering: out.count))
        }
        return out
    }

    private static func isMostlyCyrillic(_ s: String) -> Bool {
        let letters = s.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard !letters.isEmpty else { return false }
        let cyrillic = letters.filter { $0.value >= 0x0400 && $0.value <= 0x04FF }
        return Double(cyrillic.count) / Double(letters.count) >= 0.6
    }
}
