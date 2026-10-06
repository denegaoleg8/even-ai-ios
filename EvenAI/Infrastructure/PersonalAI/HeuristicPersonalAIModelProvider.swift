import Foundation

/// Deterministic, no-AI-framework `PersonalAIModelProviding` — the tier that
/// always works, on any device, offline. It does not "chat" fluently, but it
/// **actively uses the retrieved context**: it connects the user's message
/// to known project/person context, reflects any relevant memory, respects
/// rules and style, and asks a concrete follow-up. It never emits the empty
/// acknowledgements the product brief calls out ("thanks for sharing").
///
/// This exists so Personal AI Chat is useful on a device without Apple
/// Intelligence, and so the whole pipeline is testable without a model.
///
/// ## Two physical regressions fixed here
///
/// 1. **"Given that <memory>" / user-identity confusion.** Retrieved memory
///    is stored in first person, exactly as the user said it ("my name is
///    Oleg" — see `HeuristicMemoryExtractor.canonicalize`, which only fixes
///    punctuation/capitalization, never the grammatical person). The old
///    code spliced that raw string directly into the assistant's own
///    sentence ("Given that my name is Oleg…"), which reads as the
///    ASSISTANT claiming to be named Oleg — a real, reported bug, not a
///    hypothetical one. The fix is NOT string-stripping the output; it is
///    quoting the memory as something the user *said*
///    (`attributedQuote(_:language:)`), which is unambiguous in any
///    language without needing per-language grammar rewriting, and applies
///    uniformly to any memory category (profile, preferences, projects,
///    people, knowledge) — never hard-coded to a name or to Ukrainian.
/// 2. **Ukrainian question, English answer.** `directProfileAnswer`'s
///    templates were hard-coded English literals with no language
///    awareness at all. Fixed by detecting the current message's language
///    (`detectedResponseLanguage`, local/deterministic, no network, no
///    model) and selecting the matching template set
///    (`ProfileSentence.text(for:language:value:)`) — English stays the
///    default when nothing else is detected, so untouched behavior is
///    unchanged for English input.
struct HeuristicPersonalAIModelProvider: PersonalAIModelProviding {

    init() {}

    func generate(_ request: PersonalAIGenerationRequest) async throws -> PersonalAIGenerationResult {
        let context = request.personalContext
        let message = request.userMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let language = Self.explicitLanguageOverride(context) ?? Self.detectedResponseLanguage(message)

        guard !message.isEmpty else {
            return PersonalAIGenerationResult(text: Self.text(.emptyMessagePrompt, language), provider: .heuristic, usedPersonalization: false)
        }

        // 0. A bare greeting gets a natural greeting back — never memory
        //    scaffolding, never the generic "decide what outcome you want"
        //    fallback. Checked before anything else touches retrieved
        //    context, so a greeting can never anchor on a memory at all.
        if Self.isBareGreeting(message) {
            return PersonalAIGenerationResult(text: Self.text(.greeting, language), provider: .heuristic, usedPersonalization: false)
        }

        // 1. Direct answer to a stored profile / identity question ("what is
        //    my name?"). No cloud model, no Apple Intelligence. If the fact
        //    isn't on file we do NOT fabricate one — fall through to the
        //    normal safe behaviour.
        let asks = ProfileQuestionDetector().aspects(in: message)
        if !asks.isEmpty, !context.memoryDisabled {
            let profileFacts = context.relevantMemories.filter { $0.category == .profile }
            if let answer = Self.directProfileAnswer(asks: asks, facts: profileFacts, language: language) {
                return PersonalAIGenerationResult(text: answer, provider: .heuristic, usedPersonalization: true)
            }
        }

        var lines: [String] = []
        var usedPersonalization = false

        // 2. Connect to the most relevant project / person / memory — but
        //    only *anchor* the reply on a memory that genuinely touches THIS
        //    message. A memory that retrieval carried in on weaker signals
        //    (recent-conversation continuity, category prior) must not
        //    become the opening clause of an unrelated answer.
        //
        //    The project/person branches name a record, never quote it
        //    verbatim, so they carry no first-person-attribution risk. The
        //    general-memory branch DOES quote raw stored content, so it is
        //    the one that must attribute the quote to the user explicitly
        //    (`attributedQuote`) rather than splice it into the assistant's
        //    own voice.
        if let project = context.relevantProjects.first, Self.connectsToMessage(project, message) {
            lines.append(Self.text(.relatedToProject, language, value: Self.shortRef(project.canonicalContent)))
            usedPersonalization = true
        } else if let person = context.relevantPeople.first, Self.connectsToMessage(person, message) {
            lines.append(Self.text(.aboutPerson, language, value: Self.shortRef(person.canonicalContent)))
            usedPersonalization = true
        } else if let memory = context.relevantMemories.first, Self.connectsToMessage(memory, message) {
            lines.append(Self.attributedQuote(memory.canonicalContent, language: language))
            usedPersonalization = true
        } else if let topic = PersonalQuestionShape.selfQuestionTopic(message),
                  let candidate = Self.extractableSelfFact(from: context.relevantMemories, topic: topic) {
            // Cross-language self-question (physical report: "Моє хобі —
            // плавання." stored in one AI Chat session, "What is my
            // hobby?" asked in a NEW English session — retrieval now
            // admits the fact via `MemoryRetriever`'s own `.personalChat`
            // fallback, see that type's own doc comment, but THIS
            // (heuristic, no-NLU) tier's ordinary `connectsToMessage`
            // re-check above is itself purely lexical and would reject the
            // exact same cross-language pair a SECOND time — the tier
            // physically confirmed to answer whenever FoundationModels/
            // remote are unavailable would otherwise fall straight to the
            // generic `.howIdApproach` filler below, exactly matching the
            // reported physical symptom.
            //
            // `context.relevantMemories` can also hold records admitted for
            // other reasons (e.g. recent-conversation continuity), so this
            // tier — which states whatever it picks as a fact — only uses a
            // record whose own subject IS the question's topic
            // (`PersonalTopicMatch`, the same check `MemoryRetriever`'s
            // `.personalChat` fallback applies): "What is my job?" never
            // gets the hobby value. `extractableSelfFact` reuses the SAME
            // value extractor the fact was stored with
            // (`HeuristicMemoryExtractor.copulaValue`) — never a new
            // extraction mechanism, never a keyword table. The VALUE
            // itself is presented as-is (this tier has no translation
            // capability — only a real model, FoundationModels or remote,
            // can render it in the question's own language); it is never
            // invented, never paraphrased.
            lines.append(Self.text(.onFile, language, value: candidate))
            usedPersonalization = true
        }

        // 3. Reflect an earlier conversation if one is relevant — same
        //    attribution requirement as above, since a historical excerpt is
        //    raw past conversation text and can equally be first person.
        if let excerpt = context.historicalExcerpts.first {
            lines.append(Self.text(.raisedBefore, language, value: excerpt.text))
            usedPersonalization = true
        }

        // 4. Substantive body — echo the ask and offer a direction.
        if Self.isQuestion(message) {
            lines.append(Self.text(.howIdApproach, language, value: Self.trimForQuote(message)))
        } else if !usedPersonalization {
            lines.append(Self.text(.decideOutcome, language))
        } else {
            lines.append(Self.text(.whatsGoingWrong, language))
        }

        var text = lines.joined(separator: " ")
        text = Self.applyStyle(text, context: context)
        text = Self.applyRulesAndAvoidances(text, context: context)

        return PersonalAIGenerationResult(
            text: text,
            provider: .heuristic,
            usedPersonalization: usedPersonalization || !context.activeRules.isEmpty
        )
    }

    // MARK: - Response language

    /// The languages the heuristic provider fully localizes. English is the
    /// existing default and the fallback when nothing else is detected —
    /// untouched behavior for English input.
    enum ResponseLanguage: Sendable { case en, uk, de, pl }

    /// An explicit language request surfaced through the user's own rules
    /// ("Reply in Ukrainian.") wins over auto-detection — "unless the user
    /// explicitly requests another language or an applicable rule/
    /// preference overrides it." Deliberately a small, literal phrase match
    /// (mirrors `applyStyle`'s existing "keep it short" substring check),
    /// not free-text parsing.
    static func explicitLanguageOverride(_ context: PersonalAIContext) -> ResponseLanguage? {
        let s = context.styleInstructions.lowercased()
        if s.contains("reply in ukrainian") || s.contains("відповідай українською") { return .uk }
        if s.contains("reply in english") || s.contains("відповідай англійською") { return .en }
        if s.contains("reply in german") || s.contains("antworte auf deutsch") { return .de }
        if s.contains("reply in polish") || s.contains("odpowiadaj po polsku") { return .pl }
        return nil
    }

    /// Default: respond in the language of the CURRENT message. Local,
    /// deterministic, no network/model call. Cyrillic script is an
    /// unambiguous, cheap signal for Ukrainian (no other supported language
    /// uses it); German/Polish are disambiguated among Latin-script input by
    /// a small set of characteristic function words/diacritics; anything
    /// else defaults to English — today's existing behavior, unchanged.
    static func detectedResponseLanguage(_ message: String) -> ResponseLanguage {
        let l = message.lowercased()
        if l.unicodeScalars.contains(where: { (0x0400...0x04FF).contains($0.value) }) { return .uk }
        let polishSignal = l.unicodeScalars.contains { "ąćęłńóśźż".unicodeScalars.contains($0) }
            || ["jak ", "jestem", "czym", "gdzie", "się", "sie ", "moje ", "mój "].contains(where: l.contains)
        if polishSignal { return .pl }
        let germanSignal = l.unicodeScalars.contains { "äöüß".unicodeScalars.contains($0) }
            || ["ich ", "wie ", "wer ", "bin ", "mein", "heiße", "heisse"].contains(where: l.contains)
        if germanSignal { return .de }
        return .en
    }

    /// Photo Phase B: the honest, localized notice shown when a message
    /// carries an image attachment — no provider in this app understands
    /// images yet (Phase C wires a real multimodal remote tier). Reuses
    /// `detectedResponseLanguage` so this notice is worded in the SAME
    /// language the rest of a reply would be, rather than duplicating a
    /// second language-detection implementation. Never claims the image was
    /// looked at — see the type doc comment's "never hallucinate" discipline
    /// applied to a new situation, not just the memory-leak fix it was
    /// originally written for.
    static func photoReceivedNotice(forMessageLanguage message: String) -> String {
        text(.photoReceivedNoAnalysisYet, detectedResponseLanguage(message))
    }

    private static let bareGreetings: Set<String> = [
        "hi", "hello", "hey", "yo",
        "привіт", "вітаю", "добрий день", "доброго дня", "добрий вечір",
        "hallo", "servus",
        "cześć", "czesc", "dzień dobry", "dzien dobry",
    ]

    /// True only when the ENTIRE (trimmed) message is a greeting — never a
    /// prefix match, so "Привіт, як мене звати?" still reaches the profile-
    /// question path rather than being swallowed as a bare greeting.
    static func isBareGreeting(_ message: String) -> Bool {
        let normalized = message.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: " .,!?;:"))
        return bareGreetings.contains(normalized)
    }

    /// Quotes stored content as something the user said, rather than
    /// splicing it into the assistant's own voice — the actual fix for
    /// "Given that <first-person memory>" and the "my name is Oleg as if
    /// the assistant said it" identity confusion. A direct quote correctly
    /// retains its own original pronouns with no grammar rewriting needed,
    /// so this generalizes to any memory category, any stored phrasing, any
    /// language — nothing here is specific to names or to Ukrainian.
    static func attributedQuote(_ content: String, language: ResponseLanguage) -> String {
        Self.text(.mentionedBefore, language, value: content)
    }

    /// The value of the first ALREADY-RETRIEVED "my <subject> — <value>"
    /// memory whose subject is the question's own `topic`
    /// (`PersonalTopicMatch`) — never merely the first/newest fact that has
    /// some value. `nil` when no retrieved record is about that topic —
    /// callers must fall through to the generic path, never fabricate a
    /// value or substitute a different fact.
    static func extractableSelfFact(from memories: [MemoryRecord], topic: [String]) -> String? {
        for memory in memories where PersonalTopicMatch.factSubject(of: memory.canonicalContent, matches: topic) {
            if let value = HeuristicMemoryExtractor.copulaValue(in: memory.canonicalContent) {
                return value
            }
        }
        return nil
    }

    // MARK: - Direct profile answers

    /// Answers a profile question from the retrieved `.profile` facts, in
    /// the language of the question. Returns `nil` when nothing on file
    /// matches — the caller must not invent a value.
    static func directProfileAnswer(asks: Set<ProfileAspect>, facts: [MemoryRecord], language: ResponseLanguage) -> String? {
        guard !facts.isEmpty else { return nil }
        var parts: [String] = []

        // Name family — answered from ONE parsed name fact so "full name",
        // "first name" and "surname" stay consistent and the complete stored
        // value is never lost.
        let nameAsks = asks.intersection(ProfileQuestionDetector.nameAspects)
        if !nameAsks.isEmpty, let parsed = nameFact(in: facts, asked: asks) {
            for aspect in [ProfileAspect.fullName, .name, .firstName, .lastName] where nameAsks.contains(aspect) {
                switch aspect {
                case .fullName:  parts.append(Self.text(.fullNameIs, language, value: parsed.full))
                case .name:      parts.append(Self.text(.nameIs, language, value: parsed.full))
                case .firstName: parts.append(Self.text(.firstNameIs, language, value: parsed.first))
                case .lastName:
                    if let last = parsed.last { parts.append(Self.text(.lastNameIs, language, value: last)) }
                    else { parts.append(Self.text(.noSurnameOnFile, language, value: parsed.full)) }
                default: break
                }
            }
        }

        // Deterministic order so a multi-aspect question reads sensibly.
        for aspect in [ProfileAspect.occupation, .location, .language] where asks.contains(aspect) {
            guard let fact = factMatching(aspect, in: facts) ?? soleFact(facts, whenAsking: asks) else { continue }
            let value = valueFor(aspect, in: fact.canonicalContent)
            switch aspect {
            case .location:   parts.append(value.map { Self.text(.locationIs, language, value: $0) } ?? onFile(fact, language: language))
            case .occupation: parts.append(value.map { Self.text(.occupationIs, language, value: $0) } ?? onFile(fact, language: language))
            case .language:   parts.append(value.map { Self.text(.languageIs, language, value: $0) } ?? onFile(fact, language: language))
            default: break
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The one parsed name fact to answer from: the fact carrying the most
    /// specific name marker, else the sole stored profile fact. `nil` when
    /// nothing on file is a name.
    private static func nameFact(in facts: [MemoryRecord], asked: Set<ProfileAspect>) -> ProfileQuestionDetector.ParsedName? {
        let candidate = facts.first { ProfileQuestionDetector.parseName(fromFactContent: $0.canonicalContent) != nil }
            ?? soleFact(facts, whenAsking: asked)
        return candidate.flatMap { ProfileQuestionDetector.parseName(fromFactContent: $0.canonicalContent) }
    }

    private static func onFile(_ fact: MemoryRecord, language: ResponseLanguage) -> String {
        Self.text(.onFile, language, value: shortRef(fact.canonicalContent))
    }

    /// The single profile fact to fall back to when only one aspect is asked
    /// and there is exactly one profile fact stored.
    private static func soleFact(_ facts: [MemoryRecord], whenAsking asks: Set<ProfileAspect>) -> MemoryRecord? {
        (asks.count == 1 && facts.count == 1) ? facts.first : nil
    }

    private static func factMatching(_ aspect: ProfileAspect, in facts: [MemoryRecord]) -> MemoryRecord? {
        let markers = ProfileQuestionDetector.storageMarkers(for: aspect)
        return facts.first { fact in
            let l = CommandInterpreter.normalize(fact.canonicalContent.lowercased())
            return markers.contains(where: l.contains)
        }
    }

    /// Best-effort extraction of the value that follows a storage marker,
    /// mapping the match back onto the original-cased string. This reads
    /// the STORED fact's own language (whichever it was captured in), not
    /// the question's language — the question's language only selects which
    /// sentence template wraps this value (see `text(_:_:value:)`).
    static func valueFor(_ aspect: ProfileAspect, in content: String) -> String? {
        let lower = CommandInterpreter.normalize(content.lowercased())
        for marker in ProfileQuestionDetector.storageMarkers(for: aspect) {
            guard let r = lower.range(of: marker) else { continue }
            let offset = lower.distance(from: lower.startIndex, to: r.upperBound)
            guard offset <= content.count else { continue }
            let start = content.index(content.startIndex, offsetBy: offset)
            var rest = String(content[start...])
                .trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?;:—–-\"'"))
            // Drop a leading connector word ("є", "is", "to", "a", "an", "als").
            for connector in ["is ", "a ", "an ", "als ", "to ", "як ", "є "] where rest.lowercased().hasPrefix(connector) {
                rest = String(rest.dropFirst(connector.count))
            }
            rest = rest.trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?;:—–-\"'"))
            guard !rest.isEmpty, rest.count <= 60 else { return rest.isEmpty ? nil : String(rest.prefix(60)) }
            return rest
        }
        return nil
    }

    // MARK: - Sentence templates (EN default; UK fully covered; DE/PL cover
    // the profile/identity answers explicitly required to work cross-
    // lingually — see the type doc comment).

    private enum Sentence {
        case emptyMessagePrompt, greeting
        case relatedToProject, aboutPerson, mentionedBefore, raisedBefore
        case howIdApproach, decideOutcome, whatsGoingWrong
        case nameIs, fullNameIs, firstNameIs, lastNameIs, noSurnameOnFile
        case locationIs, occupationIs, languageIs, onFile
        case photoReceivedNoAnalysisYet
    }

    private static func text(_ sentence: Sentence, _ language: ResponseLanguage, value: String = "") -> String {
        switch (sentence, language) {
        case (.emptyMessagePrompt, .uk): return "Про що хочеш поговорити?"
        case (.emptyMessagePrompt, .de): return "Worüber möchtest du sprechen?"
        case (.emptyMessagePrompt, .pl): return "O czym chcesz porozmawiać?"
        case (.emptyMessagePrompt, .en): return "What would you like to talk about?"

        case (.greeting, .uk): return "Привіт! Чим можу допомогти?"
        case (.greeting, .de): return "Hallo! Womit kann ich helfen?"
        case (.greeting, .pl): return "Cześć! W czym mogę pomóc?"
        case (.greeting, .en): return "Hi! What can I help you with?"

        case (.relatedToProject, .uk): return "Це схоже на \(value)."
        case (.relatedToProject, .de): return "Das scheint mit \(value) zusammenzuhängen."
        case (.relatedToProject, .pl): return "To wygląda na powiązane z \(value)."
        case (.relatedToProject, .en): return "This looks related to \(value)."

        case (.aboutPerson, .uk): return "Щодо \(value):"
        case (.aboutPerson, .de): return "Zu \(value):"
        case (.aboutPerson, .pl): return "Odnośnie \(value):"
        case (.aboutPerson, .en): return "On \(value):"

        case (.mentionedBefore, .uk): return "Ти раніше казав(ла): «\(value)»"
        case (.mentionedBefore, .de): return "Du hast schon einmal erwähnt: „\(value)“"
        case (.mentionedBefore, .pl): return "Wspominałeś/aś wcześniej: „\(value)”"
        case (.mentionedBefore, .en): return "You've mentioned before: \u{201C}\(value)\u{201D}"

        case (.raisedBefore, .uk): return "Ти вже піднімав(ла) щось схоже — «\(value)» Це продовження тієї теми?"
        case (.raisedBefore, .de): return "Du hattest schon etwas Ähnliches erwähnt — „\(value)“ Knüpft das daran an?"
        case (.raisedBefore, .pl): return "Poruszałeś/aś już coś podobnego — „\(value)” Czy to nawiązuje do tego?"
        case (.raisedBefore, .en): return "You raised something similar before — \u{201C}\(value)\u{201D} Does this build on that?"

        case (.howIdApproach, .uk): return "Ось як би я підійшов(ла) до «\(value)»: розбий це на конкретні перешкоди, візьмись спершу за ту, що дає найбільший результат, і скажи, що вже пробував(ла), — тоді я зможу дати конкретну пораду."
        case (.howIdApproach, .de): return "So würde ich an „\(value)“ herangehen: in konkrete Hindernisse aufteilen, zuerst das mit dem größten Hebel angehen, und sag mir, was du schon versucht hast, damit ich konkret werden kann."
        case (.howIdApproach, .pl): return "Oto jak podszedłbym/podeszłabym do „\(value)”: podziel to na konkretne przeszkody, zajmij się najpierw tą, która da najwięcej efektu, i powiedz, co już próbowałeś/aś, żebym mógł/mogła być konkretny/a."
        case (.howIdApproach, .en): return "Here's how I'd approach \"\(value)\": break it into the concrete blockers, tackle the one with the most leverage first, and tell me what you've already tried so I can be specific."

        case (.decideOutcome, .uk): return "Зрозуміло. Найкорисніший наступний крок — визначити, якого результату ти хочеш від цього. Скажи мені, і я допоможу цього досягти."
        case (.decideOutcome, .de): return "Verstanden. Der nützlichste nächste Schritt ist wahrscheinlich zu entscheiden, welches Ergebnis du willst — sag mir das, und ich helfe dir dahin zu kommen."
        case (.decideOutcome, .pl): return "Rozumiem. Najbardziej użytecznym następnym krokiem jest chyba zdecydowanie, jaki efekt chcesz osiągnąć — powiedz mi, a pomogę ci to zrobić."
        case (.decideOutcome, .en): return "Noted. The most useful next step is probably to decide what outcome you want from this — tell me that and I can help you get there."

        case (.whatsGoingWrong, .uk): return "Скажи конкретно, що йде не так і що ти вже пробував(ла), і я допоможу розібратися."
        case (.whatsGoingWrong, .de): return "Sag mir genau, was schiefläuft und was du schon versucht hast, dann helfe ich dir, es zu lösen."
        case (.whatsGoingWrong, .pl): return "Powiedz konkretnie, co idzie nie tak i co już próbowałeś/aś, a pomogę ci to rozwiązać."
        case (.whatsGoingWrong, .en): return "Tell me what specifically is going wrong and what you've tried, and I'll help you work through it."

        case (.nameIs, .uk): return "Тебе звати \(value)."
        case (.nameIs, .de): return "Du heißt \(value)."
        case (.nameIs, .pl): return "Masz na imię \(value)."
        case (.nameIs, .en): return "Your name is \(value)."

        case (.fullNameIs, .uk): return "Твоє повне ім'я — \(value)."
        case (.fullNameIs, .de): return "Dein vollständiger Name ist \(value)."
        case (.fullNameIs, .pl): return "Twoje pełne imię i nazwisko to \(value)."
        case (.fullNameIs, .en): return "Your full name is \(value)."

        case (.firstNameIs, .uk): return "Твоє ім'я — \(value)."
        case (.firstNameIs, .de): return "Dein Vorname ist \(value)."
        case (.firstNameIs, .pl): return "Twoje imię to \(value)."
        case (.firstNameIs, .en): return "Your first name is \(value)."

        case (.lastNameIs, .uk): return "Твоє прізвище — \(value)."
        case (.lastNameIs, .de): return "Dein Nachname ist \(value)."
        case (.lastNameIs, .pl): return "Twoje nazwisko to \(value)."
        case (.lastNameIs, .en): return "Your last name is \(value)."

        case (.noSurnameOnFile, .uk): return "Ти казав(ла), що тебе звати \(value); окремого прізвища в мене не збережено."
        case (.noSurnameOnFile, .de): return "Du hast mir gesagt, dass du \(value) heißt; einen separaten Nachnamen habe ich nicht gespeichert."
        case (.noSurnameOnFile, .pl): return "Powiedziałeś/aś, że masz na imię \(value); osobnego nazwiska nie mam zapisanego."
        case (.noSurnameOnFile, .en): return "You've told me your name is \(value); I don't have a separate surname on file."

        case (.locationIs, .uk): return "Ти живеш у \(value)."
        case (.locationIs, .de): return "Du wohnst in \(value)."
        case (.locationIs, .pl): return "Mieszkasz w \(value)."
        case (.locationIs, .en): return "You live in \(value)."

        case (.occupationIs, .uk): return "Ти працюєш як \(value)."
        case (.occupationIs, .de): return "Du arbeitest als \(value)."
        case (.occupationIs, .pl): return "Pracujesz jako \(value)."
        case (.occupationIs, .en): return "You work as \(value)."

        case (.languageIs, .uk): return "Ти розмовляєш \(value)."
        case (.languageIs, .de): return "Du sprichst \(value)."
        case (.languageIs, .pl): return "Mówisz \(value)."
        case (.languageIs, .en): return "You speak \(value)."

        case (.onFile, .uk): return "З того, що ти казав(ла): \(value)"
        case (.onFile, .de): return "Aus dem, was du mir gesagt hast: \(value)"
        case (.onFile, .pl): return "Z tego, co mi powiedziałeś/aś: \(value)"
        case (.onFile, .en): return "From what you've told me: \(value)"

        case (.photoReceivedNoAnalysisYet, .uk): return "Фото додано. Аналіз зображень буде доступний після підключення мультимодального AI."
        case (.photoReceivedNoAnalysisYet, .de): return "Foto hinzugefügt. Die Bildanalyse wird verfügbar, sobald eine multimodale KI verbunden ist."
        case (.photoReceivedNoAnalysisYet, .pl): return "Zdjęcie dodane. Analiza obrazów będzie dostępna po podłączeniu multimodalnej AI."
        case (.photoReceivedNoAnalysisYet, .en): return "Photo added. Image understanding will be available once a multimodal AI is connected."
        }
    }

    // MARK: - Shaping

    static func applyStyle(_ text: String, context: PersonalAIContext) -> String {
        var out = text
        let style = context.styleInstructions.lowercased()
        if style.contains("keep it short") {
            // Collapse to the first two sentences.
            let sentences = out.split(separator: ".", omittingEmptySubsequences: true)
            if sentences.count > 2 {
                out = sentences.prefix(2).joined(separator: ".").trimmingCharacters(in: .whitespaces) + "."
            }
        }
        return out
    }

    static func applyRulesAndAvoidances(_ text: String, context: PersonalAIContext) -> String {
        var out = text
        // Honour "phrases to avoid" surfaced through style instructions or rules.
        let banned = Self.bannedPhrases(context)
        for phrase in banned {
            out = out.replacingOccurrences(of: phrase, with: "", options: [.caseInsensitive])
        }
        return out.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "  ", with: " ")
    }

    static func bannedPhrases(_ context: PersonalAIContext) -> [String] {
        var phrases = ["thanks for sharing", "that's interesting", "i'm here if you need anything", "i'm here to help"]
        for rule in context.activeRules {
            if let m = rule.text.firstMatch(of: /["'“”‘’](.+?)["'“”‘’]/) {
                phrases.append(String(m.1))
            }
        }
        return phrases
    }

    static func isQuestion(_ s: String) -> Bool {
        s.hasSuffix("?") || ["how ", "why ", "what ", "when ", "where ", "should i", "can you", "could you", "help me"].contains { s.lowercased().hasPrefix($0) }
    }

    /// Whether a retrieved record actually touches the current message —
    /// shares a meaningful token, or its entities do. Retrieval may carry a
    /// record in on recent-conversation continuity or a category prior; the
    /// heuristic only *anchors its reply* on a record that connects here and
    /// now, so an unrelated turn never opens with a quoted old memory.
    static func connectsToMessage(_ record: MemoryRecord, _ message: String) -> Bool {
        let messageTokens = TextSimilarity.tokenSet(message)
        guard !messageTokens.isEmpty else { return false }
        let recordTokens = TextSimilarity.tokenSet(record.canonicalContent)
            .union(record.entities.flatMap { TextSimilarity.tokens($0) })
        return !messageTokens.isDisjoint(with: recordTokens)
            || TextSimilarity.semanticSimilarity(message, record.canonicalContent) > 0.12
    }

    static func shortRef(_ s: String) -> String {
        let t = s.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return t.count > 90 ? String(t.prefix(90)) + "…" : t
    }
    static func lowerFirst(_ s: String) -> String {
        guard let f = s.first else { return s }
        return String(f).lowercased() + s.dropFirst()
    }
    static func trimForQuote(_ s: String) -> String {
        s.count > 80 ? String(s.prefix(80)) + "…" : s
    }
}
