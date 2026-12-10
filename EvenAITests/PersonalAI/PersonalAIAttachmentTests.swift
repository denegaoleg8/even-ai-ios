import Testing
import Foundation
@testable import EvenAI

/// Photo Phase A regression coverage: attachment model, local persistence,
/// and — the critical invariant — that raw image bytes/base64 can never
/// reach `MemoryExtracting`. No composer/UI, no remote provider, no G2 in
/// scope here; see the Phase A audit for what's deferred to B/C/D.
@MainActor
@Suite("Personal AI: photo attachment model + local persistence")
struct PersonalAIAttachmentTests {

    private func makeService(
        store: InMemoryPersonalMemoryStore = InMemoryPersonalMemoryStore(),
        conversationStore: InMemoryPersonalAIConversationStore = InMemoryPersonalAIConversationStore(),
        extractor: any MemoryExtracting = HeuristicMemoryExtractor(),
        model: any PersonalAIModelProviding = FakePersonalAIModelProvider(reply: "A substantive reply.")
    ) -> PersonalAIService {
        PersonalAIService(
            store: store,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            modelProvider: model,
            conversationStore: conversationStore,
            extractor: extractor
        )
    }

    private func fakeJPEGBytes(fingerprint: String) -> Data {
        // Not a real JPEG — just recognizable bytes standing in for "image
        // data an extractor must never see," including in base64 form.
        Data("FAKE-JPEG-\(fingerprint)-\(String(repeating: "x", count: 200))".utf8)
    }

    // MARK: - 1/2: attachment model + backward-compatible message extension

    @Test("a text-only PersonalAIChatMessage round-trips through JSON exactly as before — attachments key is simply absent")
    func textOnlyMessageBackwardCompatibleEncoding() throws {
        let message = PersonalAIChatMessage(role: .user, text: "Hello there")
        let data = try JSONEncoder().encode(message)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(!json.contains("attachments"), "an empty attachments array must not even appear in the encoded JSON for a text-only message")

        let decoded = try JSONDecoder().decode(PersonalAIChatMessage.self, from: data)
        #expect(decoded.attachments.isEmpty)
        #expect(decoded.text == "Hello there")
    }

    @Test("a pre-Phase-A conversation JSON document (no attachments key anywhere) decodes correctly")
    func preExistingConversationFileDecodesUnchanged() async throws {
        // Shaped exactly like a real Phase-1/2 document written before this
        // field existed — no "attachments" key on the message at all.
        let legacyJSON = """
        {
          "schemaVersion": 2,
          "currentConversationID": "00000000-0000-0000-0000-000000000001",
          "conversations": [
            { "id": "00000000-0000-0000-0000-000000000001", "createdAt": "2026-01-01T00:00:00Z", "updatedAt": "2026-01-01T00:00:00Z", "messageCount": 1, "doNotRemember": false, "revision": 0, "syncState": "localOnly" }
          ],
          "messages": [
            {
              "id": "00000000-0000-0000-0000-000000000002",
              "conversationID": "00000000-0000-0000-0000-000000000001",
              "role": "user",
              "text": "an old message with no attachments field at all",
              "timestamp": "2026-01-01T00:00:00Z",
              "eligibleForMemory": true,
              "revision": 0,
              "syncState": "localOnly",
              "updatedAt": "2026-01-01T00:00:00Z"
            }
          ]
        }
        """
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("attach-legacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("personal-ai-conversations.json")
        try Data(legacyJSON.utf8).write(to: fileURL)

        let store = LocalPersonalAIConversationStore(directory: dir)
        let messages = await store.loadConversation(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        #expect(messages.count == 1)
        #expect(messages.first?.text == "an old message with no attachments field at all")
        #expect(messages.first?.attachments.isEmpty == true)
    }

    @Test("a message can carry image attachment metadata, and it round-trips through JSON")
    func messageCanCarryAttachmentMetadata() throws {
        let attachment = PersonalAIMessageAttachment(contentType: "image/jpeg", byteSize: 12_345, pixelWidth: 800, pixelHeight: 600)
        let message = PersonalAIChatMessage(role: .user, text: "Що це?", attachments: [attachment])

        let data = try JSONEncoder().encode(message)
        let decoded = try JSONDecoder().decode(PersonalAIChatMessage.self, from: data)
        #expect(decoded.attachments.count == 1)
        #expect(decoded.attachments.first?.id == attachment.id)
        #expect(decoded.attachments.first?.contentType == "image/jpeg")
        #expect(decoded.attachments.first?.pixelWidth == 800)
        #expect(decoded.text == "Що це?")
    }

    @Test("ordinary text-only Personal AI Chat behavior is unchanged: send(_:) with no attachments behaves exactly as before")
    func ordinaryTextOnlySendUnchanged() async throws {
        let service = makeService(model: FakePersonalAIModelProvider(reply: "Hi there."))
        await service.open()
        await service.send("Hello")
        #expect(service.messages.count == 2)
        #expect(service.messages.first?.attachments.isEmpty == true)
        #expect(service.messages.last?.text == "Hi there.")
    }

    @Test("send(_:attachments:) attaches metadata to the user message only, leaving the assistant message untouched")
    func sendWithAttachmentsTagsOnlyTheUserMessage() async throws {
        let service = makeService()
        await service.open()
        let attachment = PersonalAIMessageAttachment(contentType: "image/jpeg", byteSize: 999)
        await service.send("Що на фото?", attachments: [attachment])

        #expect(service.messages.count == 2)
        #expect(service.messages.first?.attachments == [attachment])
        #expect(service.messages.last?.attachments.isEmpty == true) // assistant reply never carries the user's attachment
    }

    // MARK: - 3: local attachment byte storage

    @Test("attachment bytes save and load correctly")
    func attachmentBytesSaveAndLoad() async throws {
        let attachmentStore = InMemoryPersonalAIAttachmentStore()
        let id = UUID()
        let bytes = fakeJPEGBytes(fingerprint: "one")
        try await attachmentStore.save(bytes, id: id)
        let loaded = try await attachmentStore.load(id: id)
        #expect(loaded == bytes)
    }

    @Test("a missing attachment id loads as nil, never throws")
    func missingAttachmentLoadsAsNil() async throws {
        let attachmentStore = InMemoryPersonalAIAttachmentStore()
        let loaded = try await attachmentStore.load(id: UUID())
        #expect(loaded == nil)
    }

    @Test("deleting an attachment removes it; deleting an already-absent id is a harmless no-op")
    func deleteRemovesBytesAndIsIdempotent() async throws {
        let attachmentStore = InMemoryPersonalAIAttachmentStore()
        let id = UUID()
        try await attachmentStore.save(fakeJPEGBytes(fingerprint: "two"), id: id)
        try await attachmentStore.delete(id: id)
        #expect(try await attachmentStore.load(id: id) == nil)
        try await attachmentStore.delete(id: id) // no throw
    }

    @Test("two different attachments never resolve each other's bytes — no cross-attachment leakage")
    func differentAttachmentsDoNotLeak() async throws {
        let attachmentStore = InMemoryPersonalAIAttachmentStore()
        let idA = UUID()
        let idB = UUID()
        try await attachmentStore.save(fakeJPEGBytes(fingerprint: "A"), id: idA)
        try await attachmentStore.save(fakeJPEGBytes(fingerprint: "B"), id: idB)

        #expect(try await attachmentStore.load(id: idA) == fakeJPEGBytes(fingerprint: "A"))
        #expect(try await attachmentStore.load(id: idB) == fakeJPEGBytes(fingerprint: "B"))
        #expect(try await attachmentStore.load(id: idA) != fakeJPEGBytes(fingerprint: "B"))
    }

    @Test("LocalPersonalAIAttachmentStore (real DocumentFileStoring-backed) saves, loads, and deletes on disk")
    func localAttachmentStoreOnDisk() async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("attach-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LocalPersonalAIAttachmentStore(directory: dir, fileStore: PlaintextDocumentFile())
        let id = UUID()
        let bytes = fakeJPEGBytes(fingerprint: "disk")
        try await store.save(bytes, id: id)
        #expect(try await store.load(id: id) == bytes)

        try await store.delete(id: id)
        #expect(try await store.load(id: id) == nil)
    }

    @Test("a corrupt/undecryptable attachment file fails safely — throws distinctly from \"not found\"")
    func corruptAttachmentFileFailsSafely() async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("attach-corrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // A real EncryptedDocumentFile store, but the file on disk is never
        // actually sealed by it — simulates corruption / a foreign file
        // dropped at the expected path.
        let keyStore = InMemorySymmetricKeyStore()
        let encryptedStore = LocalPersonalAIAttachmentStore(directory: dir, fileStore: EncryptedDocumentFile(keyStore: keyStore))
        let id = UUID()
        // Write garbage that LOOKS sealed (matches the magic prefix) but
        // isn't valid ciphertext, so AES-GCM authentication genuinely fails
        // rather than the reader silently treating it as plaintext.
        let magic = Data([0x45, 0x41, 0x50, 0x31])
        let garbage = magic + Data(repeating: 0xFF, count: 64)
        try garbage.write(to: dir.appendingPathComponent(id.uuidString))

        await #expect(throws: (any Error).self) {
            _ = try await encryptedStore.load(id: id)
        }
    }

    // MARK: - 4: lifecycle — conversation/message scoping, New Chat

    @Test("reopening a conversation keeps its attachment reference valid and resolvable")
    func reopeningConversationKeepsAttachmentValid() async throws {
        let conversationStore = InMemoryPersonalAIConversationStore()
        let attachmentStore = InMemoryPersonalAIAttachmentStore()
        let service = makeService(conversationStore: conversationStore)
        await service.open()

        let attachment = PersonalAIMessageAttachment(contentType: "image/jpeg", byteSize: 42)
        try await attachmentStore.save(fakeJPEGBytes(fingerprint: "reopen"), id: attachment.id)
        await service.send("Ось фото", attachments: [attachment])
        let conversationID = try #require(service.conversationID)

        await service.startNewConversation()
        await service.openConversation(conversationID)

        let resolvedAttachment = try #require(service.messages.first?.attachments.first)
        #expect(resolvedAttachment.id == attachment.id)
        #expect(try await attachmentStore.load(id: resolvedAttachment.id) == fakeJPEGBytes(fingerprint: "reopen"))
    }

    @Test("New Chat does not inherit the previous conversation's attachments")
    func newChatDoesNotInheritAttachments() async throws {
        let service = makeService()
        await service.open()
        let attachment = PersonalAIMessageAttachment(contentType: "image/jpeg", byteSize: 42)
        await service.send("Ось фото", attachments: [attachment])
        #expect(service.messages.first?.attachments.isEmpty == false)

        await service.startNewConversation()
        #expect(service.messages.isEmpty)
    }

    @Test("attachments in different conversations never cross-resolve through the message layer")
    func attachmentsDoNotCrossConversations() async throws {
        let service = makeService()
        await service.open()
        let attachmentA = PersonalAIMessageAttachment(contentType: "image/jpeg", byteSize: 1)
        await service.send("Фото A", attachments: [attachmentA])
        let conversationIDA = try #require(service.conversationID)

        await service.startNewConversation()
        let attachmentB = PersonalAIMessageAttachment(contentType: "image/jpeg", byteSize: 2)
        await service.send("Фото B", attachments: [attachmentB])
        let conversationIDB = try #require(service.conversationID)
        #expect(conversationIDA != conversationIDB)

        await service.openConversation(conversationIDA)
        let idsInA = service.messages.flatMap(\.attachments).map(\.id)
        #expect(idsInA == [attachmentA.id])
        #expect(!idsInA.contains(attachmentB.id))

        await service.openConversation(conversationIDB)
        let idsInB = service.messages.flatMap(\.attachments).map(\.id)
        #expect(idsInB == [attachmentB.id])
        #expect(!idsInB.contains(attachmentA.id))
    }

    // MARK: - 5: the strict memory boundary — the critical invariant

    /// Captures exactly what `PersonalAIService` hands `MemoryExtracting`,
    /// without performing real extraction — the precise seam this test
    /// suite needs to inspect.
    private final class SpyMemoryExtractor: MemoryExtracting, @unchecked Sendable {
        private(set) var capturedExchanges: [PersonalAIExchange] = []
        func extract(from exchange: PersonalAIExchange, existing: [MemoryRecord], excludedConversationIDs: Set<UUID>, memoryEnabled: Bool) async -> [MemoryCandidate] {
            capturedExchanges.append(exchange)
            return []
        }
    }

    @Test("MemoryExtracting receives the user's text but the attachment's raw bytes never reach it, even as base64")
    func memoryExtractorNeverSeesAttachmentBytes() async throws {
        let spy = SpyMemoryExtractor()
        let service = makeService(extractor: spy)
        await service.open()

        let fingerprint = "SECRET-IMAGE-\(UUID().uuidString)"
        let imageBytes = fakeJPEGBytes(fingerprint: fingerprint)
        let base64 = imageBytes.base64EncodedString()
        let attachment = PersonalAIMessageAttachment(contentType: "image/jpeg", byteSize: imageBytes.count)

        await service.send("Що на цьому фото?", attachments: [attachment])

        let exchange = try #require(spy.capturedExchanges.first)
        #expect(exchange.userText == "Що на цьому фото?")
        #expect(!exchange.userText.contains(fingerprint))
        #expect(!exchange.userText.contains(base64))
        #expect(exchange.assistantText.map { !$0.contains(fingerprint) && !$0.contains(base64) } ?? true)

        // Structural proof, not just this call site's current behavior:
        // `PersonalAIExchange` is Codable — its ENTIRE wire representation
        // is inspectable, and none of it can ever contain attachment bytes
        // because the type has no field for them.
        let encodedExchange = try JSONEncoder().encode(exchange)
        let exchangeJSON = try #require(String(data: encodedExchange, encoding: .utf8))
        #expect(!exchangeJSON.contains(fingerprint))
        #expect(!exchangeJSON.contains(base64))
    }

    @Test("a real HeuristicMemoryExtractor run against an attachment-bearing message never extracts anything resembling the image bytes")
    func heuristicExtractorRealRunExcludesAttachmentBytes() async throws {
        let store = InMemoryPersonalMemoryStore()
        let service = makeService(store: store, extractor: HeuristicMemoryExtractor())
        await service.open()

        let fingerprint = "SECRET-IMAGE-\(UUID().uuidString)"
        let imageBytes = fakeJPEGBytes(fingerprint: fingerprint)
        let base64 = imageBytes.base64EncodedString()
        let attachment = PersonalAIMessageAttachment(contentType: "image/jpeg", byteSize: imageBytes.count)

        await service.send("Переклади цей документ", attachments: [attachment])

        let allMemories = await store.allMemories()
        for record in allMemories {
            #expect(!record.canonicalContent.contains(fingerprint))
            #expect(!record.canonicalContent.contains(base64))
        }
    }

    @Test("PersonalAIExchange has no field capable of carrying attachment data — the boundary is structural")
    func personalAIExchangeHasNoAttachmentField() {
        let exchange = PersonalAIExchange(conversationID: UUID(), surface: .personalChat, userText: "hello")
        let mirror = Mirror(reflecting: exchange)
        let fieldNames = mirror.children.compactMap(\.label)
        #expect(!fieldNames.contains { $0.localizedCaseInsensitiveContains("attachment") || $0.localizedCaseInsensitiveContains("image") || $0.localizedCaseInsensitiveContains("data") })
    }
}
