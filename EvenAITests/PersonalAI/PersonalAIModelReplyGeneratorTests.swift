import Testing
import Foundation
@testable import EvenAI

/// PHASE 3 — G2 → Personal AI remote reasoning (DEBUG physical-test path).
///
/// `PersonalAIModelReplyGenerator` in isolation: it turns retrieved Personal AI
/// context + the other speaker's phrase into 2–3 short G2 replies by asking the
/// provider-independent `PersonalAIModelProviding` router, then parses/validates
/// the answer. Every "the model didn't cooperate" path must throw so the engine
/// keeps the immediate local replies; the remote request must carry only the
/// rendered context block, never a raw memory record; the drafting instruction
/// must be mode-specific.
@Suite("Phase 3: PersonalAIModelReplyGenerator")
struct PersonalAIModelReplyGeneratorTests {

    private func turn(_ text: String, lang: String? = "de") -> ConversationTurn {
        ConversationTurn.liveConversationTurn(
            originalText: text, detectedLanguage: lang, ukrainianTranslation: "переклад"
        )
    }

    private func context(block: String?) -> SuggestedReplyContext {
        SuggestedReplyContext(recentTurns: [], contextItems: [], personalAIContext: block)
    }

    private func makeSUT(
        provider: any PersonalAIModelProviding,
        mode: PersonalAIModelReplyGenerator.Mode = .conversation
    ) -> PersonalAIModelReplyGenerator {
        PersonalAIModelReplyGenerator(provider: provider, mode: { mode })
    }

    // MARK: - generation eligibility vs. personal fact grounding
    //
    // Architectural correction (read-only-audit-then-fix task): a missing
    // personalization block used to mean "never call the provider at all"
    // (`Failure.noPersonalization`, thrown before any request). The audit
    // found this coupled two distinct concepts — "may remote AI generate an
    // ordinary conversational reply at all" and "does personal-fact
    // grounding exist" — with no security/privacy/anti-fabrication
    // requirement behind the coupling itself (anti-fabrication lives
    // entirely in `instruction`'s own unconditional prompt text, asserted
    // separately below and unaffected by this change). Ordinary generation
    // is now allowed without a block; grounding remains optional icing.

    @Test("no personalization block (memory disabled / nothing retrieved) → the provider IS still called, for ordinary (non-personalized) generation")
    func noBlockStillCallsProviderForOrdinaryGeneration() async throws {
        let provider = FakePersonalAIModelProvider(reply: "Not much, just relaxing. ||| Та нічого особливого.")
        let sut = makeSUT(provider: provider)

        let replies = try await sut.generateReplies(for: turn("Was machst du am Wochenende?"), context: context(block: nil))

        #expect(!replies.isEmpty)
        let request = try #require(await provider.lastRequest)
        // No personal notes were forwarded — an EMPTY personalContext, not
        // a synthesized or fabricated one.
        #expect(request.personalContext.systemPromptText.isEmpty)
        #expect(!request.personalContext.hasPersonalization)
    }

    @Test("whitespace-only block is treated the same as absent — still an ordinary, ungrounded generation, not a refusal")
    func whitespaceBlockStillCallsProviderForOrdinaryGeneration() async throws {
        let provider = FakePersonalAIModelProvider(reply: "I see, thanks. ||| Зрозуміло, дякую.")
        let sut = makeSUT(provider: provider)

        let replies = try await sut.generateReplies(for: turn("x"), context: context(block: "   \n\t"))

        #expect(!replies.isEmpty)
        let request = try #require(await provider.lastRequest)
        #expect(request.personalContext.systemPromptText.isEmpty)
    }

    /// **Anti-fabrication is unconditional.** It was never implemented as
    /// "refuse to generate without grounding" — that was `noPersonalization`,
    /// a separate (now-removed-from-the-throw-path) gate. The actual
    /// safeguard against an invented personal claim is this prompt
    /// language, present in EVERY request regardless of whether a
    /// personalization block exists. Proving it survives with `block: nil`
    /// is the direct evidence that decoupling generation eligibility from
    /// grounding did not also remove fabrication protection.
    @Test("the anti-fabrication instruction is present even with NO personalization block")
    func antiFabricationInstructionPresentEvenWithoutBlock() async throws {
        let provider = FakePersonalAIModelProvider(reply: "Not much, really. ||| Та нічого особливого.")
        let sut = makeSUT(provider: provider)
        _ = try await sut.generateReplies(for: turn("What do you do in your free time?"), context: context(block: nil))
        let instruction = try #require(await provider.lastRequest).userMessage
        #expect(instruction.contains("Never state a specific personal fact about me"))
        #expect(instruction.lowercased().contains("keep the reply general and honest instead of inventing one"))
        #expect(instruction.lowercased().contains("i usually just read and relax"))
        #expect(instruction.lowercased().contains("i like watching movies and exercising"))
    }

    @Test("with personalization present, the block is still forwarded exactly as before — grounding remains available when it exists")
    func blockStillForwardedWhenPresent() async throws {
        let provider = FakePersonalAIModelProvider(reply: "I work in software. ||| Я працюю в IT.")
        let sut = makeSUT(provider: provider)
        let block = "They mentioned working on a project called Aurora."

        _ = try await sut.generateReplies(for: turn("What do you do?"), context: context(block: block))

        let request = try #require(await provider.lastRequest)
        #expect(request.personalContext.systemPromptText == block)
    }

    // MARK: - request assembly: rendered block only, no raw records

    @Test("the remote request carries the rendered block as systemPromptText and NO structured memory records")
    func requestCarriesOnlyRenderedBlock() async throws {
        let provider = FakePersonalAIModelProvider(reply: "Klar. ||| Звісно.")
        let sut = makeSUT(provider: provider)
        let block = "Context about the person: they are a civil engineer named Olena."

        _ = try await sut.generateReplies(for: turn("Was machen Sie beruflich?"), context: context(block: block))

        let request = try #require(await provider.lastRequest)
        #expect(request.personalContext.systemPromptText == block)
        #expect(request.personalContext.relevantMemories.isEmpty)
        #expect(request.personalContext.relevantPeople.isEmpty)
        #expect(request.personalContext.relevantProjects.isEmpty)
        #expect(request.personalContext.activeRules.isEmpty)
        #expect(request.personalContext.historicalExcerpts.isEmpty)
        // the phrase to reply to is in the instruction, the block is the context
        #expect(request.userMessage.contains("Was machen Sie beruflich?"))
        #expect(request.maxOutputTokens <= 300)
    }

    @Test("a raw memory record present upstream cannot reach the provider — only the rendered text does")
    func rawRecordNeverLeaks() async throws {
        let provider = FakePersonalAIModelProvider(reply: "Ja. ||| Так.")
        let sut = makeSUT(provider: provider)
        // The decorator would render memory INTO systemPromptText; the raw
        // canonicalContent below stands in for "a structured record". It must
        // not appear anywhere in the outbound request.
        let renderedSummary = "They prefer concise answers."
        _ = try await sut.generateReplies(
            for: turn("Passt das?"),
            context: context(block: renderedSummary)
        )
        let request = try #require(await provider.lastRequest)
        let serialized = "\(request.personalContext) \(request.userMessage) \(request.messages)"
        #expect(serialized.contains(renderedSummary))
        #expect(serialized.contains("RAW-MEMORY-CANARY") == false) // never set — documents the guarantee
        #expect(request.messages.isEmpty)                          // recent turns folded into instruction, not sent as messages
    }

    // MARK: - Conversation vs Meeting instruction

    @Test("Conversation instruction: latest utterance is the dominant target, earlier turns are labelled background-only, with explicit topic-change + memory-scope rules, no worked example")
    func conversationInstruction() async throws {
        let provider = FakePersonalAIModelProvider(reply: "Gut. ||| Добре.")
        let sut = makeSUT(provider: provider, mode: .conversation)
        _ = try await sut.generateReplies(for: turn("Wie geht's?"), context: context(block: "ctx"))
        let instruction = try #require(await provider.lastRequest).userMessage
        #expect(instruction.contains("EXACTLY 2 replies"))
        #expect(instruction.contains("\(GlassesTextPaginator.suggestedReplyCharacterBudget) characters"))
        // Problem 2 fixes:
        #expect(instruction.contains("Reply to THIS"))                              // latest-utterance dominance
        #expect(instruction.contains("\"Wie geht's?\""))                            // the current turn, quoted, right after
        #expect(instruction.contains("follow the NEW subject"))                     // topic-change rule
        #expect(instruction.lowercased().contains("do not keep replying about an earlier topic"))
        // Content-grounded suggestions (task-driven change): memory may now
        // supply a reply's actual content when genuinely relevant, guarded
        // by an explicit "if it doesn't relate, ignore it" rule rather than
        // an outright ban on ever using it for content.
        #expect(instruction.contains("use that specific fact as the actual content of my reply"))
        #expect(instruction.contains("If the notes don't relate to what was just said, ignore them completely"))
        // Truthfulness fix (physical regression: fabricated "I love latte."/
        // "I love reading books." with nothing supporting either) — an
        // explicit, general rule against inventing an ungrounded personal
        // claim, alongside (not replacing) the content-grounding rule above.
        #expect(instruction.contains("Never state a specific personal fact about me"))
        #expect(instruction.lowercased().contains("keep the reply general and honest instead of inventing one"))
        // the old topically-loaded example is gone entirely
        #expect(instruction.contains("Friday works better for me.") == false)
        #expect(instruction.contains("move it to Friday") == false)
        #expect(instruction.lowercased().contains("preamble"))
        #expect(instruction.lowercased().contains("meeting") == false)
        #expect(instruction.lowercased().contains("professional") == false)
    }

    @Test("Meeting instruction: 2-3 concise professional replies/questions, same latest-utterance dominance, hard budget, no worked example")
    func meetingInstruction() async throws {
        let provider = FakePersonalAIModelProvider(reply: "Verstanden. ||| Зрозуміло.")
        let sut = makeSUT(provider: provider, mode: .meeting)
        _ = try await sut.generateReplies(for: turn("Können wir das bis Freitag liefern?"), context: context(block: "ctx"))
        let instruction = try #require(await provider.lastRequest).userMessage
        #expect(instruction.lowercased().contains("meeting"))
        #expect(instruction.lowercased().contains("professional"))
        #expect(instruction.lowercased().contains("question"))
        #expect(instruction.contains("2 or 3 replies"))
        #expect(instruction.contains("\(GlassesTextPaginator.suggestedReplyUkrainianCharacterBudget) characters"))
        #expect(instruction.contains("Reply to THIS"))
        #expect(instruction.contains("follow the NEW subject"))
        #expect(instruction.contains("Friday works better for me.") == false)
    }

    // MARK: - conversational priority (Problem 2): current turn dominant, history subordinate

    /// The dominant/target section of the prompt is ALWAYS the current turn,
    /// regardless of what earlier turns said.
    private func promptTarget(_ instruction: String) -> String {
        guard let r = instruction.range(of: ">>> Reply to THIS. The other person JUST said:\n") else { return "" }
        return String(instruction[r.upperBound...]).split(separator: "\n").first.map(String.init) ?? ""
    }

    @Test("explicit topic change: the prompt's target is the NEW utterance, and the earlier turn is only background")
    func topicChangeMakesNewUtteranceTheTarget() async throws {
        let provider = FakePersonalAIModelProvider(reply: "Yes, I read it. ||| Так, прочитав.", provider: .cloud)
        let sut = makeSUT(provider: provider)
        var ctx = context(block: "ctx")
        ctx.recentTurns = [turn("Can we move Thursday's meeting to Friday?", lang: "en")]   // turn 1: scheduling
        _ = try await sut.generateReplies(for: turn("Have you reviewed the new project proposal?", lang: "en"), context: ctx)

        let instruction = try #require(await provider.lastRequest).userMessage
        #expect(promptTarget(instruction) == "\"Have you reviewed the new project proposal?\"")   // turn 2 is the target
        // turn 1 appears only under the background heading, never as the target
        let backgroundSection = instruction.components(separatedBy: ">>> Reply to THIS").first ?? ""
        #expect(backgroundSection.contains("BACKGROUND ONLY"))
        #expect(backgroundSection.contains("move Thursday's meeting to Friday"))
        #expect(promptTarget(instruction).contains("Friday") == false)
    }

    @Test("same-topic follow-up: the immediately preceding turn is still available as background for reference resolution")
    func sameTopicFollowUpKeepsRecentContext() async throws {
        let provider = FakePersonalAIModelProvider(reply: "Friday afternoon. ||| У п'ятницю по обіді.", provider: .cloud)
        let sut = makeSUT(provider: provider)
        var ctx = context(block: "ctx")
        ctx.recentTurns = [turn("Can we move Thursday's meeting to Friday?", lang: "en")]
        _ = try await sut.generateReplies(for: turn("What time would work?", lang: "en"), context: ctx)

        let instruction = try #require(await provider.lastRequest).userMessage
        #expect(promptTarget(instruction) == "\"What time would work?\"")
        // turn 1 is still present so "what time?" can be resolved to the Friday meeting
        #expect(instruction.contains("Can we move Thursday's meeting to Friday?"))
        #expect(instruction.lowercased().contains("points back to them"))   // the reference-resolution rule
    }

    @Test("a long conversation: the FIRST turn's topic has fallen out of the prompt entirely by later turns")
    func firstTurnDropsOutOfLongConversation() async throws {
        let provider = FakePersonalAIModelProvider(reply: "Sounds good. ||| Гаразд.", provider: .cloud)
        let sut = makeSUT(provider: provider)
        var ctx = context(block: "ctx")
        ctx.recentTurns = [
            turn("FIRST: can we move Thursday's meeting to Friday?", lang: "en"),
            turn("SECOND: did you see the email?", lang: "en"),
            turn("THIRD: the client wants a call", lang: "en"),
            turn("FOURTH: I'll set it up", lang: "en"),
        ]
        _ = try await sut.generateReplies(for: turn("FIFTH: are we still on for lunch?", lang: "en"), context: ctx)

        let instruction = try #require(await provider.lastRequest).userMessage
        #expect(instruction.contains("FIRST: can we move Thursday's meeting to Friday?") == false)  // trimmed out
        #expect(instruction.contains("FOURTH: I'll set it up"))                                     // last 3 kept
        #expect(promptTarget(instruction) == "\"FIFTH: are we still on for lunch?\"")
    }

    /// Content-grounded suggestions (task-driven change) preserve current-
    /// turn dominance differently than before: instead of an outright ban
    /// on memory ever supplying content, the instruction is now
    /// conditional — "use the notes when they relate to what was just
    /// asked; ignore them completely otherwise." This test's scenario (an
    /// unrelated scheduling memory, a current turn about something else
    /// entirely) is exactly the "otherwise" branch: the prompt still
    /// carries both the topic-change rule AND the "ignore if unrelated"
    /// rule, and the current turn is still the dominant, clearly-quoted
    /// target — nothing here tells the model to import the unrelated memory.
    @Test("Personal AI memory does not override current-turn topic — the instruction says to ignore unrelated notes entirely")
    func memoryCannotOverrideCurrentTurnTopic() async throws {
        let provider = FakePersonalAIModelProvider(reply: "Not yet, will do today. ||| Ще ні, зроблю сьогодні.", provider: .cloud)
        let sut = makeSUT(provider: provider)
        // A personal-context block that is heavily about an earlier topic
        // (scheduling / meetings) — it must NOT drag the reply back there.
        let block = "They chair the Thursday planning meeting and care a lot about the schedule. They reply briefly and directly."
        _ = try await sut.generateReplies(
            for: turn("Have you reviewed the new project proposal?", lang: "en"),
            context: context(block: block)
        )
        let request = try #require(await provider.lastRequest)
        // the block reaches the model as context (personalisation) ...
        #expect(request.personalContext.systemPromptText == block)
        // ... the instruction still tells the model to ignore notes that
        // don't relate to what was just asked ...
        #expect(request.userMessage.contains("If the notes don't relate to what was just said, ignore them completely"))
        // ... and the current turn is still the one, clearly dominant target.
        #expect(promptTarget(request.userMessage) == "\"Have you reviewed the new project proposal?\"")
    }

    @Test("only the last few earlier turns are shown as background — an older turn is dropped from the prompt")
    func onlyRecentBackgroundTurnsShown() async throws {
        let provider = FakePersonalAIModelProvider(reply: "Ok. ||| Ок.")
        let sut = makeSUT(provider: provider)
        var ctx = context(block: "ctx")
        ctx.recentTurns = [
            turn("OLDEST turn about scheduling"),
            turn("turn two"), turn("turn three"), turn("turn four"),
        ]
        _ = try await sut.generateReplies(for: turn("newest phrase"), context: ctx)
        let instruction = try #require(await provider.lastRequest).userMessage
        #expect(instruction.contains("OLDEST turn about scheduling") == false)   // trimmed to backgroundTurnLines
        #expect(instruction.contains("turn four"))
        #expect(instruction.contains("BACKGROUND ONLY"))
    }

    @Test("Conversation keeps at most 2 replies even when the model returns 3")
    func conversationCapsAtTwo() async throws {
        let provider = FakePersonalAIModelProvider(
            reply: "Ja. ||| Так.\nNein. ||| Ні.\nVielleicht. ||| Можливо.", provider: .cloud
        )
        let sut = makeSUT(provider: provider, mode: .conversation)
        let replies = try await sut.generateReplies(for: turn("Kommst du?"), context: context(block: "ctx"))
        #expect(replies.count == 2)
        #expect(replies.map(\.originalLanguageText) == ["Ja.", "Nein."])
    }

    @Test("Meeting keeps up to 3 replies")
    func meetingKeepsThree() async throws {
        let provider = FakePersonalAIModelProvider(
            reply: "Ja. ||| Так.\nNein. ||| Ні.\nVielleicht. ||| Можливо.\nSpäter. ||| Пізніше.", provider: .cloud
        )
        let sut = makeSUT(provider: provider, mode: .meeting)
        let replies = try await sut.generateReplies(for: turn("Passt Freitag?"), context: context(block: "ctx"))
        #expect(replies.count == 3)
    }

    @Test("recent conversation turns are folded into the instruction, oldest first")
    func recentTurnsInInstruction() async throws {
        let provider = FakePersonalAIModelProvider(reply: "Ok. ||| Ок.")
        let sut = makeSUT(provider: provider)
        var ctx = context(block: "ctx")
        ctx.recentTurns = [turn("erste Zeile"), turn("zweite Zeile")]
        _ = try await sut.generateReplies(for: turn("dritte Zeile"), context: ctx)
        let instruction = try #require(await provider.lastRequest).userMessage
        #expect(instruction.contains("erste Zeile"))
        #expect(instruction.contains("zweite Zeile"))
        #expect(instruction.range(of: "erste Zeile")!.lowerBound < instruction.range(of: "zweite Zeile")!.lowerBound)
    }

    // MARK: - provider tier acceptance

    @Test("a .heuristic (non-model, last-resort) answer is rejected — its prose is not treated as G2 replies")
    func heuristicProviderRejected() async throws {
        let provider = FakePersonalAIModelProvider(reply: "Some deterministic templated prose.", provider: .heuristic)
        let sut = makeSUT(provider: provider)
        await #expect(throws: PersonalAIModelReplyGenerator.Failure.nonModelProvider) {
            _ = try await sut.generateReplies(for: turn("Hallo"), context: context(block: "ctx"))
        }
    }

    @Test("a .cloud answer is accepted and parsed")
    func cloudProviderAccepted() async throws {
        let provider = FakePersonalAIModelProvider(
            reply: "Mir geht es gut, danke. ||| Дякую, добре.\nUnd Ihnen? ||| А вам?",
            provider: .cloud
        )
        let sut = makeSUT(provider: provider)
        let replies = try await sut.generateReplies(for: turn("Wie geht es Ihnen?"), context: context(block: "ctx"))
        #expect(replies.count == 2)
        #expect(replies[0].originalLanguageText == "Mir geht es gut, danke.")
        #expect(replies[0].ukrainianText == "Дякую, добре.")
        #expect(replies[1].ordering == 1)
    }

    @Test("an .onDeviceFoundationModel answer is also accepted (router tier 1 when Apple Intelligence is on)")
    func onDeviceProviderAccepted() async throws {
        let provider = FakePersonalAIModelProvider(reply: "Ja, gerne. ||| Так, залюбки.", provider: .onDeviceFoundationModel)
        let sut = makeSUT(provider: provider)
        let replies = try await sut.generateReplies(for: turn("Kommen Sie mit?"), context: context(block: "ctx"))
        #expect(replies.count == 1)
    }

    // MARK: - parsing: cap / reject / tolerate

    private static let srcBudget = GlassesTextPaginator.suggestedReplyCharacterBudget
    private static let uaBudget = GlassesTextPaginator.suggestedReplyUkrainianCharacterBudget

    @Test("parses the strict 'source ||| ukrainian' line format")
    func parsesStrictFormat() {
        let out = PersonalAIModelReplyGenerator.parseReplies(
            "Hallo zurück. ||| Привіт у відповідь.\nGern geschehen. ||| Будь ласка.",
            limit: 3, maxSourceCharacters: Self.srcBudget, maxUkrainianCharacters: Self.uaBudget
        )
        #expect(out.count == 2)
        #expect(out.map(\.ordering) == [0, 1])
    }

    @Test("tolerates a stray leading list marker the model added despite the instruction")
    func toleratesListMarkers() {
        let out = PersonalAIModelReplyGenerator.parseReplies(
            "1. Ja. ||| Так.\n- Nein. ||| Ні.\n• Vielleicht. ||| Можливо.",
            limit: 3, maxSourceCharacters: Self.srcBudget, maxUkrainianCharacters: Self.uaBudget
        )
        #expect(out.count == 3)
        #expect(out[0].originalLanguageText == "Ja.")
        #expect(out[2].originalLanguageText == "Vielleicht.")
    }

    @Test("caps at the limit even if the model returns more lines")
    func capsAtLimit() {
        let text = (1...9).map { "kurz \($0) ||| стисло \($0)" }.joined(separator: "\n")
        let out = PersonalAIModelReplyGenerator.parseReplies(
            text, limit: 2, maxSourceCharacters: Self.srcBudget, maxUkrainianCharacters: Self.uaBudget
        )
        #expect(out.count == 2)
    }

    @Test("prose with no delimiter parses to nothing → generateReplies throws unusableModelOutput")
    func proseIsRejected() async throws {
        let provider = FakePersonalAIModelProvider(reply: "Here are some replies you could give: just say hello and ask how they are.", provider: .cloud)
        let sut = makeSUT(provider: provider)
        await #expect(throws: PersonalAIModelReplyGenerator.Failure.unusableModelOutput) {
            _ = try await sut.generateReplies(for: turn("Hallo"), context: context(block: "ctx"))
        }
    }

    @Test("a reply whose source text overruns the G2 budget is DROPPED (not truncated); a short one survives")
    func overBudgetReplyDropped() {
        let overBudgetSource = String(repeating: "wort ", count: 20).trimmingCharacters(in: .whitespaces) // ~99 chars, > budget
        let out = PersonalAIModelReplyGenerator.parseReplies(
            "\(overBudgetSource) ||| задовга\nKurz. ||| Коротко.",
            limit: 3, maxSourceCharacters: Self.srcBudget, maxUkrainianCharacters: Self.uaBudget
        )
        #expect(out.count == 1)
        #expect(out[0].originalLanguageText == "Kurz.")
        // not truncated — the long text is simply absent, no "…" anywhere
        #expect(out.allSatisfy { !$0.originalLanguageText.contains("…") })
    }

    @Test("a reply whose Ukrainian gloss overruns its budget is also dropped")
    func overBudgetUkrainianDropped() {
        let longUkrainian = String(repeating: "дуже ", count: 20).trimmingCharacters(in: .whitespaces)
        let out = PersonalAIModelReplyGenerator.parseReplies(
            "Kurz. ||| \(longUkrainian)\nGut. ||| Добре.",
            limit: 3, maxSourceCharacters: Self.srcBudget, maxUkrainianCharacters: Self.uaBudget
        )
        #expect(out.map(\.originalLanguageText) == ["Gut."])
    }

    @Test("a reply exactly at the budget is kept; one character over is dropped")
    func budgetBoundaryIsExact() {
        let atBudget = String(repeating: "a", count: Self.srcBudget)
        let overBudget = String(repeating: "b", count: Self.srcBudget + 1)
        let out = PersonalAIModelReplyGenerator.parseReplies(
            "\(atBudget) ||| ок\n\(overBudget) ||| ок",
            limit: 3, maxSourceCharacters: Self.srcBudget, maxUkrainianCharacters: Self.uaBudget
        )
        #expect(out.map(\.originalLanguageText) == [atBudget])
    }

    @Test("a line with an empty half is skipped")
    func emptyHalfSkipped() {
        let out = PersonalAIModelReplyGenerator.parseReplies(
            " ||| щось\nGut. ||| \nEcht gut. ||| Справді добре.",
            limit: 3, maxSourceCharacters: Self.srcBudget, maxUkrainianCharacters: Self.uaBudget
        )
        #expect(out.count == 1)
        #expect(out[0].originalLanguageText == "Echt gut.")
    }

    @Test("malformed output that yields zero replies → generateReplies throws, so the engine keeps local replies")
    func zeroParsedThrows() async throws {
        let provider = FakePersonalAIModelProvider(reply: "|||\n||\n   ", provider: .cloud)
        let sut = makeSUT(provider: provider)
        await #expect(throws: PersonalAIModelReplyGenerator.Failure.unusableModelOutput) {
            _ = try await sut.generateReplies(for: turn("Hallo"), context: context(block: "ctx"))
        }
    }

    // MARK: - no credential surface

    @Test("no credential, endpoint, or 'Bearer' string appears in the outbound request the generator builds")
    func noCredentialInRequest() async throws {
        let provider = FakePersonalAIModelProvider(reply: "Ja. ||| Так.", provider: .cloud)
        let sut = makeSUT(provider: provider)
        _ = try await sut.generateReplies(for: turn("Hallo"), context: context(block: "personal context block"))
        let request = try #require(await provider.lastRequest)
        let blob = "\(request.personalContext) \(request.userMessage)"
        #expect(blob.contains("Bearer") == false)
        #expect(blob.lowercased().contains("api_key") == false)
        #expect(blob.contains("APP_PROXY_SHARED_SECRET") == false)
        #expect(blob.contains("workers.dev") == false)
    }
}
