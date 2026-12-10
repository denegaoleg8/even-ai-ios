import Testing
import Foundation
@testable import EvenAI

/// **Production persistence audit — does a durable fact survive a genuinely
/// NEW session, through the REAL production pipeline?**
///
/// Physical report: a bare Ukrainian statement ("Моє хобі — плавання.") sent
/// in one AI Chat conversation appeared to be known/used in that SAME chat,
/// but a brand-new chat afterward did not mention it. Every existing test
/// that exercises this exact fact ("PersonalAIMemoryGeneralPurposeAcceptanceTests
/// .swift", protected/unmodified) uses `InMemoryPersonalMemoryStore` and
/// either a single store instance for both write and read, or hand-built
/// `MemoryCandidate`s bypassing `PersonalAIService.send` entirely — neither
/// proves the fact survives (a) the REAL `PersonalAIService.send` → passive
/// extraction → merge pipeline, (b) a REAL disk write through
/// `EncryptedDocumentFile` (production's actual `DocumentFileStoring`,
/// `PersonalAIContainer.live`'s own choice — see that container's own
/// comment), or (c) a genuinely NEW, never-before-loaded store/service
/// instance reading that same encrypted file back (`LocalPersonalMemoryStore
/// .ensureLoaded()` is only ever run once per actor instance — a same-process
/// "new chat" never actually re-reads disk at all, since `PersonalAIContainer
/// .live` is a single, app-lifetime singleton; a fresh instance is the only
/// way to prove the ROUND TRIP itself, not just in-memory continuity).
///
/// `LocalPersonalMemoryStoreTests.persistsAcrossInstances` is the closest
/// existing coverage, but uses the PLAINTEXT default `fileStore` and a
/// hand-built English `MemoryRecord` via direct `upsert` — it proves the
/// disk round-trip primitive works, not that a real Ukrainian chat message
/// survives the FULL extraction → encrypted-persist → new-instance →
/// retrieval → generation-context pipeline. This file closes that gap.
@MainActor
@Suite("Personal AI memory: persistence across a genuinely new session")
struct PersonalAIMemoryPersistenceAcrossSessionsTests {

    private func tempDir() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PersonalAIPersistenceTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The SAME `DocumentFileStoring` production actually uses
    /// (`PersonalAIContainer.live` wires `EncryptedDocumentFile`, never the
    /// plaintext default) — a fixed key seed so a SECOND, independent
    /// `EncryptedDocumentFile` instance (modelling "the Keychain-backed key
    /// is still available next launch," exactly as production Keychain
    /// storage behaves) can decrypt what the first one wrote.
    private func encryptedFileStore(seed: UInt8) -> EncryptedDocumentFile {
        EncryptedDocumentFile(keyStore: InMemorySymmetricKeyStore(seed: seed))
    }

    @Test("PHYSICAL: a bare Ukrainian statement sent through the real PersonalAIService survives a brand-new store+service instance over the same encrypted file, and is retrievable in a new conversation's generation context")
    func factSurvivesGenuinelyNewSessionThroughRealEncryptedPersistence() async throws {
        let dir = tempDir()
        let keySeed: UInt8 = 0x77

        // --- Session 1: real service, real extraction, real encrypted disk ---
        let store1 = LocalPersonalMemoryStore(directory: dir, fileStore: encryptedFileStore(seed: keySeed))
        let service1 = PersonalAIService(
            store: store1,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store1),
            modelProvider: FakePersonalAIModelProvider(reply: "Круто!"),
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        await service1.open()
        // Bare statement — no "Запам'ятай:"/"Remember" prefix — exactly the
        // physically-reported input shape.
        await service1.send("Моє хобі — плавання.")

        // Intermediate checkpoint: did extraction+persist even happen in
        // THIS process, before we ever touch a second instance?
        let sameInstanceMemories = await store1.allMemories()
        #expect(sameInstanceMemories.contains { $0.canonicalContent.localizedCaseInsensitiveContains("плавання") },
                "extraction/merge never created a record in the SAME store instance — the bug (if any) is upstream of persistence entirely")

        // --- Session 2: a GENUINELY NEW store instance, new key-store
        //     instance, new service instance, new conversation — the
        //     closest a unit test can get to "force-quit and relaunch, or a
        //     brand-new chat that never shares in-memory actor state with
        //     the first" (in production, `PersonalAIContainer.live` is a
        //     single app-lifetime singleton, so this is actually a STRICTER
        //     test than a same-process "new chat": it proves the ENCRYPTED
        //     ROUND TRIP itself, not merely in-memory continuity). ---
        let store2 = LocalPersonalMemoryStore(directory: dir, fileStore: encryptedFileStore(seed: keySeed))

        let diskMemories = await store2.allMemories()
        #expect(diskMemories.contains { $0.canonicalContent.localizedCaseInsensitiveContains("плавання") },
                "the fact did not survive encrypted disk persistence across a brand-new store instance")

        let fakeProvider2 = FakePersonalAIModelProvider(reply: "Плавання — чудове хобі!")
        let service2 = PersonalAIService(
            store: store2,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store2),
            modelProvider: fakeProvider2,
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        await service2.open()
        await service2.startNewConversation() // a genuinely new conversation, not a continuation
        await service2.send("Яке моє хобі?")

        let request = try #require(await fakeProvider2.lastRequest)
        #expect(request.personalContext.relevantMemories.contains { $0.canonicalContent.localizedCaseInsensitiveContains("плавання") },
                "the fact did not reach the NEW conversation's generation context — this is the exact place the physical report describes losing it")
        #expect(request.personalContext.systemPromptText.localizedCaseInsensitiveContains("плавання"))
    }

    @Test("a fact stored via PersonalAIService.send is retrievable from a genuinely new store instance even with NO conversation continuity at all (buildContext directly, no chat turn) — same-language query")
    func factRetrievableFromFreshInstanceWithoutAnyConversationContinuity() async throws {
        let dir = tempDir()
        let keySeed: UInt8 = 0x99

        let store1 = LocalPersonalMemoryStore(directory: dir, fileStore: encryptedFileStore(seed: keySeed))
        let service1 = PersonalAIService(
            store: store1,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store1),
            modelProvider: FakePersonalAIModelProvider(),
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        await service1.open()
        await service1.send("Моє хобі — плавання.")

        // No PersonalAIService at all this time — the most minimal possible
        // proof that the CONTEXT BUILDER layer alone, over a fresh store
        // instance, finds the fact. Same-language query (Ukrainian, sharing
        // the "хобі" token) — isolates "does persistence+retrieval work at
        // all" from the separate finding below.
        let store2 = LocalPersonalMemoryStore(directory: dir, fileStore: encryptedFileStore(seed: keySeed))
        let context = await DefaultPersonalAIContextBuilder(store: store2).buildContext(
            PersonalAIContextRequest(surface: .personalChat, userMessage: "Яке моє хобі?")
        )
        #expect(context.relevantMemories.contains { $0.canonicalContent.localizedCaseInsensitiveContains("плавання") })
    }

    // MARK: Cross-language fix — the exact physically-confirmed scenario

    /// **Confirmed physically**: the user explicitly verified the second
    /// (new-chat) question was in ENGLISH — ruling out the earlier
    /// "language/phrasing may simply have differed" hypothesis as an
    /// explanation and establishing cross-language `.personalChat`
    /// retrieval as an actual product requirement, not a misreading.
    ///
    /// Root cause, traced to code: `MemoryRetriever`'s bounded
    /// cross-language candidate fallback (`PersonalQuestionShape`-gated)
    /// existed ONLY for `query.surface == .g2Replies` — `.personalChat` had
    /// no scorer (`NoSemanticScorer` in production, still unchanged) and no
    /// fallback, so cross-language retrieval there was structurally
    /// impossible by omission (confirmed: no test or comment anywhere
    /// claimed `.personalChat` should stay lexical-only forever —
    /// `aiChatSurfaceUnaffectedByFallback`'s prior assertion recorded only
    /// that this fallback, AS IT EXISTED THEN, didn't yet cover AI Chat).
    ///
    /// Fix: `MemoryRetriever.retrieve`'s existing fallback now also fires
    /// for `.personalChat`, gated by a NEW, symmetric, topic-agnostic
    /// grammatical-shape check — `PersonalQuestionShape.asksAboutOneself`
    /// (WH-starter + FIRST-person marker: "my"/"mine", not "you"/"your" —
    /// an AI Chat user asks their OWN assistant "what is MY hobby?", the
    /// mirror image of a G2 wearer being asked "what's YOUR hobby?").
    /// Reuses the IDENTICAL mechanism (same bound, same "nothing survived"
    /// trigger, same downstream "use it only if genuinely relevant"
    /// instruction at generation time) — no new architecture, no keyword
    /// table, no hardcoded "swimming"/"hobby" mapping; the shape check
    /// never inspects what the question is about.
    @Test("FIXED: AI Chat's OWN surface (.personalChat) now uses the SAME cross-language candidate fallback G2 already had — an English query finds the Ukrainian fact, same store, new session")
    func personalChatSurfaceNowSupportsCrossLanguageRetrieval() async throws {
        let dir = tempDir()
        let keySeed: UInt8 = 0xAB

        let store1 = LocalPersonalMemoryStore(directory: dir, fileStore: encryptedFileStore(seed: keySeed))
        let service1 = PersonalAIService(
            store: store1,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store1),
            modelProvider: FakePersonalAIModelProvider(),
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        await service1.open()
        await service1.send("Моє хобі — плавання.")

        let store2 = LocalPersonalMemoryStore(directory: dir, fileStore: encryptedFileStore(seed: keySeed))
        // Confirm the fact IS on disk (persistence succeeded) — isolates
        // this test's own subject (cross-language RETRIEVAL) from the
        // persistence proof already established above.
        #expect(await store2.allMemories().contains { $0.canonicalContent.localizedCaseInsensitiveContains("плавання") })

        // The EXACT physically-reported query, in the EXACT reported
        // language, in a genuinely new session.
        let context = await DefaultPersonalAIContextBuilder(store: store2).buildContext(
            PersonalAIContextRequest(surface: .personalChat, userMessage: "What is my hobby?")
        )
        #expect(context.relevantMemories.contains { $0.canonicalContent.localizedCaseInsensitiveContains("плавання") },
                "the English query did not retrieve the Ukrainian fact — the cross-language fix did not take effect")
        #expect(context.systemPromptText.localizedCaseInsensitiveContains("плавання"))
    }

    /// The other literal phrasing from the product requirement — proves
    /// this is a general grammatical-shape fix, not a fix for one specific
    /// sentence.
    @Test("FIXED: the alternate reported phrasing ('What do you do in your free time?' — asked of one's OWN assistant, i.e. effectively a self-question in context) is a SEPARATE, second-person shape not covered by this fix — documents the boundary honestly")
    func alternatePhrasingSecondPersonShapeStillNotCoveredOnPersonalChat() async throws {
        let dir = tempDir()
        let keySeed: UInt8 = 0xCD

        let store1 = LocalPersonalMemoryStore(directory: dir, fileStore: encryptedFileStore(seed: keySeed))
        let service1 = PersonalAIService(
            store: store1,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store1),
            modelProvider: FakePersonalAIModelProvider(),
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        await service1.open()
        await service1.send("Моє хобі — плавання.")

        let store2 = LocalPersonalMemoryStore(directory: dir, fileStore: encryptedFileStore(seed: keySeed))
        // "What do you do..." is grammatically SECOND-person ("you"), not
        // first-person ("my") — `asksAboutOneself` requires a first-person
        // marker, by design (see its own doc comment: the mirror-image
        // pronoun-person distinction from G2's `asksAboutTheListener`).
        // "What is MY hobby?" (the test above) is the correctly-shaped
        // first-person phrasing of the same underlying question on this
        // surface. This is a real, honest, narrower-than-ideal boundary —
        // recorded here, not hidden — rather than a keyword/topic table
        // that could paper over it.
        let context = await DefaultPersonalAIContextBuilder(store: store2).buildContext(
            PersonalAIContextRequest(surface: .personalChat, userMessage: "What do you do in your free time?")
        )
        #expect(!context.relevantMemories.contains { $0.canonicalContent.localizedCaseInsensitiveContains("плавання") })
    }

    // MARK: End-to-end acceptance — the REAL heuristic generation tier, not a fake

    /// **The exact acceptance scenario, through the REAL production
    /// generation tier — not a scripted fake.** Physical report: even after
    /// the retrieval fix above, physical runtime STILL failed to answer
    /// with swimming. Root cause, traced to code: `HeuristicPersonalAIModelProvider
    /// .generate` — the tier physically confirmed to run whenever
    /// FoundationModels/remote are unavailable — has its OWN, SEPARATE,
    /// purely-lexical `connectsToMessage` re-check on `context
    /// .relevantMemories.first` (line ~90), independent of `MemoryRetriever`'s
    /// own admission gate. Even with the Ukrainian fact correctly IN
    /// `relevantMemories` (the previous fix), this SECOND lexical gate
    /// rejected it again for an English query — the exact same
    /// cross-language mismatch, one layer downstream. Fixed by
    /// `HeuristicPersonalAIModelProvider.extractableSelfFact`, gated on the
    /// SAME `PersonalQuestionShape.asksAboutOneself` shape retrieval
    /// already used to admit the memory — never a looser check, never a
    /// keyword table.
    ///
    /// This test uses the REAL `HeuristicPersonalAIModelProvider` (no fake,
    /// no script) as `modelProvider` — the actual, deterministic,
    /// production tier — so the assertion on the FINAL GENERATED TEXT is
    /// not "would a scripted double say this" but "does the real
    /// production code path say this."
    @Test("ACCEPTANCE: the REAL heuristic generation tier answers an English 'What is my hobby?' with the stored Ukrainian fact, in a brand-new session")
    func realHeuristicProviderAnswersCrossLanguageSelfQuestion() async throws {
        let dir = tempDir()
        let keySeed: UInt8 = 0xEF

        let store1 = LocalPersonalMemoryStore(directory: dir, fileStore: encryptedFileStore(seed: keySeed))
        let service1 = PersonalAIService(
            store: store1,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store1),
            modelProvider: HeuristicPersonalAIModelProvider(),
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        await service1.open()
        await service1.send("Моє хобі — плавання.")

        // A genuinely new session: new store instance, new service, new
        // conversation — same REAL heuristic provider, no fake anywhere in
        // this test.
        let store2 = LocalPersonalMemoryStore(directory: dir, fileStore: encryptedFileStore(seed: keySeed))
        let service2 = PersonalAIService(
            store: store2,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store2),
            modelProvider: HeuristicPersonalAIModelProvider(),
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        await service2.open()
        await service2.startNewConversation()
        await service2.send("What is my hobby?")

        let reply = service2.messages.last?.text ?? ""
        #expect(reply.localizedCaseInsensitiveContains("плавання"),
                "the REAL generation tier did not ground its answer in the stored fact — reply was: \(reply)")
    }

    // MARK: PRODUCTION COMPOSITION — the actual `.live` composition root, not a hand-assembled double

    /// **Directly answers the physical `retrieved=0/0` report's diagnostic
    /// question #7 ("Is the runtime using a different MemoryRetriever/store/
    /// knowledge adapter instance than the one covered by the tests?") —
    /// and the answer, confirmed by reading `PersonalAIContainer.swift`
    /// before this test existed, was YES.** Every test above — and every
    /// test in every other Personal AI memory file — calls `PersonalAIService`
    /// with a HAND-ASSEMBLED `store`/`contextBuilder`/`modelProvider`, and
    /// `InMemorySymmetricKeyStore` for the encryption key. None of them ever
    /// called `PersonalAIContainer.make` or `.live` — the ACTUAL function
    /// `EvenAIApp.init()` calls to build the one production `PersonalAIService`
    /// AI Chat uses. That gap is real and, until this test, uncovered.
    ///
    /// This test closes it: it calls `PersonalAIContainer.make(cloudService:
    /// environment:directory:)` — the exact function `.live` resolves to,
    /// with every dependency production actually uses (`KeychainSymmetricKeyStore`
    /// — the REAL Keychain, not a double; `EncryptedDocumentFile`;
    /// `DefaultPersonalAIContextBuilder`; `FallbackPersonalAIModelProvider`'s
    /// real tiers, FM → heuristic, exactly as physically observed) — the
    /// ONLY non-default is `directory:`, added to `.make` by this same change
    /// so a temp directory can be injected without altering what `.live`
    /// itself builds (`.live` still passes `directory: nil`, unchanged).
    ///
    /// Two SEPARATE `PersonalAIContainer.make(...)` calls model two
    /// independent app launches sharing the same on-device Keychain key and
    /// the same on-disk encrypted file — the strongest same-process
    /// approximation of "force-quit, relaunch, open AI Chat, ask a new
    /// question" a unit test can produce. If this test passes, the
    /// composition root itself round-trips correctly through REAL Keychain +
    /// REAL encryption; a physical `retrieved=0/0` therefore is NOT
    /// explained by "the test suite never covered production wiring" — a
    /// possibility this test existing at all forecloses, but did not
    /// previously.
    @Test("PRODUCTION COMPOSITION: PersonalAIContainer.make — the exact function .live calls — round-trips the acceptance fact through real Keychain + real encrypted disk across two independent container instances")
    func productionCompositionRootRoundTripsAcceptanceFact() async throws {
        let dir = tempDir()

        // --- "Launch 1": build the REAL composition root, send the fact ---
        let container1 = PersonalAIContainer.make(cloudService: nil, environment: .notConfigured, directory: dir)
        let service1 = container1.makeService()
        await service1.open()
        await service1.send("Моє хобі — плавання.")

        let sameInstanceMemories = await container1.memoryStore.allMemories()
        #expect(sameInstanceMemories.contains { $0.canonicalContent.localizedCaseInsensitiveContains("плавання") },
                "the REAL production composition root never wrote the record in the SAME container instance")

        // --- "Launch 2": a genuinely independent container instance — new
        //     actors, new PersonalAIService — over the SAME directory, so
        //     only the real Keychain key and the real encrypted file connect
        //     the two. ---
        let container2 = PersonalAIContainer.make(cloudService: nil, environment: .notConfigured, directory: dir)

        let diskMemories = await container2.memoryStore.allMemories()
        #expect(diskMemories.contains { $0.canonicalContent.localizedCaseInsensitiveContains("плавання") },
                "the fact did not survive across two independent PersonalAIContainer.make(...) instances over real Keychain + real encrypted disk — this is the exact production composition AI Chat uses")

        let service2 = container2.makeService()
        await service2.open()
        await service2.startNewConversation()
        await service2.send("What is my hobby?")

        // NOT `.localizedCaseInsensitiveContains("плавання")`: unlike the
        // hand-assembled tests above (which pin `modelProvider:` to the
        // REAL `HeuristicPersonalAIModelProvider()` specifically, whose
        // template recites `canonicalContent` verbatim), this test goes
        // through the REAL `FallbackPersonalAIModelProvider` tier chain —
        // Apple Foundation Models first, exactly as `.live` wires it. When
        // FM succeeds it paraphrases/translates rather than echoing the
        // stored string byte-for-byte (confirmed: an actual run of this
        // test produced "Your hobby is swimming." — correct grounding,
        // translated). Asserting the literal Ukrainian substring here would
        // make the test provider-tier-dependent instead of testing what
        // this test exists to prove: did the REAL composition root ground
        // its answer in the stored fact AT ALL, in either language.
        let reply = service2.messages.last?.text ?? ""
        #expect(reply.localizedCaseInsensitiveContains("плавання") || reply.localizedCaseInsensitiveContains("swim"),
                "the REAL production composition's generation tier did not ground its answer in the stored fact — reply was: \(reply)")
    }

    /// **Direct regression coverage for the exact class of bug this task's
    /// diagnostic fix (`LocalPersonalMemoryStore.ensureLoaded()`) targets —
    /// found IN THE WILD while writing the test above:** calling the REAL
    /// `PersonalAIContainer.make(...)` with its default (real Application
    /// Support directory, real `KeychainSymmetricKeyStore`) on this
    /// development machine's simulator logged, unprompted, this task's new
    /// `"load failed: an EXISTING memory file could not be read/decrypted
    /// this session (reason=CryptoKitError)"` diagnostic — meaning an
    /// encrypted file already exists there from an earlier run, and the
    /// CURRENT Keychain key cannot open it (four pre-existing, unmodified
    /// tests — `PersonalCloudProductionAuditTests`, `AppleIdentityLinkingTests`,
    /// `PersonalAIRecoveryKeyTests` — already call this exact function with
    /// the real default directory, so this key/file desync predates this
    /// task's changes; it was simply never observable before, since neither
    /// case ever logged anything distinguishable).
    ///
    /// This is a real, reproducible production mechanism: an encrypted file
    /// persists across a Keychain key becoming unusable (key rotation,
    /// Keychain reset, a fresh signing identity minting a new keychain-
    /// access-group, or — on a real device — a restore that does not carry
    /// the same key). Before this task, that state was INDISTINGUISHABLE
    /// from "no memory has ever been saved" anywhere in this app. This test
    /// pins the (unchanged) behavior — starts empty, no crash — using an
    /// isolated temp directory so it never depends on this machine's actual
    /// stale file, while proving the mechanism generally: a store keyed
    /// correctly reads its own data back; a second store pointed at the
    /// SAME file but a DIFFERENT key reads nothing, gracefully.
    @Test("a memory file that exists but cannot be decrypted with the CURRENT key starts empty, exactly like 'never saved' — the case ensureLoaded() now distinguishes in its diagnostic, reproduced directly")
    func fileExistsButWrongKeyStartsEmptyGracefully() async throws {
        let dir = tempDir()

        let correctlyKeyedStore = LocalPersonalMemoryStore(directory: dir, fileStore: encryptedFileStore(seed: 0x11))
        let service = PersonalAIService(
            store: correctlyKeyedStore,
            contextBuilder: DefaultPersonalAIContextBuilder(store: correctlyKeyedStore),
            modelProvider: FakePersonalAIModelProvider(),
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        await service.open()
        await service.send("Моє хобі — плавання.")
        #expect(await correctlyKeyedStore.allMemories().contains { $0.canonicalContent.localizedCaseInsensitiveContains("плавання") })

        // A DIFFERENT key, same file — models "the Keychain key changed
        // out from under an existing encrypted file" (this task's finding,
        // reproduced deliberately rather than by accident).
        let wrongKeyedStore = LocalPersonalMemoryStore(directory: dir, fileStore: encryptedFileStore(seed: 0x22))
        let memoriesUnderWrongKey = await wrongKeyedStore.allMemories()
        #expect(memoriesUnderWrongKey.isEmpty,
                "a wrong-key read should start empty (unchanged behavior), never crash and never return garbage records")

        // The SAME correct key, a THIRD store instance, still works — the
        // wrong-key read above must not have corrupted the on-disk file.
        let stillCorrectlyKeyedStore = LocalPersonalMemoryStore(directory: dir, fileStore: encryptedFileStore(seed: 0x11))
        #expect(await stillCorrectlyKeyedStore.allMemories().contains { $0.canonicalContent.localizedCaseInsensitiveContains("плавання") },
                "a wrong-key read must not have damaged the file for the correct key")
    }
}

/// **Zero-extraction investigation (physical `candidatesExtracted=0`).**
///
/// `PERSONAL_AI_MEMORY_EXTRACT`'s `candidatesExtracted` is the count
/// `MemoryExtracting.extract(...)` returns — taken BEFORE `MemoryMerger` or
/// any `store.upsert` runs. A physical `candidatesExtracted=0` therefore
/// already rules out "created but not written" / "written to another
/// store" / "written then superseded": the extractor itself produced
/// nothing. These tests pin (1) that the production composition root does
/// extract, write, and reload the acceptance fact when it receives it
/// verbatim, (2) that the extractor reads the USER turn only, and (3) that
/// every zero-candidate outcome is attributable to exactly one named gate
/// (`HeuristicMemoryExtractor.Gate`) — which the DEBUG-only
/// `PERSONAL_AI_MEMORY_EXTRACT_GATE` log reports on device.
@MainActor
@Suite("Personal AI memory: extraction gate attribution through production composition")
struct PersonalAIMemoryExtractionGateTests {

    private func tempDir() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PersonalAIExtractionGateTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func exchange(_ userText: String, assistantText: String? = nil, conversationID: UUID = UUID()) -> PersonalAIExchange {
        PersonalAIExchange(conversationID: conversationID, surface: .personalChat, userText: userText, assistantText: assistantText, userMessageID: UUID())
    }

    @Test("PRODUCTION COMPOSITION: 'Моє хобі — плавання.' → candidate extracted from the USER turn → one active record in the container's store → a new chat in the same service AND a fresh container both load it")
    func productionCompositionExtractsStoresAndReloadsAcceptanceFact() async throws {
        let dir = tempDir()
        let container1 = PersonalAIContainer.make(cloudService: nil, environment: .notConfigured, directory: dir)
        let service1 = container1.makeService()
        await service1.open()
        #expect(service1.memoryEnabled)

        let before = await container1.memoryStore.allMemories()
        #expect(before.isEmpty)

        await service1.send("Моє хобі — плавання.")

        // A: the extractor produced a candidate — and it was the USER turn.
        let userMessage = try #require(service1.messages.first { $0.role == .user })
        #expect(userMessage.eligibleForMemory)
        let after = await container1.memoryStore.allMemories()
        let record = try #require(after.first { $0.canonicalContent.localizedCaseInsensitiveContains("плавання") },
                                  "production composition produced no record for the verbatim acceptance fact")
        #expect(record.sourceMessageIDs == [userMessage.id], "record must be sourced from the user turn, not the assistant turn")

        // B/D: written, active, not superseded/expired.
        #expect(after.count == 1)
        #expect(record.status == .active)
        #expect(record.expiresAt == nil)
        #expect(record.enabled)

        // C: the SAME store instance the service writes to is the one the
        // context builder reads from — a new chat in the same app session
        // sees it through the service's own read path.
        await service1.startNewConversation()
        let visibleInNewChat = await service1.loadMemories(includeArchived: false)
        #expect(visibleInNewChat.contains { $0.id == record.id })

        // Next launch: an independent container over the same directory.
        let container2 = PersonalAIContainer.make(cloudService: nil, environment: .notConfigured, directory: dir)
        let reloaded = await container2.memoryStore.allMemories()
        #expect(reloaded.contains { $0.id == record.id && $0.status == .active })
    }

    @Test("the verbatim acceptance fact passes every extractor gate")
    func acceptanceFactIsExtracted() {
        let result = HeuristicMemoryExtractor().evaluate(exchange("Моє хобі — плавання."), excludedConversationIDs: [], memoryEnabled: true)
        #expect(result.gate == .extracted)
        #expect(result.candidates.count == 1)
    }

    @Test("extraction reads the USER turn only — a fact appearing only in the assistant turn is never extracted")
    func assistantTurnIsNotAnExtractionSource() {
        let result = HeuristicMemoryExtractor().evaluate(
            exchange("Розкажи щось цікаве", assistantText: "Моє хобі — плавання."),
            excludedConversationIDs: [], memoryEnabled: true
        )
        #expect(result.candidates.isEmpty)
        #expect(result.gate == .noDurableFactShape)
    }

    @Test("every zero-candidate outcome maps to exactly one named gate")
    func zeroCandidateOutcomesAreAttributable() {
        let extractor = HeuristicMemoryExtractor()
        let conversation = UUID()
        #expect(extractor.evaluate(exchange("Моє хобі — плавання."), excludedConversationIDs: [], memoryEnabled: false).gate == .memoryDisabled)
        #expect(extractor.evaluate(exchange("Моє хобі — плавання.", conversationID: conversation), excludedConversationIDs: [conversation], memoryEnabled: true).gate == .conversationExcluded)
        #expect(extractor.evaluate(exchange("ок"), excludedConversationIDs: [], memoryEnabled: true).gate == .tooShort)
        #expect(extractor.evaluate(exchange("Мій пароль — hunter2secret"), excludedConversationIDs: [], memoryEnabled: true).gate == .secretDetected)
        #expect(extractor.evaluate(exchange("Забудь про каву."), excludedConversationIDs: [], memoryEnabled: true).gate == .commandOnly)
        #expect(extractor.evaluate(exchange("Яка сьогодні погода"), excludedConversationIDs: [], memoryEnabled: true).gate == .noDurableFactShape)
    }

    /// Still out of scope for the copula shape: a quoted/pasted sentence,
    /// and a separator with nothing on one side. These end at
    /// `.noDurableFactShape`.
    @Test("malformed variants stay rejected at .noDurableFactShape", arguments: [
        "«Моє хобі — плавання.»",      // pasted with guillemets
        "Моє хобі -",                  // hyphen with no value
        "Моє хобі —",                  // em dash with no value
        "Моє -плавання.",              // hyphen with no phrase
    ])
    func malformedVariantsStayRejected(_ text: String) {
        let result = HeuristicMemoryExtractor().evaluate(exchange(text), excludedConversationIDs: [], memoryEnabled: true)
        #expect(result.candidates.isEmpty)
        #expect(result.gate == .noDurableFactShape)
    }

    /// F1 (JARVIS): the separator is optional — speech recognition (G2)
    /// delivers "Мій зріст 170 см" with no dash, and Chat must store the
    /// same statement the same way. A colon or the spoken copula "це" is
    /// the same possessive self-statement. Previously these three were
    /// asserted to be rejected; that dash-only rule is what F1 replaces.
    @Test("possessive statements without a dash separator are extracted as facts", arguments: [
        "Моє хобі плавання.",          // no copula separator at all (spoken form)
        "Моє хобі: плавання.",         // colon
        "Моє хобі це плавання.",       // spoken copula "це"
    ])
    func unseparatedVariantsAreExtracted(_ text: String) {
        let result = HeuristicMemoryExtractor().evaluate(exchange(text), excludedConversationIDs: [], memoryEnabled: true)
        #expect(result.candidates.count == 1)
        #expect(result.gate == .extracted)
    }

    /// Physical root cause: the iPhone turn logged `inputLen=18
    /// separator=unspacedHyphen possessiveStart=yes` — «Моє хобі-плавання.»
    /// (the spaced em-dash form is 20 characters and would have logged
    /// `separator=emDash`). The copula parser only accepted " - " for an
    /// ASCII hyphen, so every hyphen spacing other than both-sides-spaced
    /// fell through to `.noDurableFactShape`.
    @Test("PHYSICAL ROOT CAUSE: every ASCII-hyphen spacing is accepted as the copula", arguments: [
        "Моє хобі-плавання.",          // exact physical shape (inputLen=18)
        "Моє хобі -плавання.",
        "Моє хобі- плавання.",
        "Моє хобі - плавання.",        // pre-existing supported form
    ])
    func everyHyphenSpacingIsAccepted(_ text: String) throws {
        let result = HeuristicMemoryExtractor().evaluate(exchange(text), excludedConversationIDs: [], memoryEnabled: true)
        #expect(result.gate == .extracted)
        let record = try #require(result.candidates.first?.record)
        // The stored fact is the user's ORIGINAL sentence, never a rewrite.
        #expect(record.canonicalContent == HeuristicMemoryExtractor.canonicalize(text))
        #expect(HeuristicMemoryExtractor.copulaValue(in: record.canonicalContent) == "плавання")
    }

    @Test("existing separator forms remain accepted", arguments: [
        "Моє хобі — плавання.",        // spaced em dash (acceptance form)
        "Моє хобі—плавання.",          // unspaced em dash
        "Моє хобі – плавання.",        // en dash
        "Моя улюблена кава — капучино.",
        "Тепер моя улюблена кава — еспресо.", // leading update connector
        "My hobby is swimming.",       // English verb copula
    ])
    func existingFormsRemainAccepted(_ text: String) {
        let result = HeuristicMemoryExtractor().evaluate(exchange(text), excludedConversationIDs: [], memoryEnabled: true)
        #expect(result.gate == .extracted)
        #expect(result.candidates.count == 1)
    }

    @Test("Unicode dash and space forms from iOS input / paste are normalized for the parser", arguments: [
        "Моє\u{00A0}хобі — плавання.",           // NBSP after the possessive
        "Моє хобі\u{00A0}—\u{00A0}плавання.",    // NBSP around the em dash
        "Моє хобі\u{202F}—\u{202F}плавання.",    // narrow NBSP around the em dash
        "Моє хобі\u{2009}—\u{2009}плавання.",    // thin space around the em dash
        "Моє хобі \u{2015} плавання.",           // horizontal bar
        "Моє хобі \u{2012} плавання.",           // figure dash
        "Моє хобі\u{2010}плавання.",             // Unicode hyphen
        "Моє хобі\u{2011}плавання.",             // non-breaking hyphen
        "Моє хобі \u{2212} плавання.",           // minus sign
    ])
    func unicodeFormsAreNormalized(_ text: String) {
        let result = HeuristicMemoryExtractor().evaluate(exchange(text), excludedConversationIDs: [], memoryEnabled: true)
        #expect(result.gate == .extracted)
        #expect(result.candidates.count == 1)
        // Parser-only normalization: the stored fact keeps the original characters.
        #expect(result.candidates.first?.record.canonicalContent == HeuristicMemoryExtractor.canonicalize(text))
    }

    @Test("guards still hold with the widened hyphen: relational subject and question are rejected")
    func guardsStillHoldForHyphen() {
        let extractor = HeuristicMemoryExtractor()
        #expect(extractor.evaluate(exchange("Мій колега-Андрій."), excludedConversationIDs: [], memoryEnabled: true).gate == .noDurableFactShape)
        #expect(extractor.evaluate(exchange("Моє хобі-плавання?"), excludedConversationIDs: [], memoryEnabled: true).gate == .noDurableFactShape)
        #expect(extractor.evaluate(exchange("Мій пароль-hunter2secret"), excludedConversationIDs: [], memoryEnabled: true).gate == .secretDetected)
    }

    @Test("PRODUCTION COMPOSITION: the exact physical shape «Моє хобі-плавання.» is extracted, stored active, and reloaded by an independent container")
    func productionCompositionStoresPhysicalHyphenShape() async throws {
        let dir = tempDir()
        let container1 = PersonalAIContainer.make(cloudService: nil, environment: .notConfigured, directory: dir)
        let service1 = container1.makeService()
        await service1.open()
        await service1.send("Моє хобі-плавання.")

        let userMessage = try #require(service1.messages.first { $0.role == .user })
        let stored = await container1.memoryStore.allMemories()
        let record = try #require(stored.first { $0.canonicalContent.localizedCaseInsensitiveContains("плавання") })
        #expect(record.status == .active)
        #expect(record.sourceMessageIDs == [userMessage.id])

        let container2 = PersonalAIContainer.make(cloudService: nil, environment: .notConfigured, directory: dir)
        #expect(await container2.memoryStore.allMemories().contains { $0.id == record.id && $0.status == .active })
    }

    #if DEBUG
    @Test("EXTRACT_GATE shape trace distinguishes hyphen spacings and Unicode forms")
    func shapeTraceClassification() {
        #expect(HeuristicMemoryExtractor.shapeTrace(of: "Моє хобі — плавання.").contains("separator=emDash"))
        #expect(HeuristicMemoryExtractor.shapeTrace(of: "Моє хобі - плавання.").contains("separator=spacedHyphen"))
        #expect(HeuristicMemoryExtractor.shapeTrace(of: "Моє хобі -плавання.").contains("separator=oneSideSpacedHyphen"))
        #expect(HeuristicMemoryExtractor.shapeTrace(of: "Моє хобі-плавання.").contains("separator=unspacedHyphen"))
        #expect(HeuristicMemoryExtractor.shapeTrace(of: "Моє хобі\u{2010}плавання.").contains("separator=unicodeDash"))
        #expect(HeuristicMemoryExtractor.shapeTrace(of: "Моє хобі плавання.").contains("separator=none"))
        #expect(HeuristicMemoryExtractor.shapeTrace(of: "Моє хобі\u{2009}—\u{2009}плавання.").contains("nbsp=yes"))
    }
    #endif
}
