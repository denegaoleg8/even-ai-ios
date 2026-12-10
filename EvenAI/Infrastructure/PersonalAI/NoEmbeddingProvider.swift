import Foundation

/// The Phase 2 default: no embeddings. Retrieval stays lexical
/// (`TextSimilarity` / `MemoryRetriever`), which is fully sufficient and has
/// zero external dependency. Its presence documents the seam: vectors are
/// **derived** — a `MemoryRecord`'s `embeddingModelVersion` stays `nil`,
/// nothing about canonical memory changes, and a real provider
/// (on-device `NLEmbedding`, or a server vector service) drops in without
/// touching storage or retrieval's public shape.
struct NoEmbeddingProvider: EmbeddingProviding {
    var modelIdentifier: String { "none" }
    func embed(_ texts: [String]) async throws -> [[Float]] {
        texts.map { _ in [] }
    }
}

// MARK: - F3: on-device semantic retrieval (trimmed multilingual-e5-small)
//
// Model, provenance, licence and the exact trimming are documented in
// tools/e5-trim/README.md. The model ships inside the app's existing
// Assets.xcassets as four data assets (no network, no project change):
//   E5ModelManifest / E5ModelSpec / E5ModelWeights — the three files of the
//   Core ML package, rebuilt on device and compiled once into Caches;
//   E5Vocab — the trimmed SentencePiece-unigram vocabulary.
// Everything here fails closed: any error means "no semantic layer" and
// retrieval stays exactly lexical + F2.

import CoreML
import CryptoKit
import UIKit

enum E5ModelAsset {
    static let manifest = "E5ModelManifest"
    static let spec = "E5ModelSpec"
    static let weights = "E5ModelWeights"
    static let vocab = "E5Vocab"

    /// Cheap presence check (the manifest is ~600 bytes).
    static var isBundled: Bool { NSDataAsset(name: manifest) != nil }

    enum Failure: Error, Equatable {
        case assetMissing(String)
        case outputMissing
    }

    /// Rebuilds the `.mlpackage` from the data assets and compiles it once;
    /// later launches reuse the compiled model. Lives in Caches (derived,
    /// regenerable, purgeable by the system, never backed up).
    static func compiledModelURL() async throws -> URL {
        let fm = FileManager.default
        guard let manifest = NSDataAsset(name: manifest)?.data else { throw Failure.assetMissing(Self.manifest) }
        guard let spec = NSDataAsset(name: spec)?.data else { throw Failure.assetMissing(Self.spec) }
        let fingerprint = SHA256.hash(data: manifest + spec).prefix(8).map { String(format: "%02x", $0) }.joined()
        let caches = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let root = caches.appendingPathComponent("PersonalAI/SemanticModel", isDirectory: true)
        let final = root.appendingPathComponent(fingerprint, isDirectory: true).appendingPathComponent("E5.mlmodelc", isDirectory: true)
        if fm.fileExists(atPath: final.path) { return final }

        let started = Date()
        guard let weights = NSDataAsset(name: Self.weights)?.data else { throw Failure.assetMissing(Self.weights) }
        let work = root.appendingPathComponent("build-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        let package = work.appendingPathComponent("E5.mlpackage", isDirectory: true)
        let coreML = package.appendingPathComponent("Data/com.apple.CoreML", isDirectory: true)
        try fm.createDirectory(at: coreML.appendingPathComponent("weights", isDirectory: true), withIntermediateDirectories: true)
        try manifest.write(to: package.appendingPathComponent("Manifest.json"))
        try spec.write(to: coreML.appendingPathComponent("model.mlmodel"))
        try weights.write(to: coreML.appendingPathComponent("weights/weight.bin"))

        let compiled = try await MLModel.compileModel(at: package)
        try fm.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: final.path) { try? fm.removeItem(at: final) }
        try fm.moveItem(at: compiled, to: final)
        for item in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where item.lastPathComponent != fingerprint {
            try? fm.removeItem(at: item)
        }
        DiagnosticTrace.log("SEMANTIC_MODEL", "installed fingerprint=\(fingerprint) ms=\(Int(Date().timeIntervalSince(started) * 1000))")
        return final
    }

    static func tokenizer() throws -> XLMRUnigramTokenizer {
        guard let data = NSDataAsset(name: vocab)?.data else { throw Failure.assetMissing(vocab) }
        return try XLMRUnigramTokenizer(data: data)
    }
}

/// XLM-RoBERTa SentencePiece-unigram tokenizer, equivalent to the HF
/// `tokenizers` pipeline the model was trained with: Precompiled normalizer
/// (as a per-code-point table) → collapse runs of spaces → Metaspace ("▁",
/// prefix always) → unigram Viterbi over the trimmed vocabulary (original
/// scores) → `<s> … </s>`. Verified token-for-token against the reference in
/// E5TrimTokenizerTests.
struct XLMRUnigramTokenizer: Sendable {
    private struct Asset: Decodable {
        let version: String
        let unk_id: Int
        let bos_id: Int
        let eos_id: Int
        let max_tokens: Int
        let pieces: [String]
        let scores: [Double]
        let normalization: [String: String]
    }

    let version: String
    let maxTokens: Int
    private let ids: [String: Int32]
    private let scores: [Double]
    private let normalization: [UInt32: String]
    private let maxPieceScalars: Int
    private let unkID: Int32
    private let bosID: Int32
    private let eosID: Int32
    private let unkScore: Double

    private static let metaspace: Unicode.Scalar = "\u{2581}"
    /// Same as HF `tokenizers` Unigram (`K_UNK_PENALTY`).
    private static let unknownPenalty = 10.0

    init(data: Data) throws {
        let asset = try JSONDecoder().decode(Asset.self, from: data)
        version = asset.version
        maxTokens = asset.max_tokens
        var ids: [String: Int32] = [:]
        ids.reserveCapacity(asset.pieces.count)
        var longest = 1
        for (index, piece) in asset.pieces.enumerated() {
            if ids[piece] == nil { ids[piece] = Int32(index) }
            longest = max(longest, piece.unicodeScalars.count)
        }
        self.ids = ids
        scores = asset.scores
        maxPieceScalars = longest
        var table: [UInt32: String] = [:]
        for (hex, value) in asset.normalization {
            if let code = UInt32(hex, radix: 16) { table[code] = value }
        }
        normalization = table
        unkID = Int32(asset.unk_id)
        bosID = Int32(asset.bos_id)
        eosID = Int32(asset.eos_id)
        unkScore = (asset.scores.min() ?? 0) - Self.unknownPenalty
    }

    func normalize(_ text: String) -> String {
        var mapped = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if let replacement = normalization[scalar.value] {
                mapped.append(contentsOf: replacement.unicodeScalars)
            } else {
                mapped.append(scalar)
            }
        }
        var collapsed = String.UnicodeScalarView()
        var previousWasSpace = false
        for scalar in mapped {
            let isSpace = scalar == " "
            if isSpace && previousWasSpace { continue }
            previousWasSpace = isSpace
            collapsed.append(scalar)
        }
        return String(collapsed)
    }

    /// Token ids including `<s>` and `</s>`, truncated to `maxTokens`.
    func encode(_ text: String) -> [Int32] {
        let normalized = normalize(text)
        guard !normalized.isEmpty else { return [bosID, eosID] }
        var scalars = normalized.unicodeScalars.map { $0 == " " ? Self.metaspace : $0 }
        if scalars.first != Self.metaspace { scalars.insert(Self.metaspace, at: 0) }
        var content: [Int32] = []
        var segmentStart = 0
        for index in 1...scalars.count where index == scalars.count || scalars[index] == Self.metaspace {
            content += viterbi(scalars[segmentStart..<index])
            segmentStart = index
        }
        return [bosID] + content.prefix(max(0, maxTokens - 2)) + [eosID]
    }

    private func viterbi(_ segment: ArraySlice<Unicode.Scalar>) -> [Int32] {
        let chars = Array(segment)
        let n = chars.count
        guard n > 0 else { return [] }
        var best = [Double](repeating: -.infinity, count: n + 1)
        var back = [(start: Int, id: Int32)](repeating: (0, -1), count: n + 1)
        best[0] = 0
        for start in 0..<n where best[start] > -.infinity {
            var coveredSingle = false
            for length in 1...min(maxPieceScalars, n - start) {
                var view = String.UnicodeScalarView()
                view.append(contentsOf: chars[start..<(start + length)])
                guard let id = ids[String(view)] else { continue }
                if length == 1 { coveredSingle = true }
                let score = best[start] + scores[Int(id)]
                if score > best[start + length] {
                    best[start + length] = score
                    back[start + length] = (start, id)
                }
            }
            if !coveredSingle {
                let score = best[start] + unkScore
                if score > best[start + 1] {
                    best[start + 1] = score
                    back[start + 1] = (start, unkID)
                }
            }
        }
        var out: [Int32] = []
        var position = n
        while position > 0 {
            let step = back[position]
            // Consecutive unknowns fuse into one, as in HF (`fuse_unk`).
            if !(step.id == unkID && out.last == unkID) { out.append(step.id) }
            position = step.start
        }
        return out.reversed()
    }
}

/// F3 `SemanticMemoryScoring` over the bundled trimmed E5 model. The model is
/// installed/loaded lazily in a task that a caller's timeout never cancels,
/// so a slow first load only makes the first few turns lexical. Memories and
/// questions use the same "query: " prefix (symmetric retrieval — measured
/// better than "passage: " on both evaluation sets).
actor E5SemanticScorer: SemanticMemoryScoring {
    nonisolated let modelIdentifier: String
    static let prefix = "query: "

    private var model: MLModel?
    private var tokenizer: XLMRUnigramTokenizer?
    private var installation: Task<URL, Error>?

    init(modelIdentifier: String = "e5s-uk-en-de-pl-v1/sym-query/int8") {
        self.modelIdentifier = modelIdentifier
    }

    /// `nil` when the model isn't in this build.
    static func makeIfBundled() -> E5SemanticScorer? {
        E5ModelAsset.isBundled ? E5SemanticScorer() : nil
    }

    /// Installs and loads the model ahead of the first question.
    func prepare() async throws {
        try await ensureLoaded()
    }

    func embed(_ texts: [String]) async throws -> [[Float]] {
        try await ensureLoaded()
        guard let model, let tokenizer else { throw E5ModelAsset.Failure.outputMissing }
        var vectors: [[Float]] = []
        vectors.reserveCapacity(texts.count)
        for text in texts {
            try Task.checkCancellation()
            vectors.append(try Self.embed(Self.prefix + text, model: model, tokenizer: tokenizer))
        }
        return vectors
    }

    private func ensureLoaded() async throws {
        if model != nil, tokenizer != nil { return }
        let task: Task<URL, Error>
        if let installation {
            task = installation
        } else {
            task = Task.detached(priority: .utility) { try await E5ModelAsset.compiledModelURL() }
            installation = task
        }
        let url: URL
        do {
            url = try await task.value
        } catch {
            installation = nil
            DiagnosticTrace.log("SEMANTIC_MODEL", "installFailed errorType=\(type(of: error))")
            throw error
        }
        if model != nil, tokenizer != nil { return }
        let started = Date()
        let loadedTokenizer = try E5ModelAsset.tokenizer()
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let loadedModel: MLModel
        do {
            loadedModel = try MLModel(contentsOf: url, configuration: configuration)
        } catch {
            configuration.computeUnits = .cpuOnly
            loadedModel = try MLModel(contentsOf: url, configuration: configuration)
            DiagnosticTrace.log("SEMANTIC_MODEL", "computeUnits=cpuOnly reason=\(type(of: error))")
        }
        tokenizer = loadedTokenizer
        model = loadedModel
        DiagnosticTrace.log("SEMANTIC_MODEL", "loaded ms=\(Int(Date().timeIntervalSince(started) * 1000)) vocab=\(loadedTokenizer.version)")
    }

    private static func embed(_ text: String, model: MLModel, tokenizer: XLMRUnigramTokenizer) throws -> [Float] {
        let ids = tokenizer.encode(text)
        let shape = [1, NSNumber(value: ids.count)]
        let inputIDs = try MLMultiArray(shape: shape, dataType: .int32)
        let mask = try MLMultiArray(shape: shape, dataType: .int32)
        for (index, id) in ids.enumerated() {
            inputIDs[index] = NSNumber(value: id)
            mask[index] = 1
        }
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "input_ids": MLFeatureValue(multiArray: inputIDs),
            "attention_mask": MLFeatureValue(multiArray: mask),
        ])
        guard let output = try model.prediction(from: input).featureValue(for: "embedding")?.multiArrayValue else {
            throw E5ModelAsset.Failure.outputMissing
        }
        var vector = [Float](repeating: 0, count: output.count)
        for index in 0..<output.count { vector[index] = output[index].floatValue }
        let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return norm > 0 ? vector.map { $0 / norm } : vector
    }
}
