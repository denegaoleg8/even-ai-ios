import Testing
import Foundation
@testable import EvenAI

/// Slice 1 — the derived, rebuildable vector store. Proves it is safe to
/// lose (canonical memory untouched), version-aware, revision-aware, and a
/// strict no-op under `NoSemanticScorer`.
@Suite("Personal AI: embedding vector index")
struct EmbeddingVectorIndexTests {

    private func tempDir() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("evi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func mem(_ content: String, revision: Int = 0) -> MemoryRecord {
        var r = MemoryRecord(category: .preferences, canonicalContent: content)
        r.revision = revision
        return r
    }

    @Test("NoSemanticScorer → refreshStale and rebuild write nothing")
    func inertScorerIsNoOp() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = EmbeddingVectorIndex(directory: dir)
        let records = [mem("Я віддаю перевагу еспресо."), mem("I live in Kyiv.")]

        let written = await index.refreshStale(among: records, using: NoSemanticScorer())
        #expect(written == 0)
        await index.rebuild(from: records, using: NoSemanticScorer())
        #expect(await index.count == 0)
        #expect(await index.vector(for: records[0].id) == nil)
    }

    @Test("refreshStale embeds and persists; a reloaded index still has the vectors")
    func embedsAndPersists() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let scorer = ScriptedSemanticScorer(groups: [["a", "b"]])
        let records = [mem("a"), mem("b")]

        let index = EmbeddingVectorIndex(directory: dir)
        let written = await index.refreshStale(among: records, using: scorer)
        #expect(written == 2)

        let reloaded = EmbeddingVectorIndex(directory: dir)
        #expect(await reloaded.vector(for: records[0].id) != nil)
        #expect(await reloaded.vectors(for: records.map(\.id)).count == 2)
    }

    @Test("staleIDs flags: missing, different model, changed revision")
    func staleDetection() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let scorer = ScriptedSemanticScorer(modelIdentifier: "m1", groups: [["x", "y", "z"]])
        var records = [mem("x", revision: 0), mem("y", revision: 0), mem("z", revision: 0)]

        let index = EmbeddingVectorIndex(directory: dir)
        await index.rebuild(from: records, using: scorer)
        #expect(await index.staleIDs(model: "m1", records: records).isEmpty)

        // a different model version → all stale
        #expect(await index.staleIDs(model: "m2", records: records).count == 3)

        // an edited record (revision bump) → just that one stale
        records[1].revision = 1
        #expect(await index.staleIDs(model: "m1", records: records) == [records[1].id])
    }

    @Test("pruneMissing drops vectors for records that are gone; remove drops one")
    func pruneAndRemove() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let scorer = ScriptedSemanticScorer(groups: [["p", "q", "r"]])
        let records = [mem("p"), mem("q"), mem("r")]
        let index = EmbeddingVectorIndex(directory: dir)
        await index.rebuild(from: records, using: scorer)
        #expect(await index.count == 3)

        await index.pruneMissing(keeping: [records[0].id, records[1].id])
        #expect(await index.count == 2)
        #expect(await index.vector(for: records[2].id) == nil)

        await index.remove(id: records[0].id)
        #expect(await index.count == 1)
    }

    @Test("rebuild after a model change replaces the whole index")
    func rebuildReplaces() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let records = [mem("one"), mem("two")]
        let index = EmbeddingVectorIndex(directory: dir)

        await index.rebuild(from: records, using: ScriptedSemanticScorer(modelIdentifier: "v1", groups: [["one", "two"]]))
        #expect(await index.count == 2)

        await index.rebuild(from: [records[0]], using: ScriptedSemanticScorer(modelIdentifier: "v2", groups: [["one"]]))
        #expect(await index.count == 1)
        #expect(await index.vector(for: records[1].id) == nil)
    }

    @Test("a corrupt index file is treated as empty — canonical memory is never at risk")
    func corruptFileHarmless() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("not json".utf8).write(to: dir.appendingPathComponent("personal-embeddings.json"))
        let index = EmbeddingVectorIndex(directory: dir)
        #expect(await index.count == 0)
        #expect(await index.vector(for: UUID()) == nil)
    }

    @Test("per-owner index files do not share vectors")
    func perOwnerIsolation() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let scorer = ScriptedSemanticScorer(groups: [["secret"]])
        let record = mem("secret")

        let ownerA = EmbeddingVectorIndex(directory: dir, ownerID: "A")
        await ownerA.rebuild(from: [record], using: scorer)
        #expect(await ownerA.vector(for: record.id) != nil)

        let ownerB = EmbeddingVectorIndex(directory: dir, ownerID: "B")
        #expect(await ownerB.vector(for: record.id) == nil)
        #expect(await ownerB.count == 0)
    }
}

// MARK: - F3: background index maintenance

@Suite("F3: SemanticIndexMaintainer keeps the index in step with the shared memory")
struct SemanticIndexMaintainerTests {

    private func freshIndex() throws -> (EmbeddingVectorIndex, URL) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sim-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (EmbeddingVectorIndex(directory: dir), dir)
    }

    private func rec(_ text: String) -> MemoryRecord { MemoryRecord(category: .preferences, canonicalContent: text) }

    @Test("a pass embeds every retrievable record, persists, and a later pass embeds only what changed")
    func backfillAndIncremental() async throws {
        let store = InMemoryPersonalMemoryStore()
        await store.upsert((0..<40).map { rec("note \($0)") })
        let (index, dir) = try freshIndex()
        let scorer = ScriptedSemanticScorer()
        let maintainer = SemanticIndexMaintainer(store: store, index: index, scorer: scorer)
        await maintainer.run()
        #expect(await index.count == 40)
        #expect(await EmbeddingVectorIndex(directory: dir).count == 40, "persisted")

        let before = await scorer.embeddedTexts.count
        await store.upsert([rec("a new note")])
        await maintainer.run()
        #expect(await index.count == 41)
        #expect(await scorer.embeddedTexts.count == before + 1)
    }

    @Test("deleted records lose their vector; nothing is embedded while memory is off")
    func pruneAndMemoryOff() async throws {
        let store = InMemoryPersonalMemoryStore()
        let keep = rec("keep"), drop = rec("drop")
        await store.upsert([keep, drop])
        let (index, _) = try freshIndex()
        let maintainer = SemanticIndexMaintainer(store: store, index: index, scorer: ScriptedSemanticScorer())
        await maintainer.run()
        await store.deleteMemory(id: drop.id)
        await maintainer.run()
        #expect(await index.count == 1)

        let off = InMemoryPersonalMemoryStore()
        await off.upsert([rec("x")])
        await off.setMemoryEnabledGlobally(false)
        let (offIndex, _) = try freshIndex()
        let scorer = ScriptedSemanticScorer()
        await SemanticIndexMaintainer(store: off, index: offIndex, scorer: scorer).run()
        #expect(await scorer.embedCallCount == 0)
    }

    @Test("launch warm-up loads the model once, before any question")
    func warmUpPreparesModel() async throws {
        let store = InMemoryPersonalMemoryStore()
        await store.upsert([rec("x")])
        let (index, _) = try freshIndex()
        let scorer = PrepareCountingScorer()
        let maintainer = SemanticIndexMaintainer(store: store, index: index, scorer: scorer)
        #expect(await maintainer.warmUp())
        #expect(await scorer.prepareCount == 1)
        #expect(await scorer.embedCount == 0, "warm-up loads the model; it embeds nothing")
    }

    @Test("warm-up is skipped while memory is off, and is a no-op without a model")
    func warmUpSkipped() async throws {
        let off = InMemoryPersonalMemoryStore()
        await off.setMemoryEnabledGlobally(false)
        let (offIndex, _) = try freshIndex()
        let scorer = PrepareCountingScorer()
        #expect(await SemanticIndexMaintainer(store: off, index: offIndex, scorer: scorer).warmUp() == false)
        #expect(await scorer.prepareCount == 0)

        let (index, _) = try freshIndex()
        #expect(await SemanticIndexMaintainer(store: InMemoryPersonalMemoryStore(), index: index, scorer: NoSemanticScorer()).warmUp() == false)
    }

    @Test("a failed warm-up is harmless: the next pass still embeds")
    func warmUpFailureHarmless() async throws {
        let store = InMemoryPersonalMemoryStore()
        await store.upsert([rec("a"), rec("b")])
        let (index, _) = try freshIndex()
        let scorer = PrepareCountingScorer(failPrepare: true)
        let maintainer = SemanticIndexMaintainer(store: store, index: index, scorer: scorer)
        #expect(await maintainer.warmUp() == false)
        await maintainer.run()
        #expect(await index.count == 2)
    }

    @Test("production E5 model warms up on this build")
    func warmUpRealModel() async throws {
        try #require(E5SemanticScorer.makeIfBundled() != nil, "E5 model must be bundled")
        let store = InMemoryPersonalMemoryStore()
        let (index, _) = try freshIndex()
        let scorer = E5SemanticScorer()
        #expect(await SemanticIndexMaintainer(store: store, index: index, scorer: scorer).warmUp())
        let vectors = try await scorer.embed(["Моє хобі — плавання"])
        #expect(vectors.first?.isEmpty == false)
    }

    @Test("no semantic model → the maintainer does nothing")
    func inertScorer() async throws {
        let store = InMemoryPersonalMemoryStore()
        await store.upsert([rec("x")])
        let (index, _) = try freshIndex()
        await SemanticIndexMaintainer(store: store, index: index, scorer: NoSemanticScorer()).run()
        #expect(await index.count == 0)
    }

    @Test("production wiring: only the live configuration enables the bundled model; tests/previews stay lexical")
    func containerWiring() {
        #expect(PersonalAIContainer.make(cloudService: nil, environment: .notConfigured).semanticIndexMaintainer == nil)
        #expect(PersonalAIContainer.make(cloudService: nil, environment: .notConfigured, semanticRetrieval: .bundledModelIfAvailable).semanticIndexMaintainer != nil)
    }
}

/// Counts `prepare()` calls (the launch warm-up) separately from embeds.
private actor PrepareCountingScorer: SemanticMemoryScoring {
    nonisolated let modelIdentifier = "prepare-counting-v1"
    private let failPrepare: Bool
    private(set) var prepareCount = 0
    private(set) var embedCount = 0
    init(failPrepare: Bool = false) { self.failPrepare = failPrepare }
    func prepare() async throws {
        if failPrepare { throw ScriptedSemanticScorerError() }
        prepareCount += 1
    }
    func embed(_ texts: [String]) async throws -> [[Float]] {
        embedCount += texts.count
        return texts.map { _ in [1, 0, 0] }
    }
}
