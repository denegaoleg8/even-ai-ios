import Testing
import Foundation
@testable import EvenAI

/// PHASE 3 — Slice 3: production composition / wiring.
///
/// The enriching decorator is injected through the SAME `SuggestedReplyGenerating`
/// parameter `AIConversationEngine` already takes; it is constructed from the
/// local `PersonalAIContainer.live` (`.notConfigured` — no CloudKit, no R2, no
/// network) and degrades to the base local generator on every failure.
@Suite("Phase 3: G2 reply enrichment — composition")
struct PersonalAIG2ReplyEnrichmentCompositionTests {

    private func repoFile(_ rel: String) -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
    }

    // MARK: wiring

    @Test("EvenAIApp injects PersonalAIContextEnrichingSuggestedReplyGenerator wrapping LocalSuggestedReplyGenerator, through the existing replyGenerator parameter")
    func appWiresTheDecorator() {
        let app = repoFile("EvenAI/App/EvenAIApp.swift").replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\n", with: "")
        #expect(app.contains("replyGenerator:PersonalAIContextEnrichingSuggestedReplyGenerator("))
        #expect(app.contains("base:LocalSuggestedReplyGenerator()"))
        #expect(app.contains("contextBuilder:PersonalAIContainer.live.contextBuilder"))
        #expect(app.contains("ownerID:{PersonalAIContainer.live.ownerBox.ownerID}"))
        // reads the SAME persisted profile key the engine owns — no engine reference
        #expect(app.contains("com.evenai.liveTranslation.conversationProfile"))
    }

    @Test("AIConversationEngine is NOT modified for Phase 3 — it knows nothing about Personal AI")
    func engineUntouched() {
        let engine = repoFile("EvenAI/App/AIConversationEngine.swift")
        for token in ["PersonalAIContext", "PersonalAIContextBuilding", "PersonalMemoryStore",
                      "PersonalAIContainer", "personalAIContext", "PersonalAIReplyEnrichment"] {
            #expect(!engine.contains(token), "AIConversationEngine references \(token)")
        }
    }

    @Test("the G2 transport / glasses code is NOT modified for Phase 3")
    func transportUntouched() {
        // Single-tap "Ask Personal AI": `MentraGlassesTransport` now
        // broadcasts `GlassesNavigationEvent.askPersonalAIRequested` — an
        // EVENT NAME, exactly like the pre-existing `.returnToLiveRequested`
        // it sits beside, not a dependency on any Personal AI type/module.
        // The transport still "doesn't know what it means" (see that
        // case's own doc comment) — stripped out here as the one named,
        // justified exception before re-asserting nothing else in these
        // files references Personal AI at all.
        let allowedExceptions = ["askPersonalAIRequested"]
        for rel in ["EvenAI/Infrastructure/Glasses/MentraGlassesTransport.swift",
                    "EvenAI/App/GlassesChatProvider.swift"] {
            var src = repoFile(rel)
            for exception in allowedExceptions {
                src = src.replacingOccurrences(of: exception, with: "")
            }
            #expect(!src.contains("PersonalAI"), "\(rel) references PersonalAI beyond the allowed exceptions")
        }
    }

    @Test("the decorator itself imports no networking / backend / CloudKit / R2 type")
    func decoratorHasNoCloudDependency() {
        let src = repoFile("EvenAI/Infrastructure/PersonalAI/PersonalAIReplyEnrichment.swift")
        for token in ["URLSession", "URLRequest", "AuthenticatedAPIClient", "import CloudKit",
                      "CKContainer", "R2BackupStore", "BackupObjectTransport", "Railway",
                      "NetworkSuggestedReplyGenerator", "import Network"] {
            #expect(!src.contains(token), "decorator references \(token)")
        }
    }

    // MARK: constructs + runs with the shipping local state

    @Test("the decorator constructs from PersonalAIContainer.live (.notConfigured) and produces replies")
    func constructsFromLiveContainer() async throws {
        #expect(PersonalAIContainer.live.cloudEnvironment == .notConfigured)

        let baseReplies = [SuggestedReply(originalLanguageText: "OK.", ukrainianText: "Добре.", ordering: 0)]
        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: FakeSuggestedReplyGenerator(defaultReplies: baseReplies),
            contextBuilder: PersonalAIContainer.live.contextBuilder,
            ownerID: { PersonalAIContainer.live.ownerBox.ownerID },
            conversationProfile: { .auto }
        )
        let turn = ConversationTurn.liveConversationTurn(originalText: "hello there", detectedLanguage: "en-US", ukrainianTranslation: "привіт")
        let out = try await sut.generateReplies(for: turn, context: SuggestedReplyContext())
        #expect(out == baseReplies)   // no CloudKit / R2 / network needed
    }

    @Test("the real production base generator, wrapped, still returns replies-or-LocalReplyUnavailableError only")
    func wrappedRealBaseStaysContractual() async {
        let sut = PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: LocalSuggestedReplyGenerator(),
            contextBuilder: PersonalAIContainer.live.contextBuilder,
            ownerID: { nil },                              // anonymous — Personal AI still works locally
            conversationProfile: { .conversation }
        )
        let turn = ConversationTurn.liveConversationTurn(originalText: "Do you want to grab lunch?", detectedLanguage: "en-US", ukrainianTranslation: "…")
        do {
            let out = try await sut.generateReplies(for: turn, context: SuggestedReplyContext())
            #expect(out.count <= 3)
            #expect(!out.isEmpty)   // LightweightLocalReplyGenerator always answers an invitation
        } catch is LocalReplyUnavailableError {
            // acceptable — the FoundationModels tier can be unavailable
        } catch is CancellationError {
            Issue.record("should not cancel")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    // MARK: G2 direct-Personal-AI-intent fix — PRODUCTION composition, not
    // just the decorator constructed in isolation (`PersonalAIG2DirectAnswerTests`
    // proves the decorator's own logic; this proves the exact wiring shape
    // `EvenAIApp.swift`'s `replyGenerator:` parameter actually uses — same
    // `PersonalAIContextEnrichingSuggestedReplyGenerator` wrapping the same
    // `LocalSuggestedReplyGenerator()`, over the same `DefaultPersonalAIContextBuilder`
    // / `MemoryRetriever` / `PersonalAIContextRenderer` chain `PersonalAIContainer
    // .live.contextBuilder` itself is — the ONLY difference is an isolated,
    // synthetic-seeded `InMemoryPersonalMemoryStore` in place of the shared
    // on-disk store, so this test never touches real device state). Physical
    // retest (2026-09-19) found the glasses still showing a generic reply
    // despite this exact class of test already existing at the decorator
    // level — this section is the response: prove it through the REAL
    // production composition shape instead.

    private static func productionComposition(
        store: any PersonalMemoryStore,
        owner: String? = "owner-A"
    ) -> PersonalAIContextEnrichingSuggestedReplyGenerator {
        // Line-for-line the same construction `EvenAIApp.swift` uses for
        // `replyGenerator:`, substituting only the memory store.
        PersonalAIContextEnrichingSuggestedReplyGenerator(
            base: LocalSuggestedReplyGenerator(),
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            ownerID: { owner },
            conversationProfile: { .conversation }
        )
    }

    @Test("production composition: a synthetic profile fact + Ukrainian direct question → direct Personal AI answer path")
    func productionCompositionUkrainianDirectQuestion() async throws {
        let store = InMemoryPersonalMemoryStore()
        // The real, production, natural-language storage path — not a
        // hand-built `MemoryRecord` — so this also proves storage → retrieval
        // → direct-answer is intact end to end, with a synthetic identity.
        _ = await MemoryCommandProcessor().process(
            message: "Remember my name is Zoe Fixture.",
            conversationID: UUID(), messageID: UUID(), store: store
        )

        let sut = Self.productionComposition(store: store)
        let turn = ConversationTurn.liveConversationTurn(
            originalText: "Як мене звати?", detectedLanguage: "uk", ukrainianTranslation: "Як мене звати?"
        )
        let out = try await sut.generateReplies(for: turn, context: SuggestedReplyContext())

        #expect(out.count == 1)
        #expect(out.first?.isDirectAnswer == true)
        #expect(out.first?.originalLanguageText.contains("Zoe Fixture") == true)

        // Closes the loop through the REAL presentation function too — not
        // just the reply array.
        var presentedTurn = turn
        presentedTurn.suggestedReplies = out
        let pages = GlassesPresentationLayer.pages(for: presentedTurn)
        #expect(pages.contains { $0.contains("Personal AI:") })
    }

    @Test("production composition: ordinary conversation still reaches the existing local reply path, no direct-answer marker")
    func productionCompositionOrdinaryConversation() async throws {
        let store = InMemoryPersonalMemoryStore()
        _ = await MemoryCommandProcessor().process(
            message: "Remember my name is Zoe Fixture.",
            conversationID: UUID(), messageID: UUID(), store: store
        )

        let sut = Self.productionComposition(store: store)
        let turn = ConversationTurn.liveConversationTurn(
            originalText: "Do you want to grab lunch?", detectedLanguage: "en-US", ukrainianTranslation: "Хочеш пообідати?"
        )
        do {
            let out = try await sut.generateReplies(for: turn, context: SuggestedReplyContext())
            #expect(out.allSatisfy { $0.isDirectAnswer == false })
            #expect(!out.isEmpty)   // LightweightLocalReplyGenerator always answers an invitation
        } catch is LocalReplyUnavailableError {
            // acceptable — the FoundationModels tier can be unavailable in CI
        }
    }

    // MARK: profile-guidance mapping (the renderer, directly)

    @Test("profile guidance maps every ConversationProfile case")
    func profileGuidanceMapping() {
        #expect(PersonalAIReplyContextRenderer.profileGuidance(for: .conversation).localizedCaseInsensitiveContains("one-to-one"))
        #expect(PersonalAIReplyContextRenderer.profileGuidance(for: .auto).localizedCaseInsensitiveContains("one-to-one"))
        #expect(PersonalAIReplyContextRenderer.profileGuidance(for: .meeting).localizedCaseInsensitiveContains("meeting"))
    }
}
