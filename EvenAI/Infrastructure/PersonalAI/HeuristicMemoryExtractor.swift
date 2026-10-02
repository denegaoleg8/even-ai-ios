import Foundation

/// Phase 1 local `MemoryExtracting`: after a meaningful exchange, decide
/// whether anything durable was said. Deterministic — explicit "remember…"
/// commands, a small set of durable self-fact / project / decision VERB
/// patterns ("I prefer …", "я працюю над …"), plus the general possessive-
/// COPULA shape ("My hobby is swimming.", "Моя улюблена кава — капучино.")
/// that covers everyday self-descriptions with no list of topic nouns
/// (see `possessiveCopulaFact`). Everything else is left alone.
///
/// **Never memorises:** filler / greetings, secrets (`SecretDetector`),
/// clearly temporary statements ("in Berlin this week" → `workingContext`
/// with an expiry, never `profile`), or unsupported inference (it only
/// records what the user actually said, not conclusions drawn from it).
struct HeuristicMemoryExtractor: MemoryExtracting {

    private let interpreter: CommandInterpreter

    init(interpreter: CommandInterpreter = CommandInterpreter()) {
        self.interpreter = interpreter
    }

    func extract(
        from exchange: PersonalAIExchange,
        existing: [MemoryRecord],
        excludedConversationIDs: Set<UUID>,
        memoryEnabled: Bool
    ) async -> [MemoryCandidate] {
        let evaluation = evaluate(exchange, excludedConversationIDs: excludedConversationIDs, memoryEnabled: memoryEnabled)
        #if DEBUG
        // Content-free: WHICH gate decided, plus structural shape of the
        // user turn (lengths / separator kind / booleans) — never the text.
        let text = exchange.userText.trimmingCharacters(in: .whitespacesAndNewlines)
        DiagnosticTrace.log(
            "PERSONAL_AI_MEMORY_EXTRACT_GATE",
            "source=userTurn inputLen=\(text.count) gate=\(evaluation.gate.rawValue) candidates=\(evaluation.candidates.count) "
                + Self.shapeTrace(of: text)
        )
        #endif
        return evaluation.candidates
    }

    /// The gate that decided an extraction's outcome. Every early return in
    /// `evaluate` maps to exactly one case, so a zero-candidate result is
    /// always attributable.
    enum Gate: String, Sendable {
        case memoryDisabled
        case conversationExcluded
        case tooShort
        case secretDetected
        /// The turn was an explicit memory command ("forget …", a rule, a
        /// style directive) with no `.remember` — handled by
        /// `MemoryCommandProcessor`, passive capture deliberately skipped.
        case commandOnly
        /// No explicit command and no durable-fact shape recognized.
        case noDurableFactShape
        case extracted
    }

    struct Evaluation {
        var candidates: [MemoryCandidate]
        var gate: Gate
    }

    func evaluate(
        _ exchange: PersonalAIExchange,
        excludedConversationIDs: Set<UUID>,
        memoryEnabled: Bool
    ) -> Evaluation {
        guard memoryEnabled else { return Evaluation(candidates: [], gate: .memoryDisabled) }
        guard !excludedConversationIDs.contains(exchange.conversationID) else {
            return Evaluation(candidates: [], gate: .conversationExcluded)
        }

        let text = exchange.userText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 4 else { return Evaluation(candidates: [], gate: .tooShort) }
        guard !SecretDetector.containsSecret(text) else { return Evaluation(candidates: [], gate: .secretDetected) }

        var candidates: [MemoryCandidate] = []
        let provenanceConversation = [exchange.conversationID]
        let provenanceMessage = exchange.userMessageID.map { [$0] } ?? []
        let commands = interpreter.interpret(text)

        // 1. Explicit "remember…" commands → high-trust candidates.
        for command in commands {
            guard case let .remember(content, category) = command else { continue }
            guard !SecretDetector.containsSecret(content) else { continue }
            let (finalCategory, expiresAt) = Self.applyTemporalHeuristics(content: content, category: category, now: exchange.timestamp)
            candidates.append(MemoryCandidate(
                record: MemoryRecord(
                    category: finalCategory,
                    scope: .global,
                    canonicalContent: Self.canonicalize(content),
                    entities: Self.entities(in: content),
                    createdAt: exchange.timestamp,
                    updatedAt: exchange.timestamp,
                    confidence: 0.9,
                    importance: 0.7,
                    userConfirmed: true,
                    expiresAt: expiresAt,
                    sourceConversationIDs: provenanceConversation,
                    sourceMessageIDs: provenanceMessage
                ),
                rationale: "explicit remember command",
                originatingCommand: command,
                salience: 0.95
            ))
        }

        // 2. Passive durable facts — only when the message is NOT itself a
        //    command. A "forget …" / "from now on …" / style directive is
        //    already fully handled by `MemoryCommandProcessor`; running
        //    passive capture on it too would re-store the command sentence
        //    as a fact (e.g. "forget that I prefer espresso" matches the
        //    "I prefer …" preference pattern).
        if commands.isEmpty, let passive = Self.durableFact(in: text) {
            let (finalCategory, expiresAt) = Self.applyTemporalHeuristics(content: passive.content, category: passive.category, now: exchange.timestamp)
            candidates.append(MemoryCandidate(
                record: MemoryRecord(
                    category: finalCategory,
                    scope: .global,
                    canonicalContent: Self.canonicalize(passive.content),
                    entities: Self.entities(in: passive.content),
                    createdAt: exchange.timestamp,
                    updatedAt: exchange.timestamp,
                    confidence: 0.6,
                    importance: passive.importance,
                    userConfirmed: false,
                    expiresAt: expiresAt,
                    sourceConversationIDs: provenanceConversation,
                    sourceMessageIDs: provenanceMessage
                ),
                rationale: passive.rationale,
                salience: 0.55
            ))
        }

        if !candidates.isEmpty { return Evaluation(candidates: candidates, gate: .extracted) }
        return Evaluation(candidates: [], gate: commands.isEmpty ? .noDurableFactShape : .commandOnly)
    }

    #if DEBUG
    /// Structural, content-free description of a user turn for
    /// `PERSONAL_AI_MEMORY_EXTRACT_GATE`: which copula separator (if any)
    /// is present, whether it opens with a possessive subject, what kind of
    /// character it opens with, and whether it carries a non-breaking
    /// space. Never the words themselves.
    static func shapeTrace(of text: String) -> String {
        // Classified on the RAW input (what the keyboard produced);
        // `unicodeDash` flags a dash/hyphen that `normalizedForCopula`
        // folds onto one of the ASCII-visible forms below.
        let separator: String
        if text.contains("—") { separator = "emDash" }
        else if text.contains("–") { separator = "enDash" }
        else if text.contains(" - ") { separator = "spacedHyphen" }
        else if text.contains(" -") || text.contains("- ") { separator = "oneSideSpacedHyphen" }
        else if text.contains("-") { separator = "unspacedHyphen" }
        else if normalizedForCopula(text) != text && normalizedForCopula(text).contains(where: { "—–-".contains($0) }) { separator = "unicodeDash" }
        else if text.contains(":") { separator = "colon" }
        else { separator = "none" }

        let lower = text.lowercased()
        let possessiveStart = ["мій", "моя", "моє", "мої", "my", "our"].contains { lower.hasPrefix($0 + " ") }
        let possessiveAfterSpaceVariant = ["мій", "моя", "моє", "мої", "my", "our"].contains { p in
            lower.hasPrefix(p) && lower.dropFirst(p.count).first.map { $0.isWhitespace && $0 != " " } == true
        }
        let leading: String
        switch text.unicodeScalars.first.map({ $0.properties.generalCategory }) {
        case .uppercaseLetter?, .lowercaseLetter?, .titlecaseLetter?, .otherLetter?: leading = "letter"
        case .initialPunctuation?, .finalPunctuation?, .openPunctuation?, .otherPunctuation?, .dashPunctuation?: leading = "punctuation"
        case .otherSymbol?, .mathSymbol?, .modifierSymbol?, .currencySymbol?: leading = "symbol"
        case nil: leading = "empty"
        default: leading = "other"
        }
        let nbsp = text.unicodeScalars.contains { $0.properties.generalCategory == .spaceSeparator && $0 != " " }
        let endsWithQuestion = text.hasSuffix("?")
        return "separator=\(separator) possessiveStart=\(possessiveStart ? "yes" : "no") "
            + "possessiveNonASCIISpace=\(possessiveAfterSpaceVariant ? "yes" : "no") leading=\(leading) "
            + "nbsp=\(nbsp ? "yes" : "no") question=\(endsWithQuestion ? "yes" : "no")"
    }
    #endif

    // MARK: - Durable-fact patterns

    struct PassiveFact {
        var content: String
        var category: MemoryCategory
        var importance: Double
        var rationale: String
    }

    static let projectMarkers = ["i'm building", "im building", "i am building", "we're building", "we are building",
                          "i'm working on", "im working on", "i am working on", "we're launching", "we are launching",
                          "the launch is", "we decided to", "i decided to", "we're shipping", "our goal is", "the deadline is",
                          "я будую", "ми будуємо", "я працюю над", "ми працюємо над", "ми запускаємо", "ми вирішили",
                          "я вирішив", "я вирішила", "наша мета", "наш дедлайн", "дедлайн —", "дедлайн -"]

    static func durableFact(in text: String) -> PassiveFact? {
        let l = CommandInterpreter.normalize(text.lowercased())
        if Self.isFiller(l) { return nil }

        if projectMarkers.contains(where: l.contains) {
            return PassiveFact(content: text, category: .projects, importance: 0.7, rationale: "durable project statement")
        }

        let profileMarkers = ["my name is", "i live in", "i'm based in", "im based in", "i am based in",
                              "i work as", "i'm a ", "im a ", "i am a ", "my role is", "my job is", "my timezone is",
                              "мене звати", "мене звуть", "я живу в", "я живу у", "я мешкаю в", "я мешкаю у",
                              "я працюю в ", "я працюю у ", "я працюю на посаді", "моя посада —", "моя посада -", "мій часовий пояс"]
        if profileMarkers.contains(where: l.contains) || ProfileQuestionDetector.statementCarriesProfileFact(text) {
            return PassiveFact(content: text, category: .profile, importance: 0.65, rationale: "durable self-fact")
        }

        let preferenceMarkers = ["i prefer ", "i always ", "i never ", "i can't stand ", "i hate ", "i love using ", "i'd rather ",
                                 "я віддаю перевагу", "я надаю перевагу", "я волію", "мені подобається", "мені більше подобається",
                                 "я люблю ", "я обожнюю ", "я ненавиджу ", "я не люблю ", "терпіти не можу"]
        if preferenceMarkers.contains(where: l.contains) {
            return PassiveFact(content: text, category: .preferences, importance: 0.5, rationale: "stated preference")
        }

        let peopleMarkers = [" is my co-founder", " is my colleague", " is my manager", " is my teammate", " reports to me", " is on my team",
                             " мій співзасновник", " моя співзасновниця", " мій колега", " мій менеджер", " мій керівник", " у моїй команді"]
        if peopleMarkers.contains(where: l.contains) {
            return PassiveFact(content: text, category: .people, importance: 0.55, rationale: "person context")
        }

        // General "I have <temporal marker> <event>" — "У мене сьогодні
        // конференція.", "I have a meeting today." No event-noun list
        // (conference/meeting/whatever — ANY noun qualifies): the only
        // requirement is a recognized temporal-scope marker somewhere in
        // the sentence, reusing the SAME vocabulary `applyTemporalHeuristics`
        // (below) already turns into a `.workingContext` expiry — one
        // vocabulary, not two. Lands in `.workingContext` from the start
        // (not re-categorized after the fact), so it's never mistaken for
        // a permanent profile/project fact even before the expiry heuristic
        // runs.
        if let fact = temporalEventFact(in: text) { return fact }

        // General fallback: every marker list above is a closed set of
        // specific first-person VERB phrases ("i prefer …", "мені
        // подобається …"). None of them cover the equally ordinary
        // possessive-COPULA shape — "Моя улюблена кава — капучино.", "My
        // hobby is swimming.", "Мій основний робочий ноутбук — MacBook
        // Air." — where the user just states "my <thing> is <value>" with
        // no verb at all. That gap is the root cause of durable everyday
        // self-facts silently never being captured; see `possessiveCopulaFact`.
        if let fact = possessiveCopulaFact(in: text) { return fact }

        return nil
    }

    /// "I have <temporal marker> <event>" — anchored at the sentence's own
    /// start (same discipline as `possessiveCopulaFact`), so a negation or
    /// mid-sentence mention never matches. English/Ukrainian only in this
    /// phase — a German/Polish equivalent can be added the same way later.
    private static let temporalEventSubjects = ["у мене ", "в мене ", "i have ", "i've got ", "ive got "]

    static func temporalEventFact(in text: String) -> PassiveFact? {
        guard !text.hasSuffix("?") else { return nil }
        let lower = text.lowercased()
        guard temporalEventSubjects.contains(where: { lower.hasPrefix($0) }) else { return nil }
        let allTemporalMarkers = shortHorizonMarkers + weekHorizonMarkers + monthHorizonMarkers
        guard allTemporalMarkers.contains(where: { lower.contains($0) }) else { return nil }
        return PassiveFact(content: text, category: .workingContext, importance: 0.5, rationale: "temporal event statement")
    }

    /// Pulls just the EVENT half out of a stored temporal-event fact — "У
    /// мене сьогодні конференція." → "конференція", "I have a meeting
    /// today." → "a meeting". `nil` when `canonicalContent` isn't shaped
    /// that way. Strips the leading subject ("у мене "/"i have ") and
    /// whichever temporal-horizon marker word is present (the SAME
    /// vocabulary `applyTemporalHeuristics` already owns — not a second
    /// one), keeping whatever's left as the event description. No
    /// event-noun list (conference/meeting/whatever — ANY noun qualifies).
    /// Used by `LightweightLocalReplyGenerator` the same way `copulaValue`
    /// is — callers must treat `nil` as "cannot ground a short reply in
    /// this fact," never fabricate one.
    static func temporalEventValue(in canonicalContent: String) -> String? {
        let trimmed = canonicalContent.trimmingCharacters(in: .whitespaces)
        let lower = trimmed.lowercased()
        guard let subject = temporalEventSubjects.first(where: { lower.hasPrefix($0) }) else { return nil }
        var rest = String(trimmed.dropFirst(subject.count))
        let allMarkers = (shortHorizonMarkers + weekHorizonMarkers + monthHorizonMarkers).sorted { $0.count > $1.count }
        for marker in allMarkers {
            if let range = rest.range(of: marker, options: .caseInsensitive) {
                rest.removeSubrange(range)
            }
        }
        let value = rest.trimmingCharacters(in: CharacterSet(charactersIn: " .,!?;:"))
        return value.isEmpty ? nil : value
    }

    /// Pulls just the PROJECT half out of a stored project-marker fact —
    /// "Я працюю над проєктом Aurora." → "проєктом Aurora", "I'm working
    /// on EvenAI." → "EvenAI". `nil` when `canonicalContent` doesn't open
    /// with one of `projectMarkers` (the SAME list `durableFact` already
    /// uses to categorize it `.projects` — not a second one). Whatever
    /// follows the marker is kept whole — no project-name list, works for
    /// any project the user names.
    static func projectValue(in canonicalContent: String) -> String? {
        let lower = canonicalContent.lowercased()
        guard let marker = projectMarkers.first(where: { lower.contains($0) }),
              let range = lower.range(of: marker)
        else { return nil }
        let value = String(canonicalContent[range.upperBound...])
            .trimmingCharacters(in: CharacterSet(charactersIn: " .,!?;:"))
        return value.isEmpty ? nil : value
    }

    /// Relational nouns that mean the sentence's subject is SOMEONE ELSE,
    /// not the user — "Мій колега — Андрій." must never become a fact
    /// about the user's own coffee/hobby/whatever. Deliberately a short,
    /// bounded list of relationship WORDS (not topic nouns like "coffee"
    /// or "hobby" — this generalizes to any topic); mirrors the existing,
    /// narrower `peopleMarkers` list's own vocabulary above.
    private static let relationalSubjects = [
        "друг", "подруга", "колега", "менеджер", "керівник", "чоловік", "дружина",
        "син", "дочка", "донька", "мама", "тато", "брат", "сестра", "хлопець", "дівчина",
        "friend", "colleague", "manager", "boss", "husband", "wife",
        "son", "daughter", "mother", "father", "brother", "sister", "boyfriend", "girlfriend",
    ]

    /// The general "my <thing> is/— <value>" possessive-copula statement —
    /// the shape behind "Моя улюблена кава — капучино", "Моє хобі —
    /// плавання", "My favorite coffee is cappuccino", "My hobby is
    /// swimming". Deliberately carries **no list of topic nouns**: any
    /// noun phrase between the possessive subject and the copula
    /// qualifies, so this generalizes to "Моя улюблена кухня —
    /// італійська.", "Мій основний робочий ноутбук — MacBook Air.", and
    /// anything else shaped the same way — never just coffee/cappuccino/
    /// hobby/swimming, which are acceptance examples, not special cases.
    ///
    /// A small set of leading time/UPDATE connectors — "Тепер моя улюблена
    /// кава — еспресо." states an update, not a fresh unrelated sentence —
    /// allowed to precede the possessive subject. Deliberately excludes
    /// every negation word ("не", "ні", …), so "Капучино більше не моя
    /// улюблена кава." still cannot reach this path — it doesn't open with
    /// one of these connectors at all, let alone followed by "моя …".
    private static let leadingUpdateConnectors = ["тепер", "зараз", "відтепер", "actually", "now"]

    /// Guards that keep this from over-firing:
    ///  - **anchored at the sentence's own start** (optionally after one
    ///    `leadingUpdateConnectors` word) — only a sentence that itself
    ///    OPENS with "my …" (or "Now, my …") matches, so a negation
    ///    ("Капучино більше не моя улюблена кава.") or any mid-sentence
    ///    mention never does;
    ///  - the `relationalSubjects` guard above — "Мій колега — Андрій." is
    ///    a fact about someone else, not a user preference;
    ///  - a sentence ending in "?" never matches — a question is never a
    ///    stated fact, which incidentally also keeps a hypothetical ("Якщо
    ///    я скажу '…', ти це запам'ятаєш?") from being read as its own
    ///    quoted content, on top of that sentence already failing the
    ///    anchored-start check (it opens with "Якщо", not "моя").
    /// Pulls just the VALUE half out of a stored possessive-copula fact —
    /// "Моя улюблена кава — капучино." → "капучино", "My favorite coffee
    /// is cappuccino." → "cappuccino". `nil` when `canonicalContent` isn't
    /// shaped that way (e.g. a verb-based fact like "I prefer async
    /// updates over quick calls." has no "value" to isolate this way).
    ///
    /// Reuses this same type's own copula parser rather than a second
    /// pattern — a stored fact's `canonicalContent` is the user's original
    /// sentence verbatim (see `canonicalize`), so it is exactly the shape
    /// `possessiveCopulaFact` already recognizes. Used by
    /// `LightweightLocalReplyGenerator` (no NLU, cannot read a full prose
    /// memory block) to ground ONE short G2 suggested reply in a relevant
    /// fact — callers must treat `nil` as "cannot ground a short reply in
    /// this fact," never fabricate one.
    static func copulaValue(in canonicalContent: String) -> String? {
        let value = copulaSubjectAndValue(in: canonicalContent, subjects: ["мій", "моя", "моє", "мої"], dash: true)?.value
            ?? copulaSubjectAndValue(in: canonicalContent, subjects: ["my", "our"], dash: false)?.value
        return value?.trimmingCharacters(in: CharacterSet(charactersIn: " .!?"))
    }

    static func possessiveCopulaFact(in text: String) -> PassiveFact? {
        guard !text.hasSuffix("?") else { return nil }
        let matches = copulaSubjectAndValue(in: text, subjects: ["мій", "моя", "моє", "мої"], dash: true) != nil
            || copulaSubjectAndValue(in: text, subjects: ["my", "our"], dash: false) != nil
        guard matches else { return nil }
        // The stored fact is always the ORIGINAL sentence exactly as the
        // user said it — never just the matched phrase/value fragment.
        return PassiveFact(content: text, category: .preferences, importance: 0.5, rationale: "general possessive-attribute statement")
    }

    /// `dash`: Ukrainian favours the elliptical "—/–/-" copula ("Моє хобі
    /// — плавання"); English states the verb ("My hobby is swimming").
    /// Returns non-nil purely as a match check — the caller always keeps
    /// `text` (the ORIGINAL sentence, connector included) as the fact.
    private static func copulaSubjectAndValue(in text: String, subjects: [String], dash: Bool) -> (phrase: String, value: String)? {
        if let hit = copulaSubjectAndValueAnchored(in: text, subjects: subjects, dash: dash) {
            return hit
        }
        let lower = text.lowercased()
        for connector in leadingUpdateConnectors where lower.hasPrefix(connector) {
            var rest = text.dropFirst(connector.count)
            while let first = rest.first, first == "," || first.isWhitespace { rest = rest.dropFirst() }
            if let hit = copulaSubjectAndValueAnchored(in: String(rest), subjects: subjects, dash: dash) {
                return hit
            }
        }
        return nil
    }

    /// Folds the Unicode forms iOS text input (and paste) can produce onto
    /// the three separators and the single space the copula parser matches:
    /// every Unicode space separator (NBSP, narrow NBSP, thin space, …) →
    /// " "; em-dash-class punctuation → "—"; en/figure dash → "–";
    /// hyphen-class punctuation (U+2010 hyphen, U+2011 non-breaking hyphen,
    /// U+2212 minus, small/fullwidth hyphen-minus) → "-". Character-for-
    /// character, parser-only — the stored fact is always the original text.
    static func normalizedForCopula(_ text: String) -> String {
        String(text.map { ch -> Character in
            guard ch.unicodeScalars.count == 1, let scalar = ch.unicodeScalars.first else { return ch }
            if scalar.properties.generalCategory == .spaceSeparator { return " " }
            switch scalar.value {
            case 0x2014, 0x2015, 0x2E3A, 0x2E3B, 0xFE58: return "—"
            case 0x2012, 0x2013: return "–"
            case 0x2010, 0x2011, 0x2212, 0xFE63, 0xFF0D: return "-"
            default: return ch
            }
        })
    }

    /// First ASCII hyphen that works as a copula: any spacing around it —
    /// " - ", "-", " -", "- " ("Моє хобі-плавання.") — as long as both the
    /// phrase before and the value after are non-empty.
    private static func hyphenCopulaRange(in rest: Substring) -> Range<String.Index>? {
        guard let range = rest.range(of: "-") else { return nil }
        let before = rest[rest.startIndex..<range.lowerBound].trimmingCharacters(in: .whitespaces)
        let after = rest[range.upperBound...].trimmingCharacters(in: .whitespaces)
        return before.isEmpty || after.isEmpty ? nil : range
    }

    private static func copulaSubjectAndValueAnchored(in rawText: String, subjects: [String], dash: Bool) -> (phrase: String, value: String)? {
        let text = normalizedForCopula(rawText)
        let lower = text.lowercased()
        guard let subject = subjects.first(where: { lower.hasPrefix($0 + " ") }) else { return nil }
        let rest = text[text.index(text.startIndex, offsetBy: subject.count + 1)...]

        let separatorRange: Range<String.Index>?
        if dash {
            separatorRange = rest.range(of: "—") ?? rest.range(of: "–") ?? hyphenCopulaRange(in: rest)
        } else {
            separatorRange = rest.range(of: " is ", options: .caseInsensitive) ?? rest.range(of: " are ", options: .caseInsensitive)
        }
        guard let separatorRange else { return nil }

        let phrase = rest[rest.startIndex..<separatorRange.lowerBound].trimmingCharacters(in: .whitespaces)
        let value = rest[separatorRange.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !phrase.isEmpty, !value.isEmpty, phrase.count <= 40 else { return nil }
        guard !relationalSubjects.contains(where: { phrase.lowercased().contains($0) }) else { return nil }

        return (phrase, value)
    }

    static func isFiller(_ lower: String) -> Bool {
        let fillers = ["thanks", "thank you", "ok", "okay", "cool", "nice", "great", "got it", "sounds good",
                       "hello", "hi", "hey", "good morning", "good night", "lol", "haha", "yes", "no", "sure",
                       "never mind", "nvm", "test", "testing",
                       "дякую", "дуже дякую", "дякую тобі", "привіт", "вітаю", "добрий день", "доброго ранку",
                       "добрий вечір", "на добраніч", "гаразд", "добре", "зрозуміло", "так", "ні", "клас",
                       "супер", "тест", "тестування"]
        let stripped = lower.trimmingCharacters(in: CharacterSet(charactersIn: " .!?,"))
        return fillers.contains(stripped) || stripped.count < 4
    }

    // MARK: - Temporal heuristics

    /// "this week / today / right now / tomorrow / until Friday" ⇒ this is
    /// working context, not a permanent fact. Returns the category to
    /// actually use plus an expiry.
    /// "Today"-scoped — expires the next day, so a fact stated today ("I
    /// have a conference today.") is current only through today.
    static let shortHorizonMarkers = [
        "today", "right now", "this morning", "this afternoon", "tonight", "at the moment", "currently",
        "сьогодні", "зараз", "цього ранку", "сьогодні вранці", "сьогодні ввечері", "цього вечора", "наразі",
    ]
    /// "This week"-scoped, and a same-order-of-magnitude "tomorrow"/"next
    /// week" bucket — there's no dedicated future-event lifecycle yet (a
    /// future fact isn't "current" until its day arrives either), so a
    /// same-week expiry is the closest honest approximation without
    /// building that out in this phase.
    static let weekHorizonMarkers = [
        "this week", "for the week", "until friday", "until monday", "next few days", "this sprint", "for now",
        "tomorrow", "next week",
        "цього тижня", "на цьому тижні", "найближчими днями", "цього спринту", "поки що",
        "завтра", "наступного тижня",
    ]
    static let monthHorizonMarkers = ["this month", "until the end of the month", "цього місяця", "до кінця місяця"]

    static func applyTemporalHeuristics(content: String, category: MemoryCategory, now: Date) -> (MemoryCategory, Date?) {
        let l = content.lowercased()
        let calendar = Calendar.current

        if shortHorizonMarkers.contains(where: l.contains) {
            return (.workingContext, calendar.date(byAdding: .day, value: 1, to: now))
        }
        if weekHorizonMarkers.contains(where: l.contains) {
            return (.workingContext, calendar.date(byAdding: .day, value: 7, to: now))
        }
        if monthHorizonMarkers.contains(where: l.contains) {
            return (.workingContext, calendar.date(byAdding: .day, value: 30, to: now))
        }
        return (category, nil)
    }

    // MARK: - Text shaping

    /// Light first-person → declarative rewrite so a memory reads correctly
    /// with no surrounding context. Deliberately conservative — it never
    /// invents facts, just tidies phrasing.
    static func canonicalize(_ text: String) -> String {
        var t = text.trimmingCharacters(in: CharacterSet(charactersIn: " .,!?;:"))
        if t.lowercased().hasPrefix("that ") { t = String(t.dropFirst(5)) }
        guard let first = t.first else { return t }
        t = String(first).uppercased() + t.dropFirst()
        if let last = t.last, !".!?".contains(last) { t += "." }
        return t
    }

    /// Capitalised words and quoted spans → entity tags for retrieval.
    static func entities(in text: String) -> [String] {
        var found: Set<String> = []
        // Quoted spans.
        for m in text.matches(of: /["'“”‘’]([^"'“”‘’]{2,40})["'“”‘’]/) {
            found.insert(String(m.1).lowercased())
        }
        // Capitalised tokens not at sentence start.
        let tokens = text.split(separator: " ")
        for (i, token) in tokens.enumerated() {
            let word = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:\"'()"))
            guard word.count >= 2, let f = word.first, f.isUppercase else { continue }
            if i == 0 && word.allSatisfy({ $0.isUppercase || $0.isLowercase }) && word.dropFirst().allSatisfy({ $0.isLowercase }) {
                continue // ordinary sentence-initial word
            }
            found.insert(word.lowercased())
        }
        return Array(found).sorted()
    }
}
