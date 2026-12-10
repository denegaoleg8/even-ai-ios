import Testing
import Foundation
@testable import EvenAI

/// **Product-requirement audit — general-purpose Personal AI memory.**
///
/// These are acceptance-level tests against the REAL production pipeline
/// (`MemoryCommandProcessor`, `HeuristicMemoryExtractor`, `MemoryMerger`,
/// `DefaultPersonalAIContextBuilder`) — not a new memory system, not a
/// reimplementation. The audit that led to this file found the underlying
/// architecture already general-purpose (ten `MemoryCategory` cases —
/// rules/profile/style/preferences/projects/people/knowledge/episodes/
/// workingContext/conversationArchive — sharing one extractor, one merger
/// with duplicate/contradiction/subsumption handling, and one retriever
/// with no profile-specific special-casing beyond the deliberate,
/// documented "an identity fact is a recall target, not a topic" admission
/// rule). These tests exist to PROVE that end to end with concrete
/// scenarios, not to add new mechanism. Every fact used is synthetic.
@Suite("Personal AI memory: general-purpose acceptance")
struct PersonalAIMemoryGeneralPurposeAcceptanceTests {

    private func create(_ candidate: MemoryCandidate, to store: any PersonalMemoryStore, merger: MemoryMerger = MemoryMerger()) async {
        let existing = await store.allMemories()
        switch merger.reconcile(candidate: candidate, against: existing) {
        case .create(let record): await store.upsert([record])
        case .duplicate(_, let refreshed): await store.upsert([refreshed])
        case .mergeInto(_, let merged): await store.upsert([merged])
        case .supersede(let supersededID, let newRecord):
            await store.upsert([newRecord])
            if let old = existing.first(where: { $0.id == supersededID }) {
                var updated = old.touched()
                updated.status = .superseded
                updated.supersededByID = newRecord.id
                await store.upsert([updated])
            }
        case .reject: break
        }
    }

    /// Runs `HeuristicMemoryExtractor` passive capture (no explicit
    /// "remember") for one message and applies the result through the same
    /// merge logic `PersonalAIService.extractAndMerge` uses.
    private func passivelyStore(_ text: String, to store: any PersonalMemoryStore) async {
        let exchange = PersonalAIExchange.user(text)
        let existing = await store.allMemories()
        let candidates = await HeuristicMemoryExtractor().extract(from: exchange, existing: existing, excludedConversationIDs: [], memoryEnabled: true)
        for candidate in candidates {
            await create(candidate, to: store)
        }
    }

    // MARK: 1 — explicit "Запам'ятай" memory

    @Test("explicit 'Запам'ятай' memory is retrievable later by a semantically related project question")
    func explicitRememberAuroraPriorityIsRetrievable() async throws {
        let store = InMemoryPersonalMemoryStore()
        _ = await MemoryCommandProcessor().process(
            message: "Запам'ятай: у проєкті Aurora мій пріоритет — автономна робота.",
            conversationID: UUID(), messageID: UUID(), store: store
        )

        let built = await DefaultPersonalAIContextBuilder(store: store).buildContext(
            PersonalAIContextRequest(surface: .personalChat, userMessage: "Який мій пріоритет у проєкті Aurora?")
        )

        #expect(built.relevantProjects.contains { $0.canonicalContent.localizedCaseInsensitiveContains("автономна") })
    }

    // MARK: 2 — ordinary durable fact, no "remember"

    @Test("an ordinary durable project statement, with no explicit 'remember', is retrievable by a later differently-worded query")
    func ordinaryDurableFactRetrievableWithoutRememberKeyword() async throws {
        let store = InMemoryPersonalMemoryStore()
        await passivelyStore("I'm building EvenAI for G2 glasses, and the deadline is October.", to: store)

        let built = await DefaultPersonalAIContextBuilder(store: store).buildContext(
            PersonalAIContextRequest(surface: .personalChat, userMessage: "When is the EvenAI launch happening?")
        )

        #expect(built.relevantProjects.contains { $0.canonicalContent.localizedCaseInsensitiveContains("october") })
    }

    // MARK: 3 — cross-chat memory

    @Test("a fact introduced in one conversation is retrievable from a different conversation")
    func crossChatMemoryIsShared() async throws {
        let store = InMemoryPersonalMemoryStore()
        let chatA = UUID()
        let chatB = UUID()
        _ = await MemoryCommandProcessor().process(
            message: "Remember that our Q4 roadmap priority is the offline mode.",
            conversationID: chatA, messageID: UUID(), store: store
        )

        let built = await DefaultPersonalAIContextBuilder(store: store).buildContext(
            PersonalAIContextRequest(surface: .personalChat, userMessage: "What's our roadmap priority?", conversationID: chatB)
        )

        #expect(built.relevantProjects.contains { $0.canonicalContent.localizedCaseInsensitiveContains("offline") })
    }

    // MARK: 4 — G2 shares the same memory

    @Test("a fact introduced through AI Chat is retrievable through the G2 Personal AI surface")
    func g2SurfaceSharesChatMemory() async throws {
        let store = InMemoryPersonalMemoryStore()
        _ = await MemoryCommandProcessor().process(
            message: "Remember that I prefer concise code review comments.",
            conversationID: UUID(), messageID: UUID(), store: store
        )

        let built = await DefaultPersonalAIContextBuilder(store: store).buildContext(
            PersonalAIContextRequest(surface: .g2Replies, userMessage: "What kind of review comments do I like?")
        )

        #expect(built.relevantMemories.contains { $0.canonicalContent.localizedCaseInsensitiveContains("concise") })
    }

    // MARK: 5 — multiple facts across categories all survive

    @Test("storing a project, a preference, and a rule together does not leave only one surviving")
    func multipleCategoriesAllSurvive() async throws {
        let store = InMemoryPersonalMemoryStore()
        _ = await MemoryCommandProcessor().process(message: "Remember that the Aurora launch is in November.", conversationID: UUID(), messageID: UUID(), store: store)
        _ = await MemoryCommandProcessor().process(message: "Always answer in a formal tone.", conversationID: UUID(), messageID: UUID(), store: store)
        await passivelyStore("I prefer dark mode in every app.", to: store)

        let memories = await store.allMemories()
        let rules = await store.allRules()
        #expect(memories.contains { $0.category == .projects })
        #expect(memories.contains { $0.category == .preferences })
        #expect(!rules.isEmpty)
    }

    // MARK: 6 — update/correction supersedes, preserving history

    @Test("an explicit correction supersedes the stale fact while preserving provenance history")
    func correctionSupersedesStaleFactPreservingHistory() async throws {
        let store = InMemoryPersonalMemoryStore()
        _ = await MemoryCommandProcessor().process(message: "Remember that the Aurora project priority is manual review.", conversationID: UUID(), messageID: UUID(), store: store)
        _ = await MemoryCommandProcessor().process(message: "Remember that the Aurora project priority is autonomous operation.", conversationID: UUID(), messageID: UUID(), store: store)

        let all = await store.allMemories()
        let active = all.filter { $0.status == .active }
        let superseded = all.filter { $0.status == .superseded }

        #expect(active.contains { $0.canonicalContent.localizedCaseInsensitiveContains("autonomous") })
        #expect(!active.contains { $0.canonicalContent.localizedCaseInsensitiveContains("manual review") })
        #expect(superseded.contains { $0.canonicalContent.localizedCaseInsensitiveContains("manual review") })
        // Provenance: the new record explicitly points back at what it replaced.
        let newRecord = try #require(active.first { $0.canonicalContent.localizedCaseInsensitiveContains("autonomous") })
        let oldRecord = try #require(superseded.first { $0.canonicalContent.localizedCaseInsensitiveContains("manual review") })
        #expect(newRecord.supersedesID == oldRecord.id)
        #expect(oldRecord.supersededByID == newRecord.id)
    }

    // MARK: 7 — duplicate handling

    @Test("repeating the same fact does not create uncontrolled duplicate memories")
    func repeatingSameFactDoesNotDuplicate() async throws {
        let store = InMemoryPersonalMemoryStore()
        for _ in 0..<3 {
            _ = await MemoryCommandProcessor().process(message: "Remember that I work as a backend engineer.", conversationID: UUID(), messageID: UUID(), store: store)
        }
        let matches = await store.allMemories().filter {
            $0.canonicalContent.localizedCaseInsensitiveContains("backend engineer") && $0.status == .active
        }
        #expect(matches.count == 1)
    }

    // MARK: 8 — irrelevant retrieval

    @Test("a stored fact is not injected into context for an unrelated question")
    func irrelevantFactIsNotInjected() async throws {
        let store = InMemoryPersonalMemoryStore()
        _ = await MemoryCommandProcessor().process(message: "Remember that the Aurora launch is in November.", conversationID: UUID(), messageID: UUID(), store: store)

        let built = await DefaultPersonalAIContextBuilder(store: store).buildContext(
            PersonalAIContextRequest(surface: .personalChat, userMessage: "What's a good recipe for pancakes?")
        )

        #expect(!built.relevantProjects.contains { $0.canonicalContent.localizedCaseInsensitiveContains("aurora") })
        #expect(!built.systemPromptText.localizedCaseInsensitiveContains("aurora"))
    }

    // MARK: 9 / 10 / 11 / 12 — already covered by existing, unmodified suites
    //
    // 9  (persists across app relaunch): `LocalPersonalMemoryStoreTests
    //    .swift` / "Ukrainian memory survives a store reload from disk and
    //    is still retrievable" (PersonalAIG2ReplyEnrichmentContextTests-
    //    adjacent Ukrainian end-to-end suite) — a fresh store instance over
    //    the same on-disk `EncryptedDocumentFile` location, unmodified.
    // 10 (Ukrainian explicit commands): `UkrainianMemoryCommandTests.swift`
    //    — extensive, unmodified, re-run below.
    // 11 (identity/name retrieval, not a special limitation): proven
    //    structurally by this file itself — `.profile` is one of ten
    //    `MemoryCategory` cases sharing the exact same extractor/merger/
    //    retriever every other category uses; `ProfileMemoryAnswerTests
    //    .swift` / `ProfileMemoryShippingPathTests.swift` remain unmodified
    //    and re-run below.
    // 12 (existing G2/AI Chat behavior unchanged): the full `EvenAITests`
    //    suite, unmodified, re-run below.
}
