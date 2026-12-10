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
                              "i work as", "i'm a ", "im a ", "i am a ", "i'm an ", "im an ", "i am an ", "my role is", "my job is", "my timezone is",
                              "ich arbeite als ", "ich bin von beruf ", "pracuję jako ", "pracuje jako ", "z zawodu jestem ",
                              "мене звати", "мене звуть", "я живу в", "я живу у", "я мешкаю в", "я мешкаю у",
                              "я працюю в ", "я працюю у ", "я працюю на посаді", "моя посада —", "моя посада -", "мій часовий пояс"]
        if profileMarkers.contains(where: l.contains) || ProfileQuestionDetector.statementCarriesProfileFact(text) {
            return PassiveFact(content: text, category: .profile, importance: 0.65, rationale: "durable self-fact")
        }

        // Age ("I am 50 years old", "Мені 50 років") and origin ("I'm from
        // Ukraine") are single-valued self-facts. As `.profile` records a
        // correction ("I am 49…" → "I am 50…") is superseded by
        // `MemoryMerger`'s same-subject / different-number rule; as
        // `.conversationArchive` (where they used to land) both values stayed
        // active forever. A question never matches either shape.
        // Height / weight ("Я 170 см ростом", "Мій зріст — 170 см", "I am
        // 170 cm tall", "Ich wiege 80 kg") — single-valued body measurements
        // about the user, `.profile` so a correction supersedes the old
        // value (`MemoryMerger`). Checked before the general "my X is Y"
        // shape, which used to file "Мій зріст 170 см" under preferences.
        if PersonalSelfStatement.measurement(in: text) != nil {
            return PassiveFact(content: text, category: .profile, importance: 0.65, rationale: "durable self-fact (measurement)")
        }

        // Occupation in its bare form ("Я юрист", "Я — лікарка", "Я за фахом
        // юрист", "Я працюю юристом", "Я працював прокурором 10 років") and
        // the user's family ("У мене двоє дітей", "У мене немає дітей",
        // "I have two kids", "Ich habe zwei Kinder", "Mam dwoje dzieci").
        if PersonalSelfStatement.statesOccupation(text) || PersonalSelfStatement.family(in: text) != nil {
            return PassiveFact(content: text, category: .profile, importance: 0.65, rationale: "durable self-fact (occupation/family)")
        }

        if !text.hasSuffix("?"),
           PersonalSelfStatement.ageValue(in: text) != nil || PersonalSelfStatement.statesOrigin(text) {
            return PassiveFact(content: text, category: .profile, importance: 0.65, rationale: "durable self-fact (age/origin)")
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
            || isUnseparatedPossessiveStatement(text)
        guard matches else { return nil }
        // The stored fact is always the ORIGINAL sentence exactly as the
        // user said it — never just the matched phrase/value fragment.
        return PassiveFact(content: text, category: .preferences, importance: 0.5, rationale: "general possessive-attribute statement")
    }

    /// The SAME possessive self-statement with no separator at all — how
    /// speech recognition delivers it (G2: "Мій зріст 170 см", no dash, no
    /// punctuation) and how people often type it. Only the separator is
    /// optional; every other guard of the separated form still applies:
    /// anchored at the sentence start (optionally after one
    /// `leadingUpdateConnectors` word), a possessive subject, at least two
    /// words after it, no question word anywhere, and no relational noun
    /// ("Мій друг …") in the subject. No topic nouns — any attribute
    /// qualifies, exactly like the separated form.
    static func isUnseparatedPossessiveStatement(_ text: String) -> Bool {
        // Anchored like the separated form: the sentence itself must open
        // with a word — a quoted/pasted sentence («…», "…") is not the
        // user's own statement.
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).first?.isLetter == true else { return false }
        let words = normalizedForCopula(text).lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        var rest = words[...]
        if let first = rest.first, leadingUpdateConnectors.contains(first) { rest = rest.dropFirst() }
        guard let subject = rest.first, unseparatedPossessiveSubjects.contains(subject) else { return false }
        let tail = Array(rest.dropFirst())
        guard tail.count >= 2 else { return false }
        guard !tail.contains(where: { questionWords.contains($0) }) else { return false }
        let isRelational = tail.prefix(3).contains { word in
            relationalSubjects.contains { word == $0 || (word.hasPrefix($0) && word.count - $0.count <= 3) }
        }
        return !isRelational
    }

    /// Ukrainian only: Ukrainian states "my X is Y" with NO verb ("Мій зріст
    /// 170 см"), so the separator is the only copula marker — and speech
    /// recognition drops it. English always says the verb ("My height is
    /// 170 cm", already matched via " is "), so an English "my …" sentence
    /// without it is a verb sentence, not this shape.
    private static let unseparatedPossessiveSubjects: Set<String> = ["мій", "моя", "моє", "мої"]

    /// A question spoken without "?" (speech recognition adds none) must
    /// never read as a stated fact.
    private static let questionWords: Set<String> = [
        "що", "чому", "як", "коли", "де", "хто", "який", "яка", "яке", "які", "чи", "скільки", "навіщо", "куди", "звідки",
        "what", "why", "how", "when", "where", "who", "which",
    ]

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
        // A multi-sentence statement whose durable part has no time marker
        // ("I'm working on project Aurora. Its goal is X. Right now it's in
        // testing.") stays durable: one temporal sentence must not turn the
        // whole statement into one-day working context. A single sentence,
        // or one where every substantive sentence is time-scoped, is
        // classified exactly as before.
        if hasDurableSentence(content) {
            return (category, nil)
        }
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

    /// True when the content has more than one sentence and at least one
    /// substantive sentence (not filler, three or more words) carries none
    /// of the temporal markers above.
    private static func hasDurableSentence(_ content: String) -> Bool {
        let sentences = content
            .components(separatedBy: CharacterSet(charactersIn: ".!?;\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard sentences.count > 1 else { return false }
        let allMarkers = shortHorizonMarkers + weekHorizonMarkers + monthHorizonMarkers
        return sentences.contains { sentence in
            let lower = sentence.lowercased()
            let wordCount = lower.split(whereSeparator: { $0.isWhitespace }).count
            return wordCount >= 3 && !isFiller(lower) && !allMarkers.contains(where: lower.contains)
        }
    }

    // MARK: - Conversation archive (searchable context beyond extracted facts)

    /// The shapes `durableFact` recognizes are a deliberately narrow allow-
    /// list; most of what a user tells AI Chat — decisions and their
    /// reasons, plans, opinions, background, project details — matches none
    /// of them and would otherwise never become retrievable. Such a
    /// statement is kept as a `.conversationArchive` record: the user's own
    /// words with their source conversation/message, retrieved like any
    /// other memory (lexically, with recency) and rendered by the context
    /// builder as a past-conversation excerpt — never as a known fact.
    ///
    /// Called only after fact extraction produced nothing. Never archives a
    /// question, a memory command, filler, a secret, a retraction, a
    /// present-moment-only statement, or a fragment too short to carry
    /// context; memory-disabled and excluded conversations are
    /// rejected by the caller's own `extract` gates.
    static func archiveCandidate(for exchange: PersonalAIExchange) -> MemoryCandidate? {
        let text = exchange.userText.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = CommandInterpreter.normalize(text.lowercased())
        guard text.count >= 12,
              lower.split(whereSeparator: { $0.isWhitespace }).count >= 3,
              !isFiller(lower),
              !isQuestion(lower),
              !SecretDetector.containsSecret(text),
              !retractionMarkers.contains(where: lower.contains),
              !isMomentaryOnly(lower),
              CommandInterpreter().interpret(text).isEmpty
        else { return nil }
        return MemoryCandidate(
            record: MemoryRecord(
                category: .conversationArchive,
                scope: .global,
                canonicalContent: text,
                entities: entities(in: text),
                createdAt: exchange.timestamp,
                updatedAt: exchange.timestamp,
                confidence: 0.4,
                importance: 0.3,
                userConfirmed: false,
                sourceConversationIDs: [exchange.conversationID],
                sourceMessageIDs: exchange.userMessageID.map { [$0] } ?? []
            ),
            rationale: "conversation archive (no fact shape)",
            salience: 0.3
        )
    }

    /// "Капучино більше не моя улюблена кава." retracts an earlier fact.
    /// There is no retraction lifecycle yet, so archiving it would only put
    /// the retracted value back into context — left out instead.
    private static let retractionMarkers = ["більше не", "вже не", "no longer", "not anymore", "nicht mehr", "już nie"]

    /// "Зараз я п'ю капучино." — a present-moment state with nothing
    /// lasting in it; the temporal path above owns such statements.
    private static func isMomentaryOnly(_ lower: String) -> Bool {
        shortHorizonMarkers.contains(where: lower.contains) && !hasDurableSentence(lower)
    }

    /// A question asks for context; it never adds any. "?"-terminated, or
    /// opening with an interrogative word (EN/UK/DE/PL — STT output often
    /// has no punctuation).
    private static let interrogativeStarters = [
        "what", "why", "how", "when", "where", "who", "which", "do ", "does ", "did ", "is ", "are ", "can ", "could ",
        "що", "чому", "як", "коли", "де", "хто", "який", "яка", "яке", "які", "чи", "скільки", "навіщо", "куди", "звідки",
        "was ", "warum", "wie ", "wann", "wo ", "wer ", "welche",
        "co ", "czy", "jak ", "kiedy", "gdzie", "kto",
    ]
    private static func isQuestion(_ lower: String) -> Bool {
        if lower.hasSuffix("?") || PersonalQuestionShape.opensWithQuestionWord(lower) { return true }
        let firstWord = lower.split(whereSeparator: { $0.isWhitespace || $0.isPunctuation }).first.map(String.init) ?? ""
        return interrogativeStarters.contains { starter in
            starter.hasSuffix(" ") ? lower.hasPrefix(starter) : firstWord == starter
        }
    }

    // MARK: - Text shaping

    /// Light first-person → declarative rewrite so a memory reads correctly
    /// with no surrounding context. Deliberately conservative — it never
    /// invents facts, just tidies phrasing.
    /// A personal fact the user just STATED in this message ("Я 170 см
    /// ростом", "Мені 50 років", "Моє хобі — плавання") — the canonical text
    /// passive extraction will store, or `nil`. Pure: same gates and same
    /// `durableFact` shapes as `evaluate`'s passive branch, no store access.
    /// Lets the turn pipeline tell the reply generator about the fact BEFORE
    /// the reply is written; the write itself still happens once, after the
    /// reply, in the extraction stage. Only short, single-statement personal
    /// facts (`.profile`, `.preferences`) — a project decision or a dated
    /// event inside a longer message keeps its ordinary reply.
    static func statedPersonalFact(in text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 4, t.count <= 140, !t.hasSuffix("?"),
              !SecretDetector.containsSecret(t),
              CommandInterpreter().interpret(t).isEmpty,
              let fact = durableFact(in: t),
              [.profile, .preferences].contains(fact.category)
        else { return nil }
        let (category, _) = applyTemporalHeuristics(content: fact.content, category: fact.category, now: .now)
        guard [.profile, .preferences].contains(category) else { return nil }
        return canonicalize(fact.content)
    }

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

// MARK: - Single-valued self-statements (age / origin)

/// Deterministic parsers for two self-facts that people are asked about
/// constantly in a first conversation — age and origin — shared by
/// `HeuristicMemoryExtractor.durableFact` (classifies them `.profile`, so a
/// correction supersedes the old value) and `G2ListenerAnswerComposer`
/// (answers "How old are you?" from "I turned 50 this year" in EN/DE/PL/UK
/// with no language model). First-person statements only; never a question.
enum PersonalSelfStatement {

    /// The stated age, or `nil`. Values outside 1…120 are rejected so a
    /// stray number ("I am 300 km away") never becomes an age.
    static func ageValue(in text: String) -> Int? {
        let l = CommandInterpreter.normalize(text.lowercased())
        for pattern in agePatterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)),
                  match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: l),
                  let value = Int(l[range]), (1...120).contains(value)
            else { continue }
            return value
        }
        return nil
    }

    private static let agePatterns: [String] = [
        #"\b(\d{1,3})\s*(?:years?|yrs?)[\s-]*old\b"#,
        #"\bi(?:'m| am)\s+(\d{1,3})\s*(?:[.!,]|$)"#,
        #"\b(?:i\s+)?turned\s+(\d{1,3})\b"#,
        #"\bmy age is\s+(\d{1,3})\b"#,
        #"мені\s+(?:вже\s+|уже\s+)?(\d{1,3})\s*(?:рік|роки|років)?(?:\s|[.!,]|$)"#,
        #"(?:мені\s+)?виповнилос[яь]\s+(\d{1,3})\b"#,
        #"\b(\d{1,3})\s*jahre\s+alt\b"#,
        #"\bich bin\s+(\d{1,3})\s*(?:[.!,]|$)"#,
        #"\b(?:ich bin\s+)?(\d{1,3})\s+geworden\b"#,
        #"\bmam\s+(\d{1,3})\s*(?:lat|lata|rok)\b"#,
        #"\bskończył[ae]m\s+(\d{1,3})\b"#,
    ]

    /// `true` for "I'm from Ukraine", "Я з України", "Ich komme aus …",
    /// "Jestem z Polski" — a stated origin, not a travel plan.
    static func statesOrigin(_ text: String) -> Bool {
        let l = CommandInterpreter.normalize(text.lowercased())
        return originMarkers.contains { l.hasPrefix($0) || l.contains(" " + $0) || l.contains(", " + $0) }
    }

    // MARK: Occupation ("Я юрист")

    /// `true` for a Ukrainian statement of the user's own occupation:
    /// "Я юрист", "Я — лікарка", "Я за фахом юрист", "Я за професією
    /// вчителька", "Я працюю юристом", "Я працювала вчителькою 20 років",
    /// "Тепер я працюю менеджером". Anchored at the sentence start; never a
    /// question or a negation ("Я не юрист"). Bare "Я <word>" counts only for
    /// a bounded list of occupation stems — "Я втомився", "Я тут", "Я вдома"
    /// are not facts; after "працюю/працював(ла)" any noun in the
    /// instrumental case qualifies ("Я працюю кур'єром").
    static func statesOccupation(_ text: String) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") else { return false }
        let words = CommandInterpreter.normalize(text.lowercased())
            .components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty }
        var rest = words[...]
        if let first = rest.first, ["тепер", "зараз", "відтепер", "взагалі"].contains(first) { rest = rest.dropFirst() }
        guard rest.first == "я" else { return false }
        rest = rest.dropFirst()
        if rest.first == "за", let kind = rest.dropFirst().first, ["фахом", "професією", "освітою", "спеціальністю"].contains(kind) {
            rest = rest.dropFirst(2)
            return rest.first.map(isOccupationWord) ?? false
        }
        if let verb = rest.first, ["працюю", "працював", "працювала", "працювали"].contains(verb) {
            guard let noun = rest.dropFirst().first, !notOccupationInstrumentals.contains(noun) else { return false }
            return isOccupationWord(noun) || ["ом", "ем", "єм", "ою", "ею", "єю"].contains(where: noun.hasSuffix) && noun.count >= 5
        }
        return rest.first.map(isOccupationWord) ?? false
    }

    private static func isOccupationWord(_ word: String) -> Bool {
        occupationStems.contains { word.hasPrefix($0) && word.count - $0.count <= 4 }
    }

    /// Adverbs / pronouns that end like an instrumental noun ("Я працюю
    /// разом з Іваном", "Я працюю потім").
    private static let notOccupationInstrumentals: Set<String> = ["разом", "потім", "тим", "цим", "одним", "самим", "кожним", "цілим", "вечором", "ранком", "днем", "нічним"]

    private static let occupationStems: [String] = [
        "юрист", "адвокат", "прокурор", "суддя", "судд", "нотаріус", "слідч", "лікар", "медсестр", "медбрат", "стоматолог",
        "хірург", "психолог", "психотерапевт", "фармацевт", "ветеринар", "вчител", "учител", "викладач", "професор",
        "науков", "дослідник", "інженер", "програміст", "розробник", "тестувальник", "девелопер", "дизайнер", "архітектор",
        "бухгалтер", "економіст", "фінансист", "аналітик", "аудитор", "банкір", "менеджер", "директор", "підприємець",
        "бізнесмен", "маркетолог", "журналіст", "редактор", "письменни", "перекладач", "фотограф", "художни", "музикант",
        "актор", "актрис", "кухар", "офіціант", "водій", "пілот", "військов", "офіцер", "поліцейськ", "пожежник",
        "будівельник", "електрик", "механік", "сантехнік", "фермер", "продав", "консультант", "студент", "школяр",
        "пенсіонер", "тренер", "спортсмен", "кур'єр", "логіст", "адміністратор", "секретар", "рієлтор", "агроном",
    ]

    // MARK: Family ("У мене двоє дітей")

    /// Which relatives a statement is about — the subject of a single-valued
    /// family fact ("how many children I have").
    enum Family: String, Sendable { case children, sons, daughters, grandchildren, brothers, sisters, siblings }

    /// The user's own family composition: "У мене двоє дітей", "У мене є
    /// син", "У мене немає дітей", "Я маю двох доньок", "I have two kids",
    /// "I don't have children", "Ich habe zwei Kinder", "Mam dwoje dzieci",
    /// "Nie mam rodzeństwa". Anchored at the sentence start; never a
    /// question, never another person's family ("У мого брата двоє дітей").
    static func family(in text: String) -> Family? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") else { return nil }
        let l = CommandInterpreter.normalize(text.lowercased()).trimmingCharacters(in: .whitespaces)
        for (pattern, groups, exact) in familyPatterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)),
                  let range = Range(match.range(at: 1), in: l)
            else { continue }
            let noun = String(l[range])
            let group = groups.first { entry in
                entry.1.contains { exact ? noun == $0 : noun.hasPrefix($0) }
            }
            if let group { return group.0 }
        }
        return nil
    }

    /// After the relative: end of sentence, punctuation, or a conjunction —
    /// "У мене двоє дітей і собака", never "У мене син захворів".
    private static let end = #"(?=\s*$|\s*[.,!;:—–-]|\s+(?:і|та|й|а|але|and|but|und|aber|i|oraz|ale)\s)"#
    private static let ukCount = #"(?:\d{1,2}|один|одна|одне|одного|одну|двоє|троє|четверо|п'ятеро|шестеро|двох|трьох|чотирьох|п'ятьох|два|дві|три|чотири|п'ять|багато|кілька)"#
    private static let ukFamily: [(Family, [String])] = [
        (.children, ["діт", "дитин", "дітк", "діток"]), (.sons, ["син"]), (.daughters, ["дочк", "дочок", "доньк", "доньок", "дочір"]),
        (.grandchildren, ["онук", "онуч"]), (.brothers, ["брат"]), (.sisters, ["сестр", "сестер"]),
    ]
    /// English / German: whole words only ("kid" never matches "kidney").
    private static let enFamily: [(Family, [String])] = [
        (.grandchildren, ["grandchild", "grandchildren", "grandkid", "grandkids", "grandson", "grandsons", "granddaughter", "granddaughters"]),
        (.children, ["kid", "kids", "child", "children"]), (.sons, ["son", "sons"]), (.daughters, ["daughter", "daughters"]),
        (.brothers, ["brother", "brothers"]), (.sisters, ["sister", "sisters"]), (.siblings, ["sibling", "siblings"]),
    ]
    private static let deFamily: [(Family, [String])] = [
        (.grandchildren, ["enkel", "enkelkind", "enkelkinder", "enkelin", "enkelinnen"]), (.children, ["kind", "kinder"]),
        (.sons, ["sohn", "söhne"]), (.daughters, ["tochter", "töchter"]),
        (.brothers, ["bruder", "brüder"]), (.sisters, ["schwester", "schwestern"]), (.siblings, ["geschwister"]),
    ]
    private static let plFamily: [(Family, [String])] = [
        (.children, ["dzieci", "dziecko", "dzieciak"]), (.sons, ["syn"]), (.daughters, ["córk", "córek"]), (.grandchildren, ["wnu"]),
        (.brothers, ["brat", "braci"]), (.sisters, ["siostr", "sióstr"]), (.siblings, ["rodzeństw"]),
    ]
    private static let familyPatterns: [(String, [(Family, [String])], Bool)] = [
        (#"^(?:(?:тепер|зараз)\s+)?(?:у|в)\s+мене\s+(?:є\s+|немає\s+|нема\s+|вже\s+)?(?:"# + ukCount + #"\s+)?(?:маленьк\w+\s+|доросл\w+\s+|молодш\w+\s+|старш\w+\s+)?([а-яіїєґ']+)"# + end, ukFamily, false),
        (#"^(?:(?:тепер|зараз)\s+)?я\s+(?:не\s+)?маю\s+(?:"# + ukCount + #"\s+)?(?:маленьк\w+\s+|доросл\w+\s+|молодш\w+\s+|старш\w+\s+)?([а-яіїєґ']+)"# + end, ukFamily, false),
        (#"^(?:i\s+have|i've\s+got|ive\s+got|i\s+got|i\s+don't\s+have|i\s+do\s+not\s+have|i\s+dont\s+have)\s+(?:no\s+|a\s+|an\s+|one\s+|two\s+|three\s+|four\s+|five\s+|six\s+|any\s+|\d{1,2}\s+)?(?:little\s+|young\s+|grown\s+|older\s+|younger\s+|small\s+)?([a-z]+)"# + end, enFamily, true),
        (#"^ich\s+habe\s+(?:keine?n?\s+|eine?n?\s+|zwei\s+|drei\s+|vier\s+|fünf\s+|\d{1,2}\s+)?(?:kleine?n?\s+|erwachsene?n?\s+|jüngere?n?\s+|ältere?n?\s+)?([a-zäöüß]+)"# + end, deFamily, true),
        (#"^(?:nie\s+)?mam\s+(?:jedno|jednego|jedną|dwoje|troje|czworo|pięcioro|dwóch|dwie|dwa|trzy|cztery|\d{1,2})?\s*(?:małe\s+|dorosłe\s+|młodszego\s+|starszego\s+|młodszą\s+|starszą\s+)?([a-ząćęłńóśźż]+)"# + end, plFamily, false),
    ]

    /// Single-valued self-facts: a newer statement of the same kind replaces
    /// the older one however either was phrased (`MemoryMerger`). Occupation
    /// is deliberately NOT one — a person may hold two roles.
    static func singleValuedKind(in text: String) -> String? {
        if let m = measurement(in: text) { return "measurement.\(m.rawValue)" }
        if let f = family(in: text) { return "family.\(f.rawValue)" }
        return nil
    }

    // MARK: Recall — family questions, second-person restatement

    /// Which relatives a first-person question asks about — "Скільки в мене
    /// дітей?", "Чи є в мене діти?", "Do I have kids?", "How many children do
    /// I have?", "Habe ich Kinder?", "Ile mam dzieci?" → children (a son or a
    /// daughter answers a question about children too). `nil` for "Do you
    /// have kids?" (the other person asking the wearer) or another person's
    /// family ("Скільки дітей у брата?").
    static func askedFamily(in question: String) -> Set<Family>? {
        let l = CommandInterpreter.normalize(question.lowercased()).trimmingCharacters(in: .whitespaces)
        let words = l.components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'")).inverted).filter { !$0.isEmpty }
        let isQuestion = l.hasSuffix("?") || ["скільки", "чи", "how", "do", "have", "wie", "habe", "hab", "ile", "czy"].contains(words.first ?? "")
        guard isQuestion else { return nil }
        let firstPerson = [" у мене ", " в мене ", " я маю ", " маю я ", " do i have ", " have i got ", " have i ", " habe ich ", " hab ich ", " mam "]
            .contains { (" " + words.joined(separator: " ") + " ").contains($0) }
        guard firstPerson else { return nil }
        var asked: Family?
        for word in words {
            let groups: [(Family, [String], Bool)] = ukFamily.map { ($0.0, $0.1, false) } + plFamily.map { ($0.0, $0.1, false) }
                + enFamily.map { ($0.0, $0.1, true) } + deFamily.map { ($0.0, $0.1, true) }
            if let hit = groups.first(where: { g in g.1.contains { g.2 ? word == $0 : word.hasPrefix($0) } }) {
                asked = hit.0
                break
            }
        }
        guard let asked else { return nil }
        return asked == .children ? [.children, .sons, .daughters] : [asked]
    }

    /// A first-person occupation statement in any supported language —
    /// `statesOccupation` (Ukrainian) or one opening with an occupation
    /// marker ("I'm an engineer", "Ich arbeite als Anwalt", "Pracuję jako
    /// prawnik").
    static func isOccupationStatement(_ text: String) -> Bool {
        if statesOccupation(text) { return true }
        let l = CommandInterpreter.normalize(text.lowercased()).trimmingCharacters(in: .whitespaces)
        return ["i'm a ", "i'm an ", "i am a ", "i am an ", "i work as ", "ich arbeite als ", "ich bin von beruf ",
                "pracuję jako ", "pracuje jako ", "z zawodu jestem "].contains(where: l.hasPrefix)
    }

    /// The stored first-person statement said back to the user — "Я юрист."
    /// → "Ти юрист.", "Я працюю юристом." → "Ти працюєш юристом.", "У мене
    /// двоє дітей." → "У тебе двоє дітей.", "I have two kids." → "You have
    /// two kids.", "Ich habe zwei Kinder." → "Du hast zwei Kinder.", "Mam
    /// dwoje dzieci." → "Masz dwoje dzieci." Only the anchored opening is
    /// rewritten — the rest is the user's own words. `nil` when the
    /// statement opens with none of these (callers then quote it).
    static func restatedToUser(_ content: String) -> (text: String, language: HeuristicPersonalAIModelProvider.ResponseLanguage)? {
        let trimmed = content.trimmingCharacters(in: .whitespaces)
        let normalized = CommandInterpreter.normalize(trimmed)
        let lower = normalized.lowercased()
        let rules: [(String, String, HeuristicPersonalAIModelProvider.ResponseLanguage)] = [
            ("тепер у мене ", "Тепер у тебе ", .uk), ("тепер в мене ", "Тепер у тебе ", .uk), ("у мене ", "У тебе ", .uk), ("в мене ", "У тебе ", .uk),
            ("я не маю ", "Ти не маєш ", .uk), ("я маю ", "Ти маєш ", .uk),
            ("тепер я працюю ", "Тепер ти працюєш ", .uk), ("зараз я працюю ", "Зараз ти працюєш ", .uk), ("я працюю ", "Ти працюєш ", .uk),
            ("я працював ", "Ти працював ", .uk), ("я працювала ", "Ти працювала ", .uk), ("я ", "Ти ", .uk),
            ("i don't have ", "You don't have ", .en), ("i do not have ", "You do not have ", .en), ("i've got ", "You've got ", .en),
            ("i have ", "You have ", .en), ("i'm ", "You're ", .en), ("i am ", "You are ", .en), ("i work as ", "You work as ", .en),
            ("ich habe ", "Du hast ", .de), ("ich arbeite als ", "Du arbeitest als ", .de), ("ich bin von beruf ", "Du bist von Beruf ", .de),
            ("nie mam ", "Nie masz ", .pl), ("mam ", "Masz ", .pl), ("pracuję jako ", "Pracujesz jako ", .pl), ("pracuje jako ", "Pracujesz jako ", .pl),
            ("z zawodu jestem ", "Z zawodu jesteś ", .pl),
        ]
        for (prefix, replacement, language) in rules where lower.hasPrefix(prefix) {
            var rest = String(normalized.dropFirst(prefix.count))
            if !".!".contains(rest.last ?? " ") { rest += "." }
            return (replacement + rest, language)
        }
        return nil
    }

    /// Which kind of self-fact a statement is — age, origin, occupation,
    /// family, measurement — or `nil`. Two statements of DIFFERENT kinds are
    /// never an update of one another ("Я працював прокурором 10 років" must
    /// not supersede "Мені 50 років" just because both say "років").
    static func selfFactKind(in text: String) -> String? {
        if let kind = singleValuedKind(in: text) { return kind }
        if ageValue(in: text) != nil { return "age" }
        if statesOccupation(text) { return "occupation" }
        if statesOrigin(text) { return "origin" }
        return nil
    }

    /// A body measurement the user states about themself.
    enum Measurement: String, Sendable { case height, weight }

    /// `.height` for "Я 170 см ростом", "Я ростом 170 см", "Мій зріст — 170
    /// см", "У мене зріст 170", "I am 170 cm tall", "My height is 170",
    /// "Ich bin 170 cm groß", "Mam 170 cm wzrostu"; `.weight` for "Я важу
    /// 80 кг", "I weigh 80 kg", "Ich wiege 80 kg", "Ważę 80 kg". Never a
    /// question, never another person's measurement ("Мій брат має зріст
    /// 180 см"), always with a 2–3 digit value.
    static func measurement(in text: String) -> Measurement? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?"),
              !MemorySubject.isAboutSomeoneElse(text)
        else { return nil }
        let l = CommandInterpreter.normalize(text.lowercased())
        func matches(_ patterns: [String]) -> Bool {
            patterns.contains { pattern in
                guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
                return regex.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)) != nil
            }
        }
        if matches(heightPatterns) { return .height }
        if matches(weightPatterns) { return .weight }
        return nil
    }

    /// The measurement a question asks about the user themself — "Якого
    /// я зросту?", "Який у мене зріст?", "How tall am I?", "Wie groß bin
    /// ich?", "Ile mam wzrostu?" → `.height`; "Скільки я важу?", "How much
    /// do I weigh?", "Wie viel wiege ich?", "Ile ważę?" → `.weight`. Never
    /// a second-person question ("How tall are you?" is the other person
    /// asking the wearer — Live Assistant's business).
    static func askedMeasurement(in question: String) -> Measurement? {
        let l = CommandInterpreter.normalize(question.lowercased())
        func matches(_ patterns: [String]) -> Bool {
            patterns.contains { pattern in
                guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
                return regex.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)) != nil
            }
        }
        if matches(heightQuestions) { return .height }
        if matches(weightQuestions) { return .weight }
        return nil
    }

    private static let heightQuestions: [String] = [
        #"(?:^|[\s,.])якого\s+я\s+(?:зросту|росту)"#,
        #"(?:^|[\s,.])я\s+якого\s+(?:зросту|росту)"#,
        #"(?:^|[\s,.])(?:який|яким\s+є)\s+(?:у\s+мене\s+|в\s+мене\s+|мій\s+)?(?:зріст|ріст)"#,
        #"(?:^|[\s,.])(?:скільки|який)\s+(?:у\s+мене|в\s+мене)\s+(?:зросту|зріст|ріст)"#,
        #"(?:^|[\s,.])(?:мій|у\s+мене|в\s+мене)\s+(?:зріст|ріст)\s*\?"#,
        #"\bhow\s+tall\s+am\s+i\b"#,
        #"\bwhat(?:'s|\s+is)\s+my\s+height\b"#,
        #"\bwie\s+groß\s+bin\s+ich\b"#,
        #"\bwas\s+ist\s+meine\s+(?:körper)?größe\b"#,
        #"\bile\s+mam\s+wzrostu\b"#,
        #"\bjaki\s+(?:jest\s+)?mój\s+wzrost\b"#,
        #"\bjakiego\s+jestem\s+wzrostu\b"#,
    ]
    private static let weightQuestions: [String] = [
        #"(?:^|[\s,.])скільки\s+я\s+важу"#,
        #"(?:^|[\s,.])яка\s+(?:у\s+мене\s+|в\s+мене\s+|моя\s+)?вага"#,
        #"\bhow\s+much\s+do\s+i\s+weigh\b"#,
        #"\bwhat(?:'s|\s+is)\s+my\s+weight\b"#,
        #"\bwie\s*viel\s+wiege\s+ich\b"#,
        #"\bwas\s+ist\s+mein\s+gewicht\b"#,
        #"(?:^|[\s,.])ile\s+ważę"#,
        #"\bjaka\s+(?:jest\s+)?moja\s+waga\b"#,
    ]

    /// The value of a stored measurement statement: "Я 170 см ростом" →
    /// ("170", .centimetres); "Мій зріст 170" → ("170", nil). `nil` when the
    /// record states no 2–3 digit value.
    enum MeasurementUnit: Sendable { case centimetres, kilograms }
    static func measuredValue(in canonicalContent: String) -> (number: String, unit: MeasurementUnit?)? {
        let l = canonicalContent.lowercased()
        guard let regex = try? NSRegularExpression(pattern: #"(\d{2,3})(?:\s*(см|cm|сантиметр\w*|centimet\w*|zentimeter|кг|kg|кілограм\w*|kilo\w*))?"#),
              let match = regex.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)),
              let numberRange = Range(match.range(at: 1), in: l)
        else { return nil }
        let unitText = Range(match.range(at: 2), in: l).map { String(l[$0]) } ?? ""
        let unit: MeasurementUnit? = ["см", "cm", "сант", "centi", "zenti"].contains(where: unitText.hasPrefix) ? .centimetres
            : ["кг", "kg", "кіло", "kilo"].contains(where: unitText.hasPrefix) ? .kilograms : nil
        return (String(l[numberRange]), unit)
    }

    private static let dash = #"\s*[—–:-]?\s*"#
    private static let heightPatterns: [String] = [
        #"(?:^|[\s,.])я\s+(?:маю\s+)?\d{2,3}\s*(?:см|сантиметр\w*)\s+(?:ростом|зростом|зросту)"#,
        #"(?:^|[\s,.])я\s+(?:ростом|зростом)\s+\d{2,3}"#,
        #"(?:^|[\s,.])(?:мій|у мене|в мене)\s+(?:зріст|ріст)"# + dash + #"\d{2,3}"#,
        #"(?:^|[\s,.])(?:зріст|ріст)\s+(?:у|в)\s+мене"# + dash + #"\d{2,3}"#,
        #"\bi(?:'m| am)\s+\d{2,3}\s*(?:cm|centimet(?:er|re)s?)\b"#,
        #"\bmy height is\s+\d{2,3}"#,
        #"\bich bin\s+\d{2,3}\s*(?:cm|zentimeter)\b"#,
        #"\bmeine (?:körper)?größe (?:ist|beträgt)\s+\d{2,3}"#,
        #"\bmam\s+\d{2,3}\s*cm\b"#,
        #"\bmój wzrost (?:to|wynosi)\s+\d{2,3}"#,
        #"\bmierzę\s+\d{2,3}"#,
    ]
    private static let weightPatterns: [String] = [
        #"(?:^|[\s,.])я\s+важу\s+\d{2,3}"#,
        #"(?:^|[\s,.])(?:моя|у мене|в мене)\s+вага"# + dash + #"\d{2,3}"#,
        #"(?:^|[\s,.])вага\s+(?:у|в)\s+мене"# + dash + #"\d{2,3}"#,
        #"\bi weigh\s+\d{2,3}"#,
        #"\bmy weight is\s+\d{2,3}"#,
        #"\bich wiege\s+\d{2,3}"#,
        #"\bmein gewicht (?:ist|beträgt)\s+\d{2,3}"#,
        #"(?:^|[\s,.])ważę\s+\d{2,3}"#,
        #"\bmoja waga (?:to|wynosi)\s+\d{2,3}"#,
    ]

    static let originMarkers: [String] = [
        "i'm from ", "i am from ", "i'm originally from ", "i am originally from ", "i come from ",
        "я з ", "я із ", "я родом з", "я родом із",
        "ich komme aus ", "ich bin aus ", "ich stamme aus ",
        "jestem z ", "pochodzę z ", "pochodze z ",
    ]
}
