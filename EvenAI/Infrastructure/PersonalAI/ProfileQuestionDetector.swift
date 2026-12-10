import Foundation

/// Which stored self-fact a "what is my …?" question is asking about.
///
/// `name` is the generic "what is your name" ask. `fullName` / `firstName` /
/// `lastName` are the semantic distinctions a Personal AI needs so that
/// "my full name is Oleg Denega" is preserved and returned whole, rather than
/// collapsed to the first token.
enum ProfileAspect: String, CaseIterable, Sendable {
    case name, fullName, firstName, lastName, location, occupation, language
}

/// Deterministic, multilingual (uk / en / de / pl) detector for *"the user is
/// asking me to recall a stored fact about themselves"* — e.g. "What is my
/// name?", "What is my full name?", "Де я живу?", "Was mache ich beruflich?".
///
/// Centralised so its consumers agree:
///  - `CommandInterpreter` / `HeuristicMemoryExtractor` — a statement that
///    matches a storage marker is a `.profile` fact (so "my full name is …"
///    is stored as profile, not knowledge, and merges with the name record);
///  - `MemoryRetriever` — on a profile question, `.profile` records are let
///    past the generic topical-connection gate for that turn;
///  - `HeuristicPersonalAIModelProvider` — answers directly from the fact,
///    and can split a stored full name into first / last **without ever
///    fabricating a surname from a single-token name**.
///
/// It only fires on interrogative phrasings that map to a known aspect, so it
/// never turns profile memory into unconditional prompt injection.
struct ProfileQuestionDetector: Sendable {

    init() {}

    /// Every name-family aspect — a question about any of them should surface
    /// a stored name fact.
    static let nameAspects: Set<ProfileAspect> = [.name, .fullName, .firstName, .lastName]

    /// The profile aspects the message asks about. Empty ⇒ not a profile
    /// question ⇒ callers change nothing. A "full name" / "first name" /
    /// "surname" phrasing yields the specific aspect (never plain `.name`).
    func aspects(in message: String) -> Set<ProfileAspect> {
        let l = CommandInterpreter.normalize(message.lowercased())
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !l.isEmpty, Self.looksInterrogative(l) else { return [] }
        var found: Set<ProfileAspect> = []
        for (aspect, phrases) in Self.questionPhrases where phrases.contains(where: l.contains) {
            found.insert(aspect)
        }
        // A specific name aspect wins over the generic one for the same turn.
        if found.contains(.fullName) || found.contains(.firstName) || found.contains(.lastName) {
            found.remove(.name)
        }
        return found
    }

    // MARK: - Storage-side markers (for the provider to locate the answering fact)

    /// Phrases that indicate a *stored* record carries this aspect's value.
    static func storageMarkers(for aspect: ProfileAspect) -> [String] {
        switch aspect {
        case .name:
            return ["my name is", "мене звати", "мене звуть", "мене звали", "моє імʼя", "моє ім'я",
                    "mein name ist", "ich heiße", "ich heisse", "nazywam się", "nazywam sie",
                    "mam na imię", "mam na imie", "moje imię to", "moje imie to"]
        case .fullName:
            return ["my full name is", "my full name's", "my complete name is",
                    "моє повне імʼя", "моє повне ім'я", "повне імʼя —", "повне ім'я —", "повне імʼя -", "повне ім'я -",
                    "mein vollständiger name ist", "mein voller name ist",
                    "moje pełne imię to", "moje pelne imie to", "moje imię i nazwisko to", "imię i nazwisko:"]
        case .firstName:
            return ["my first name is", "my given name is", "my forename is",
                    "моє перше імʼя", "моє перше ім'я", "перше імʼя —", "перше ім'я —",
                    "mein vorname ist", "moje pierwsze imię to", "moje imię to"]
        case .lastName:
            return ["my last name is", "my surname is", "my family name is", "my second name is",
                    "моє прізвище —", "моє прізвище -", "моє прізвище:", "прізвище —", "прізвище:",
                    "mein nachname ist", "mein familienname ist", "mein zuname ist",
                    "moje nazwisko to", "nazwisko:"]
        case .location:
            return ["i live in", "i'm based in", "im based in", "i am based in", "i reside in",
                    "я живу в", "я живу у", "я мешкаю в", "я мешкаю у",
                    "ich wohne in", "ich lebe in",
                    "mieszkam w", "mieszkam we", "żyję w", "zyje w"]
        case .occupation:
            return ["i work as", "i'm a ", "im a ", "i am a ", "my job is", "my role is",
                    "i work at", "i work for", "my occupation is", "my profession is",
                    "я працюю", "моя посада", "моя роль", "я обіймаю посаду", "я займаюся", "я займаюсь",
                    "ich arbeite als", "ich bin ", "ich arbeite bei", "mein beruf ist", "meine rolle ist",
                    "pracuję jako", "pracuje jako", "pracuję w", "pracuje w", "mój zawód to", "moja rola to",
                    "moje stanowisko to", "zajmuję się", "zajmuje sie"]
        case .language:
            return ["i speak ", "languages i speak", "я розмовляю", "я говорю", "володію мовами", "знаю мови",
                    "ich spreche", "mówię ", "mowie ", "znam języki", "znam jezyki", "posługuję się"]
        }
    }

    /// True when a free-text statement carries a *name-family* profile fact —
    /// "my full name is …", "моє прізвище — …", "mein Vorname ist …". Used by
    /// the extractor / interpreter to categorise these `.profile` even though
    /// the curated marker lists there only carry the bare "my name is" form.
    ///
    /// Deliberately limited to the **explicit** full/first/last-name markers:
    /// they are unambiguous. It does NOT reuse the generic name / location /
    /// occupation / language markers — several of those (e.g. "я говорю",
    /// "ich bin ") are only safe to apply once a question has already scoped
    /// the aspect, and the curated lists in `CommandInterpreter.categorize` /
    /// `HeuristicMemoryExtractor.durableFact` already own that classification.
    static func statementCarriesProfileFact(_ text: String) -> Bool {
        let l = CommandInterpreter.normalize(text.lowercased())
        let markers = storageMarkers(for: .fullName)
            + storageMarkers(for: .firstName)
            + storageMarkers(for: .lastName)
        return markers.contains { l.contains($0) }
    }

    // MARK: - Name parsing (never fabricates a surname)

    struct ParsedName: Equatable, Sendable {
        /// The complete stored name, exactly as the user gave it.
        var full: String
        /// First / given name — the first whitespace-delimited token.
        var first: String
        /// Family name — everything after the first token, or `nil` when the
        /// stored name is a single token (a single-token name has no surname;
        /// never invent one).
        var last: String?
    }

    /// Extract the name a stored `.profile` fact carries. Recognises every
    /// name marker (name / full name / first name / last name), maps the
    /// match back onto the original casing, drops a leading connector, and
    /// splits on whitespace. `nil` when the fact is not a name fact.
    static func parseName(fromFactContent content: String) -> ParsedName? {
        let lower = CommandInterpreter.normalize(content.lowercased())
        // Longest markers first so "my full name is" beats "name is".
        let ordered = (storageMarkers(for: .fullName) + storageMarkers(for: .lastName)
            + storageMarkers(for: .firstName) + storageMarkers(for: .name))
            .sorted { $0.count > $1.count }
        for marker in ordered {
            guard let r = lower.range(of: marker) else { continue }
            let offset = lower.distance(from: lower.startIndex, to: r.upperBound)
            guard offset <= content.count else { continue }
            var rest = String(content[content.index(content.startIndex, offsetBy: offset)...])
                .trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?;:—–-\"'"))
            for connector in ["is ", "to ", "als ", "—", "-", "–"] where rest.lowercased().hasPrefix(connector) {
                rest = String(rest.dropFirst(connector.count))
            }
            rest = rest.trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?;:—–-\"'"))
            let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard !tokens.isEmpty, rest.count <= 80 else { return nil }
            let full = tokens.joined(separator: " ")
            return ParsedName(
                full: full,
                first: tokens[0],
                last: tokens.count >= 2 ? tokens.dropFirst().joined(separator: " ") : nil
            )
        }
        return nil
    }

    // MARK: - Question-side phrases

    private static func looksInterrogative(_ l: String) -> Bool {
        if l.hasSuffix("?") || PersonalQuestionShape.opensWithQuestionWord(l) { return true }
        let starters = [
            "what ", "what's", "whats ", "which ", "where ", "who ", "how ", "do you ", "does ", "tell me ",
            "як ", "яка ", "який ", "яке ", "якими ", "які ", "де ", "хто ", "чим ", "в якій ", "в якому ",
            "wie ", "was ", "wo ", "welche ", "welcher ", "wer ",
            "jak ", "jaka ", "jaki ", "jakie ", "jakim ", "jakimi ", "gdzie ", "kim ", "czym ", "w jakiej ", "w jakim ",
        ]
        return starters.contains { l.hasPrefix($0) }
    }

    private static let questionPhrases: [(ProfileAspect, [String])] = [
        (.name, [
            "my name", "remember my name", "who am i",
            "як мене звати", "як мене звуть", "як моє імʼя", "як моє ім'я", "моє імʼя", "моє ім'я", "хто я такий", "хто я",
            "wie heiße ich", "wie heisse ich", "mein name", "wer bin ich",
            "jak mam na imię", "jak mam na imie", "jak się nazywam", "jak sie nazywam", "moje imię", "moje imie", "kim jestem",
        ]),
        (.fullName, [
            "my full name", "my complete name", "my whole name", "full name",
            "моє повне імʼя", "моє повне ім'я", "повне імʼя", "повне ім'я", "імʼя та прізвище", "ім'я та прізвище", "імʼя і прізвище", "ім'я і прізвище",
            "vollständiger name", "voller name", "vollständigen namen", "vollen namen",
            "pełne imię", "pelne imie", "imię i nazwisko", "imie i nazwisko",
        ]),
        (.firstName, [
            "my first name", "my given name", "my forename",
            "моє перше імʼя", "моє перше ім'я", "перше імʼя", "перше ім'я",
            "mein vorname", "vornamen",
            "moje pierwsze imię", "pierwsze imię",
        ]),
        (.lastName, [
            "my last name", "my surname", "my family name", "my second name",
            "моє прізвище", "прізвище",
            "mein nachname", "nachnamen", "familienname", "familiennamen", "zuname",
            "moje nazwisko", "nazwisko",
        ]),
        (.location, [
            "where do i live", "where am i based", "where do i reside", "which city do i live", "what city do i live",
            "де я живу", "де я мешкаю", "в якому місті я живу", "в якому місті я мешкаю",
            "wo wohne ich", "wo lebe ich", "in welcher stadt wohne ich",
            "gdzie mieszkam", "w jakim mieście mieszkam", "gdzie żyję", "gdzie zyje",
        ]),
        (.occupation, [
            "what do i do for work", "what do i do for a living", "what is my job", "what's my job", "whats my job",
            "what is my role", "what's my role", "what is my occupation", "what is my profession",
            "where do i work", "what company do i work for", "which company do i work for", "who do i work for",
            "ким я працюю", "де я працюю", "яка моя посада", "яка моя роль", "в якій компанії я працюю",
            "чим я займаюся", "чим я займаюсь", "хто я за професією",
            "was mache ich beruflich", "was bin ich von beruf", "wo arbeite ich", "was ist mein beruf",
            "welche firma", "für welche firma arbeite ich", "was ist meine rolle", "was ist meine position",
            "czym się zajmuję", "czym sie zajmuje", "gdzie pracuję", "gdzie pracuje", "jaki jest mój zawód",
            "jaka jest moja rola", "w jakiej firmie pracuję", "w jakiej firmie pracuje",
        ]),
        (.language, [
            "what languages do i speak", "which languages do i speak", "what language do i speak",
            "якими мовами я розмовляю", "яку мову я знаю", "які мови я знаю", "якими мовами я володію",
            "welche sprachen spreche ich",
            "jakimi językami mówię", "jakimi jezykami mowie", "jakie języki znam", "jakie jezyki znam",
        ]),
    ]
}
