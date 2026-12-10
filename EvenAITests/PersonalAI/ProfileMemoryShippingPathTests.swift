import Testing
import Foundation
@testable import EvenAI

/// Shipping-composition regression for the real iPhone failure: a profile
/// fact stored via `"Запам'ятай: …"`, a **new conversation**, then an
/// identity question in another language — traced through the *actual*
/// `PersonalAIService` → `MemoryCommandProcessor` → `LocalPersonalMemoryStore`
/// → `DefaultPersonalAIContextBuilder` → `PersonalAIGenerationRequest` path
/// used by Personal AI Chat. Proves the name survives all the way to the
/// generation-request boundary, **prominently**, with no semantic model.
///
/// The un-testable piece is the real Apple `LanguageModelSession`; everything
/// up to (and including) what a provider receives is exercised here.
@MainActor
@Suite("Personal AI: profile memory — shipping composition")
struct ProfileMemoryShippingPathTests {

    private func tempStore() throws -> LocalPersonalMemoryStore {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("profship-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return LocalPersonalMemoryStore(directory: dir)
    }

    /// A service wired the way `PersonalAIContainer.make` wires it: real
    /// local store, real `DefaultPersonalAIContextBuilder(store:)` (no
    /// semantic scorer → the shipping inert path), pluggable provider.
    private func service(
        store: LocalPersonalMemoryStore,
        provider: any PersonalAIModelProviding
    ) -> PersonalAIService {
        PersonalAIService(
            store: store,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            modelProvider: provider,
            conversationStore: InMemoryPersonalAIConversationStore()
        )
    }

    private func profileFacts(_ ctx: PersonalAIContext) -> [MemoryRecord] {
        ctx.relevantMemories.filter { $0.category == .profile }
    }

    /// The prominent "Known facts about the user" section the renderer now emits.
    private func knownFactsSection(_ prompt: String) -> String? {
        guard let r = prompt.range(of: "Known facts about the user") else { return nil }
        let tail = String(prompt[r.lowerBound...])
        return String(tail.prefix(400))
    }

    // MARK: - the exact reported scenario

    @Test("\"Запам'ятай: мене звати Олег.\" → new conversation → \"What is my name?\": Oleg reaches the provider prominently")
    func reportedScenarioReachesProviderInput() async throws {
        let store = try tempStore()
        let recorder = FakePersonalAIModelProvider(reply: "OK.")
        let svc = service(store: store, provider: recorder)

        await svc.send("Запам'ятай: мене звати Олег.")

        // a persistent, active .profile record exists
        let stored = await store.memories(matching: MemoryQuery(statuses: [.active]))
        let name = stored.first { $0.canonicalContent.localizedCaseInsensitiveContains("Олег") }
        #expect(name != nil)
        #expect(name?.category == .profile)
        #expect(name?.status == .active)
        #expect(name?.deletedAt == nil)

        await svc.startNewConversation()
        await svc.send("What is my name?")

        let req = try #require(await recorder.requests.last)
        // relevant memories carry it
        #expect(profileFacts(req.personalContext).contains { $0.canonicalContent.localizedCaseInsensitiveContains("Олег") })
        // system prompt carries it, in the explicit known-facts section
        let prompt = req.personalContext.systemPromptText
        #expect(prompt.contains("Олег"))
        let section = try #require(knownFactsSection(prompt))
        #expect(section.contains("Олег"))
        #expect(section.localizedCaseInsensitiveContains("may be relevant") == false)   // not the hedged block
        #expect(section.localizedCaseInsensitiveContains("answer directly and plainly"))
    }

    @Test("the same scenario, heuristic provider end-to-end, answers with Oleg")
    func reportedScenarioHeuristicReply() async throws {
        let store = try tempStore()
        let svc = service(store: store, provider: HeuristicPersonalAIModelProvider())
        await svc.send("Запам'ятай: мене звати Олег.")
        await svc.startNewConversation()
        await svc.send("What is my name?")
        let reply = svc.messages.last { $0.role == .assistant }?.text ?? ""
        #expect(reply.localizedCaseInsensitiveContains("Олег"), "reply: \(reply)")
    }

    // MARK: - cross-language (§7)

    @Test("UK name fact, questions in UK/EN/DE/PL — Oleg in provider input + heuristic reply")
    func crossLanguageThroughService() async throws {
        for q in ["Як мене звати?", "What is my name?", "Wie heiße ich?", "Jak mam na imię?"] {
            let store = try tempStore()
            let recorder = FakePersonalAIModelProvider()
            let svc = service(store: store, provider: recorder)
            await svc.send("Мене звати Олег.")
            await svc.startNewConversation()
            await svc.send(q)

            let req = try #require(await recorder.requests.last)
            #expect(profileFacts(req.personalContext).contains { $0.canonicalContent.contains("Олег") }, "not retrieved for: \(q)")
            #expect(knownFactsSection(req.personalContext.systemPromptText)?.contains("Олег") == true, "not in known-facts section for: \(q)")

            let store2 = try tempStore()
            let svc2 = service(store: store2, provider: HeuristicPersonalAIModelProvider())
            await svc2.send("Мене звати Олег.")
            await svc2.startNewConversation()
            await svc2.send(q)
            #expect((svc2.messages.last { $0.role == .assistant }?.text ?? "").localizedCaseInsensitiveContains("Олег"), "heuristic reply missing name for: \(q)")
        }
    }

    // MARK: - other profile facts (§8)

    @Test("location fact through the service — Kyiv reaches provider + heuristic reply")
    func locationThroughService() async throws {
        let store = try tempStore()
        let recorder = FakePersonalAIModelProvider()
        let svc = service(store: store, provider: recorder)
        await svc.send("Запам'ятай: я живу в Києві.")
        await svc.startNewConversation()
        await svc.send("Where do I live?")
        let req = try #require(await recorder.requests.last)
        #expect(knownFactsSection(req.personalContext.systemPromptText)?.localizedCaseInsensitiveContains("києв") == true)

        let store2 = try tempStore()
        let svc2 = service(store: store2, provider: HeuristicPersonalAIModelProvider())
        await svc2.send("Запам'ятай: я живу в Києві.")
        await svc2.startNewConversation()
        await svc2.send("Де я живу?")
        #expect((svc2.messages.last { $0.role == .assistant }?.text ?? "").localizedCaseInsensitiveContains("києв"))
    }

    @Test("occupation fact through the service — customs lawyer reaches provider + heuristic reply")
    func occupationThroughService() async throws {
        let store = try tempStore()
        let recorder = FakePersonalAIModelProvider()
        let svc = service(store: store, provider: recorder)
        await svc.send("Запам'ятай: я працюю митним юристом.")
        await svc.startNewConversation()
        await svc.send("What do I do for work?")
        let req = try #require(await recorder.requests.last)
        #expect(knownFactsSection(req.personalContext.systemPromptText)?.localizedCaseInsensitiveContains("митн") == true)

        let store2 = try tempStore()
        let svc2 = service(store: store2, provider: HeuristicPersonalAIModelProvider())
        await svc2.send("Запам'ятай: я працюю митним юристом.")
        await svc2.startNewConversation()
        await svc2.send("Ким я працюю?")
        #expect((svc2.messages.last { $0.role == .assistant }?.text ?? "").localizedCaseInsensitiveContains("митн"))
    }

    // MARK: - negatives / safety (§9)

    @Test("an unrelated question does not promote profile facts into the provider input")
    func unrelatedQueryNoPromotion() async throws {
        let store = try tempStore()
        let recorder = FakePersonalAIModelProvider()
        let svc = service(store: store, provider: recorder)
        await svc.send("Запам'ятай: мене звати Олег.")
        await svc.send("Запам'ятай: я живу в Києві.")
        await svc.startNewConversation()
        await svc.send("What is the capital of France?")
        let req = try #require(await recorder.requests.last)
        #expect(req.personalContext.systemPromptText.contains("Known facts about the user") == false)
        #expect(req.personalContext.systemPromptText.contains("Олег") == false)
        #expect(req.personalContext.systemPromptText.localizedCaseInsensitiveContains("києв") == false)
    }

    @Test("memory off → the name never reaches the provider")
    func memoryOffThroughService() async throws {
        let store = try tempStore()
        let recorder = FakePersonalAIModelProvider()
        let svc = service(store: store, provider: recorder)
        await svc.send("Запам'ятай: мене звати Олег.")
        await svc.setMemoryEnabled(false)
        await svc.startNewConversation()
        await svc.send("What is my name?")
        let req = try #require(await recorder.requests.last)
        #expect(req.personalContext.memoryDisabled)
        #expect(req.personalContext.systemPromptText.contains("Олег") == false)
    }

    @Test("a deleted profile fact never reaches the provider")
    func deletedThroughService() async throws {
        let store = try tempStore()
        let recorder = FakePersonalAIModelProvider()
        let svc = service(store: store, provider: recorder)
        await svc.send("Запам'ятай: мене звати Олег.")
        let stored = await store.allMemories()
        for r in stored { await store.deleteMemory(id: r.id) }
        await svc.startNewConversation()
        await svc.send("What is my name?")
        let req = try #require(await recorder.requests.last)
        #expect(req.personalContext.relevantMemories.isEmpty)
        #expect(req.personalContext.systemPromptText.contains("Олег") == false)
    }

    @Test("a current-instruction still renders above the known-facts section")
    func priorityPreservedThroughService() async throws {
        let store = try tempStore()
        let recorder = FakePersonalAIModelProvider()
        let svc = service(store: store, provider: recorder)
        await svc.send("Запам'ятай: мене звати Олег.")
        await svc.startNewConversation()
        await svc.send("Always answer in one sentence. What is my name?")
        let prompt = try #require(await recorder.requests.last).personalContext.systemPromptText
        let instr = prompt.range(of: "answer in one sentence")
        let known = prompt.range(of: "Known facts about the user")
        #expect(instr != nil && known != nil)
        if let instr, let known { #expect(instr.lowerBound < known.lowerBound) }
    }

    @Test("no profile fact on file → no known-facts section, no fabricated name")
    func noFactThroughService() async throws {
        let store = try tempStore()
        let heur = HeuristicPersonalAIModelProvider()
        let svc = service(store: store, provider: heur)
        await svc.send("What is my name?")
        let reply = svc.messages.last { $0.role == .assistant }?.text ?? ""
        #expect(reply.localizedCaseInsensitiveContains("your name is") == false)
        #expect(reply.isEmpty == false)
    }

    // MARK: - success-path diagnostic (content-free)

    @Test("a successful turn emits a content-free PERSONAL_AI_CHAT diagnostic: provider + buildTrace metadata, never raw memory or user text")
    func successfulTurnEmitsContentFreeDiagnostic() async throws {
        let store = try tempStore()
        let svc = service(store: store, provider: HeuristicPersonalAIModelProvider())
        await svc.send("Запам'ятай: мене звати Олег.")
        await svc.startNewConversation()

        let captured = await StdoutCapture.capture {
            await svc.send("What is my name?")
        }

        // the event fired, naming the provider that actually answered
        #expect(captured.contains("PERSONAL_AI_CHAT"))
        #expect(captured.contains("provider=heuristic"))
        #expect(captured.contains("memoryEnabled=yes"))
        // the builder's own content-free trace made it into the line
        #expect(captured.contains("knownProfile=1"))
        #expect(captured.range(of: #"retrieved=\d+/\d+"#, options: .regularExpression) != nil)

        // never the raw fact, never the raw question, never the assembled prompt
        #expect(captured.localizedCaseInsensitiveContains("Олег") == false)
        #expect(captured.contains("What is my name") == false)
        #expect(captured.contains("Known facts about the user") == false)
    }
}

// MARK: - current-turn priority regression (physical Personal AI Chat bug)

/// The physical regression: with one profile fact stored ("мене звати Олег
/// Денега"), Personal AI Chat answered *every* subsequent turn with a
/// variation of "Given that мене звати Олег Денега. …" instead of answering
/// the current message.
///
/// Root cause proven here: `MemoryRetriever` admitted a memory past its
/// topical-connection gate on the strength of the **recent conversation**
/// text alone (`0.4 · semContext`, and entity tokens drawn from
/// `[currentMessage] + recentContext`). Once the name had been said once —
/// asked about, or repeated by the assistant — it stayed inside the 8-message
/// window and was retrieved on every following turn regardless of topic, then
/// the heuristic's unconditional "Given that <first memory>" opener and the
/// system prompt's "connect the message to relevant context" guidance anchored
/// every reply to it.
///
/// These tests run the REAL `PersonalAIService` → `DefaultPersonalAIContextBuilder`
/// (shipping wiring, `NoSemanticScorer`) → captured `PersonalAIGenerationRequest`,
/// with deliberately different turns.
@MainActor
@Suite("Personal AI: current-turn priority — chat regression")
struct PersonalAIChatCurrentTurnPriorityTests {

    private func tempStore() throws -> LocalPersonalMemoryStore {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ctp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return LocalPersonalMemoryStore(directory: dir)
    }

    private func service(_ store: LocalPersonalMemoryStore, _ provider: any PersonalAIModelProviding) -> PersonalAIService {
        PersonalAIService(
            store: store,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            modelProvider: provider,
            conversationStore: InMemoryPersonalAIConversationStore()
        )
    }

    private func names(_ ctx: PersonalAIContext) -> [String] {
        ctx.relevantMemories.map(\.canonicalContent)
    }

    private let NAME = "мене звати Олег Денега"

    // MARK: 1 — the current message is the request's userMessage, every turn

    @Test("every turn: the current user message is the request's userMessage; the stored name never becomes it")
    func currentMessageIsAlwaysTheRequest() async throws {
        let store = try tempStore()
        let rec = FakePersonalAIModelProvider(reply: "ok")
        let svc = service(store, rec)

        await svc.send("Запам'ятай: \(NAME).")           // store the profile fact
        await svc.startNewConversation()
        let seeded = await rec.requests.count            // ignore requests from the seed turn

        let turns = [
            "What is my name?",
            "What is 2 + 2?",
            "Translate hello into German",
            "Remember: recovery test marker is ORANGE-742",
            "What is my recovery test marker?",
            "List three prime numbers",
        ]
        for t in turns { await svc.send(t) }

        let reqs = Array((await rec.requests).dropFirst(seeded))
        #expect(reqs.count == turns.count)               // one model request per turn (a "Remember:" is still a message)
        for (i, t) in turns.enumerated() {
            #expect(reqs[i].userMessage == t, "turn \(i): userMessage was '\(reqs[i].userMessage)' not '\(t)'")
            // the stored name is NEVER the current message or the instruction
            #expect(reqs[i].userMessage != NAME)
            #expect(reqs[i].personalContext.systemPromptText.contains("Got it") == false)   // ack text never leaks in
        }
        // successive requests are distinct
        #expect(Set(reqs.map(\.userMessage)).count == turns.count)
    }

    // MARK: 2 — the name is support-only: retrieved for a name question, NOT for unrelated turns

    @Test("the stored name is retrieved for a name question but NOT for unrelated turns that merely follow it")
    func nameIsSupportOnlyNotAnchor() async throws {
        let store = try tempStore()
        let rec = FakePersonalAIModelProvider(reply: "ok")
        let svc = service(store, rec)

        await svc.send("Запам'ятай: \(NAME).")
        await svc.startNewConversation()

        await svc.send("What is my name?")               // profile question → name SHOULD be present
        let afterNameQ = try #require(await rec.requests.last)
        #expect(names(afterNameQ.personalContext).contains { $0.localizedCaseInsensitiveContains("Олег") })
        #expect(afterNameQ.personalContext.systemPromptText.contains("Known facts about the user"))

        await svc.send("What is 2 + 2?")                 // unrelated, immediately AFTER the name turn
        let afterMath = try #require(await rec.requests.last)
        #expect(names(afterMath.personalContext).contains { $0.localizedCaseInsensitiveContains("Олег") } == false,
                "the name leaked into an unrelated turn just because it was recently spoken")
        #expect(afterMath.personalContext.systemPromptText.contains("Known facts about the user") == false)

        await svc.send("Translate hello into German")    // still unrelated, two turns after
        let afterTranslate = try #require(await rec.requests.last)
        #expect(names(afterTranslate.personalContext).contains { $0.localizedCaseInsensitiveContains("Олег") } == false)
    }

    // MARK: 3 — a stored marker behaves the same way

    @Test("a 'Remember: marker ORANGE-742' turn is stored, retrievable on ask, and does not become the anchor of a later unrelated turn")
    func storedMarkerDoesNotHijack() async throws {
        let store = try tempStore()

        // context path: the marker reaches the model when asked for it…
        let rec = FakePersonalAIModelProvider(reply: "ok")
        let svc = service(store, rec)
        await svc.send("Remember: recovery test marker is ORANGE-742")
        await svc.startNewConversation()
        await svc.send("What is my recovery test marker?")
        #expect(try #require(await rec.requests.last).personalContext.systemPromptText.localizedCaseInsensitiveContains("ORANGE-742"))

        await svc.send("What is the capital of France?")
        #expect(try #require(await rec.requests.last).userMessage == "What is the capital of France?")

        // …and the heuristic answer to the unrelated turn is NOT anchored to
        // the marker (that is the "hijack" the user reported).
        let hstore = try tempStore()
        let hsvc = service(hstore, HeuristicPersonalAIModelProvider())
        await hsvc.send("Remember: recovery test marker is ORANGE-742")
        await hsvc.startNewConversation()
        await hsvc.send("What is my recovery test marker?")
        await hsvc.send("What is the capital of France?")
        let franceReply = hsvc.messages.last { $0.role == .assistant }?.text ?? ""
        #expect(franceReply.contains("Given that") == false)
        #expect(franceReply.localizedCaseInsensitiveContains("ORANGE-742") == false)
    }

    // MARK: 4 — heuristic end-to-end: different turns → different, on-topic answers

    @Test("heuristic provider: with a name stored, different turns get different answers that are NOT all 'Given that <name>'")
    func heuristicDifferentTurnsDifferentAnswers() async throws {
        let store = try tempStore()
        let svc = service(store, HeuristicPersonalAIModelProvider())

        await svc.send("Запам'ятай: \(NAME).")
        await svc.startNewConversation()

        await svc.send("What is my name?")
        let nameReply = svc.messages.last { $0.role == .assistant }?.text ?? ""

        await svc.send("What is 2 + 2?")
        let mathReply = svc.messages.last { $0.role == .assistant }?.text ?? ""

        await svc.send("Give me a topic to write about")
        let topicReply = svc.messages.last { $0.role == .assistant }?.text ?? ""

        // the name question is answered with the name
        #expect(nameReply.localizedCaseInsensitiveContains("Oleg") || nameReply.localizedCaseInsensitiveContains("Олег"))
        // the other two are NOT anchored to the name
        #expect(mathReply.contains("Given that") == false)
        #expect(mathReply.localizedCaseInsensitiveContains("Олег") == false)
        #expect(topicReply.localizedCaseInsensitiveContains("Олег") == false)
        // and the three replies are genuinely different
        #expect(Set([nameReply, mathReply, topicReply]).count == 3)
    }

    // MARK: 4b — safe per-turn diagnostics prove distinct requests, leak nothing

    @Test("PERSONAL_AI_CHAT diagnostics: successive turns have distinct turnHash/respHash; no user text, memory, or prompt in the log")
    func perTurnDiagnosticsAreDistinctAndContentFree() async throws {
        let store = try tempStore()
        let svc = service(store, HeuristicPersonalAIModelProvider())
        await svc.send("Запам'ятай: \(NAME).")
        await svc.startNewConversation()

        let captured = await StdoutCapture.capture {
            await svc.send("What is my name?")
            await svc.send("What is 2 + 2?")
            await svc.send("What is 2 + 2?")           // identical text → identical turnHash
        }

        let hashes = captured
            .split(separator: "\n")
            .filter { $0.contains("PERSONAL_AI_CHAT") && $0.contains("turnHash=") }
            .compactMap { line -> String? in
                guard let r = line.range(of: "turnHash=") else { return nil }
                return String(line[r.upperBound...].prefix(12)).split(separator: " ").first.map(String.init)
            }
        #expect(hashes.count == 3)
        #expect(hashes[0] != hashes[1])                // "name?" vs "2+2?" → different
        #expect(hashes[1] == hashes[2])                // identical message → identical hash (proves it's a real fingerprint)

        // never the raw fact, the raw messages, or the assembled prompt
        #expect(captured.localizedCaseInsensitiveContains("Олег") == false)
        #expect(captured.contains("What is my name") == false)
        #expect(captured.contains("What is 2 + 2") == false)
        #expect(captured.contains("Known facts about the user") == false)
        #expect(captured.localizedCaseInsensitiveContains("bearer") == false)
    }

    // MARK: 5 — provider routing order unchanged

    @Test("routing order: remote is tried before heuristic; heuristic only answers on remote failure")
    func routingOrderRemoteBeforeHeuristic() async throws {
        let store = try tempStore()
        let remoteText = "REMOTE-ANSWER"
        let router = FallbackPersonalAIModelProvider(tiers: [
            .init(.onDeviceFoundationModel, FakePersonalAIModelProvider(error: PersonalAIError.modelUnavailable(reason: "test"))),
            .init(.remoteCapableProvider, FakePersonalAIModelProvider(reply: remoteText, provider: .cloud)),
            .init(.heuristic, HeuristicPersonalAIModelProvider()),
        ])
        let svc = service(store, router)
        await svc.send("What is my name?")
        #expect((svc.messages.last { $0.role == .assistant }?.text) == remoteText)
        #expect(svc.lastProvider == .cloud)

        // remote fails → heuristic
        let router2 = FallbackPersonalAIModelProvider(tiers: [
            .init(.onDeviceFoundationModel, FakePersonalAIModelProvider(error: PersonalAIError.modelUnavailable(reason: "test"))),
            .init(.remoteCapableProvider, FakePersonalAIModelProvider(error: PersonalAIProviderOutcome.transientFailure(reason: "x"), provider: .cloud)),
            .init(.heuristic, HeuristicPersonalAIModelProvider()),
        ])
        let svc2 = service(store, router2)
        await svc2.send("What is 2 + 2?")
        #expect(svc2.lastProvider == .heuristic)
    }
}

// MARK: - full-name semantics (physical "surname is lost" regression)

/// The physical regression: "Oleg Denega" was stated as the user's full name,
/// yet "What is my full name?" answered only "Oleg".
///
/// Two defects, both fixed and covered here:
///  1. `"my full name is …"` (and its uk/de/pl equivalents) was categorised
///     `.knowledge`, so it never merged with the name record and was filtered
///     out of `knownProfileFacts` on a profile question.
///  2. `ProfileQuestionDetector` had no full/first/last-name aspects, so
///     `"What is my full name?"` did not even register as a profile question
///     (`profileLookup == false`) — the name fact was never surfaced.
///
/// These run the REAL `PersonalAIService` → `DefaultPersonalAIContextBuilder`
/// (`NoSemanticScorer` shipping wiring) → captured request / heuristic reply.
/// No hard-coded name special-casing: the assertions use "Denega" only as
/// input, and the code splits any stored multi-token name generically.
@MainActor
@Suite("Personal AI: full-name semantics — surname regression")
struct FullNameSemanticsShippingPathTests {

    private func tempStore() throws -> LocalPersonalMemoryStore {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("fullname-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return LocalPersonalMemoryStore(directory: dir)
    }

    private func service(_ store: LocalPersonalMemoryStore, _ provider: any PersonalAIModelProviding) -> PersonalAIService {
        PersonalAIService(
            store: store,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            modelProvider: provider,
            conversationStore: InMemoryPersonalAIConversationStore()
        )
    }

    private func knownFacts(_ prompt: String) -> String? {
        guard let r = prompt.range(of: "Known facts about the user") else { return nil }
        return String(prompt[r.lowerBound...].prefix(400))
    }

    private func heuristicReply(_ svc: PersonalAIService) -> String {
        svc.messages.last { $0.role == .assistant }?.text ?? ""
    }

    // MARK: storage / categorisation

    @Test("\"Remember: my full name is Oleg Denega\" is stored as one .profile fact keeping the whole value")
    func fullNameStoredAsProfileWhole() async throws {
        let store = try tempStore()
        let svc = service(store, FakePersonalAIModelProvider(reply: "ok"))
        await svc.send("Remember: my full name is Oleg Denega")

        let stored = await store.memories(matching: MemoryQuery(statuses: [.active]))
        let rec = try #require(stored.first { $0.canonicalContent.localizedCaseInsensitiveContains("Denega") })
        #expect(rec.category == .profile)
        #expect(rec.canonicalContent.contains("Oleg Denega"))   // surname not truncated at rest
    }

    // MARK: retrieval + provider input

    @Test("\"What is my full name?\" surfaces the whole name in the known-facts section")
    func fullNameQuestionSurfacesWholeName() async throws {
        let store = try tempStore()
        let rec = FakePersonalAIModelProvider(reply: "ok")
        let svc = service(store, rec)
        await svc.send("Remember: my full name is Oleg Denega")
        await svc.startNewConversation()
        await svc.send("What is my full name?")

        let prompt = try #require(await rec.requests.last).personalContext.systemPromptText
        let section = try #require(knownFacts(prompt), "full-name question was not treated as a profile lookup")
        #expect(section.contains("Oleg Denega"))
    }

    // MARK: heuristic end-to-end — full / first / last

    @Test("heuristic: full name → whole value; first name → first token; surname → derived last token")
    func heuristicNameFamilyAnswers() async throws {
        func ask(_ q: String) async throws -> String {
            let store = try tempStore()
            let svc = service(store, HeuristicPersonalAIModelProvider())
            await svc.send("Remember: my full name is Oleg Denega")
            await svc.startNewConversation()
            await svc.send(q)
            return heuristicReply(svc)
        }

        let full = try await ask("What is my full name?")
        #expect(full.contains("Oleg Denega"), "full: \(full)")

        let first = try await ask("What is my first name?")
        #expect(first.contains("Oleg") && !first.contains("Denega"), "first: \(first)")

        for q in ["What is my last name?", "What is my surname?", "What is my family name?"] {
            let last = try await ask(q)
            #expect(last.contains("Denega"), "\(q): \(last)")
        }
    }

    @Test("heuristic never fabricates a surname from a single-token name")
    func noFabricatedSurname() async throws {
        let store = try tempStore()
        let svc = service(store, HeuristicPersonalAIModelProvider())
        await svc.send("Remember: my name is Oleg")
        await svc.startNewConversation()
        await svc.send("What is my surname?")
        let reply = heuristicReply(svc)
        #expect(!reply.contains("Your last name is"), "reply: \(reply)")
        #expect(!reply.isEmpty)
    }

    // MARK: Ukrainian

    @Test("Ukrainian: \"Запам'ятай: моє повне ім'я — Олег Денега\" → full name preserved whole")
    func ukrainianFullNamePreserved() async throws {
        let store = try tempStore()
        let rec = FakePersonalAIModelProvider(reply: "ok")
        let svc = service(store, rec)
        await svc.send("Запам'ятай: моє повне ім'я — Олег Денега")

        let stored = await store.memories(matching: MemoryQuery(statuses: [.active]))
        let record = try #require(stored.first { $0.canonicalContent.contains("Денега") })
        #expect(record.category == .profile)

        await svc.startNewConversation()
        await svc.send("Яке моє повне ім'я?")
        let prompt = try #require(await rec.requests.last).personalContext.systemPromptText
        let section = try #require(knownFacts(prompt))
        #expect(section.contains("Олег Денега"))

        let store2 = try tempStore()
        let svc2 = service(store2, HeuristicPersonalAIModelProvider())
        await svc2.send("Запам'ятай: моє повне ім'я — Олег Денега")
        await svc2.startNewConversation()
        await svc2.send("Яке моє повне ім'я?")
        #expect(heuristicReply(svc2).contains("Олег Денега"))
    }

    // MARK: merge semantics on repeated updates

    @Test("a later, longer full name supersedes the earlier shorter name via existing merge semantics")
    func repeatedFullNameUpdateFollowsMerge() async throws {
        let store = try tempStore()
        let rec = FakePersonalAIModelProvider(reply: "ok")
        let svc = service(store, rec)
        await svc.send("Remember: my name is Oleg")
        await svc.send("Remember: my full name is Oleg Denega")
        await svc.startNewConversation()
        await svc.send("What is my full name?")

        let profileFacts = try #require(await rec.requests.last).personalContext.relevantMemories
            .filter { $0.category == .profile }
        #expect(profileFacts.contains { $0.canonicalContent.contains("Oleg Denega") })
        // the shorter name is not surfaced as a competing separate fact
        #expect(!profileFacts.contains { $0.canonicalContent.range(of: #"\bOleg\.?$"#, options: .regularExpression) != nil
            && !$0.canonicalContent.contains("Denega") })
    }

    // MARK: negative — the name must not leak into unrelated turns

    @Test("an unrelated turn after storing a full name does not surface it")
    func unrelatedTurnDoesNotSurfaceFullName() async throws {
        let store = try tempStore()
        let rec = FakePersonalAIModelProvider(reply: "ok")
        let svc = service(store, rec)
        await svc.send("Remember: my full name is Oleg Denega")
        await svc.startNewConversation()
        await svc.send("What is the capital of France?")
        let prompt = try #require(await rec.requests.last).personalContext.systemPromptText
        #expect(!prompt.contains("Known facts about the user"))
        #expect(!prompt.contains("Denega"))
    }
}
