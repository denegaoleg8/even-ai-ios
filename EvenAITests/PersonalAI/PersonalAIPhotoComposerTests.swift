import Testing
import Foundation
import UIKit
@testable import EvenAI

/// Photo Phase B regression coverage: picking → importing → drafting →
/// sending → rendering → reopening, and the Phase B provider-limitation
/// notice. Builds entirely on Phase A's attachment model/storage — nothing
/// here re-implements it. No composer/UI interaction with the system
/// `PhotosPicker` itself is exercised here (see the final report's physical
/// test plan); everything below the picker is.
@MainActor
@Suite("Personal AI: photo composer (Phase B)")
struct PersonalAIPhotoComposerTests {

    private func makeService(
        store: InMemoryPersonalMemoryStore = InMemoryPersonalMemoryStore(),
        conversationStore: InMemoryPersonalAIConversationStore = InMemoryPersonalAIConversationStore(),
        attachmentStore: InMemoryPersonalAIAttachmentStore = InMemoryPersonalAIAttachmentStore(),
        model: any PersonalAIModelProviding = FakePersonalAIModelProvider(reply: "A substantive reply.")
    ) -> PersonalAIService {
        PersonalAIService(
            store: store,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            modelProvider: model,
            conversationStore: conversationStore,
            attachmentStore: attachmentStore
        )
    }

    /// A real, small, valid JPEG — a solid-color square rendered on the
    /// fly, so tests never depend on a bundled fixture file. `scale = 1`
    /// so `.size` and the actual encoded pixel buffer agree regardless of
    /// the test host's default screen scale — matching a real
    /// `UIImage(data:)` decode from `PhotosPickerItem`, which is always
    /// scale 1.
    private func realJPEGData(side: CGFloat = 40, color: UIColor = .systemBlue) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        let image = renderer.image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
        return image.jpegData(compressionQuality: 0.9)!
    }

    // MARK: - Import (picker → draft attachment)

    @Test("a valid photo produces a draft attachment with correct metadata, persisted locally")
    func validPhotoProducesDraftAttachment() async throws {
        let attachmentStore = InMemoryPersonalAIAttachmentStore()
        let service = makeService(attachmentStore: attachmentStore)
        let jpeg = realJPEGData()

        let attachment = try await service.importPhotoAttachment(jpeg)

        #expect(attachment.contentType == "image/jpeg")
        #expect(attachment.byteSize > 0)
        #expect(attachment.pixelWidth == 40)
        #expect(attachment.pixelHeight == 40)
        let stored = try await attachmentStore.load(id: attachment.id)
        #expect(stored != nil)
    }

    @Test("an oversized photo is downsized to the configured maximum dimension")
    func oversizedPhotoIsDownsized() async throws {
        let service = makeService()
        let jpeg = realJPEGData(side: 3000)

        let attachment = try await service.importPhotoAttachment(jpeg)

        #expect(attachment.pixelWidth == Int(PersonalAIImageAttachmentImporter.maxDimension))
        #expect(attachment.pixelHeight == Int(PersonalAIImageAttachmentImporter.maxDimension))
    }

    @Test("invalid image data throws rather than silently producing a placeholder attachment")
    func invalidImageDataThrows() async throws {
        let service = makeService()
        await #expect(throws: PersonalAIImageAttachmentImportError.self) {
            _ = try await service.importPhotoAttachment(Data("not an image".utf8))
        }
    }

    // MARK: - Draft removal (before send)

    @Test("removing a draft attachment deletes its bytes and does not affect a different attachment")
    func removingDraftDeletesItsBytesOnly() async throws {
        let attachmentStore = InMemoryPersonalAIAttachmentStore()
        let service = makeService(attachmentStore: attachmentStore)
        let removed = try await service.importPhotoAttachment(realJPEGData(color: .systemRed))
        let kept = try await service.importPhotoAttachment(realJPEGData(color: .systemGreen))

        await service.removeDraftAttachment(removed.id)

        #expect(try await attachmentStore.load(id: removed.id) == nil)
        #expect(try await attachmentStore.load(id: kept.id) != nil)
    }

    // MARK: - Send behavior (text+photo, photo-only, no fabricated text)

    @Test("photo with no caption is accepted as a valid turn — no text is required merely because an attachment exists")
    func photoOnlySendIsAccepted() async throws {
        let service = makeService()
        await service.open()
        let attachment = try await service.importPhotoAttachment(realJPEGData())

        await service.send("", attachments: [attachment])

        #expect(service.messages.count == 2)
        #expect(service.messages.first?.text == "")
        #expect(service.messages.first?.attachments == [attachment])
    }

    @Test("text + photo produces exactly ONE user message carrying both")
    func textAndPhotoProduceOneUserMessage() async throws {
        let service = makeService()
        await service.open()
        let attachment = try await service.importPhotoAttachment(realJPEGData())

        await service.send("Що це?", attachments: [attachment])

        let userMessages = service.messages.filter { $0.role == .user }
        #expect(userMessages.count == 1)
        #expect(userMessages.first?.text == "Що це?")
        #expect(userMessages.first?.attachments == [attachment])
    }

    @Test("a message with an attachment never reaches modelProvider.generate — no fabricated analysis, no remote call")
    func attachmentMessageNeverReachesModelProvider() async throws {
        let fakeProvider = FakePersonalAIModelProvider(reply: "should never be used")
        let service = makeService(model: fakeProvider)
        await service.open()
        let attachment = try await service.importPhotoAttachment(realJPEGData())

        await service.send("Що це?", attachments: [attachment])

        let requestCount = await fakeProvider.requests.count
        #expect(requestCount == 0, "modelProvider.generate must never be called for a Phase B attachment turn")
    }

    @Test("the assistant reply for a photo turn is the honest Phase-B notice, worded in the message's language, never a hallucinated description")
    func photoTurnGetsHonestLocalizedNotice() async throws {
        let service = makeService()
        await service.open()
        let attachment = try await service.importPhotoAttachment(realJPEGData())

        await service.send("Що це?", attachments: [attachment])
        let ukReply = service.messages.last?.text
        #expect(ukReply == "Фото додано. Аналіз зображень буде доступний після підключення мультимодального AI.")

        await service.startNewConversation()
        let attachment2 = try await service.importPhotoAttachment(realJPEGData())
        await service.send("What is this?", attachments: [attachment2])
        let enReply = service.messages.last?.text
        #expect(enReply == "Photo added. Image understanding will be available once a multimodal AI is connected.")
    }

    @Test("text-only sends are completely unaffected by Phase B — same behavior as before")
    func textOnlySendUnaffected() async throws {
        let service = makeService(model: FakePersonalAIModelProvider(reply: "Hi there."))
        await service.open()
        await service.send("Hello")
        #expect(service.messages.count == 2)
        #expect(service.messages.last?.text == "Hi there.")
    }

    // MARK: - Rendering / persistence across reopen

    @Test("a sent photo renders from local attachment storage, and survives reopening the conversation")
    func sentPhotoRendersAndSurvivesReopen() async throws {
        let attachmentStore = InMemoryPersonalAIAttachmentStore()
        let service = makeService(attachmentStore: attachmentStore)
        await service.open()
        let jpeg = realJPEGData(color: .systemPurple)
        let attachment = try await service.importPhotoAttachment(jpeg)
        await service.send("Ось фото", attachments: [attachment])
        let conversationID = try #require(service.conversationID)

        await service.startNewConversation()
        await service.openConversation(conversationID)

        let reopenedAttachment = try #require(service.messages.first?.attachments.first)
        #expect(reopenedAttachment.id == attachment.id)
        let resolvedBytes = try await service.attachmentImageData(for: reopenedAttachment.id)
        #expect(resolvedBytes != nil)
        #expect(UIImage(data: resolvedBytes!) != nil)
    }

    @Test("New Chat starts with no attachment carried over from the previous conversation")
    func newChatHasNoCarriedAttachment() async throws {
        let service = makeService()
        await service.open()
        let attachment = try await service.importPhotoAttachment(realJPEGData())
        await service.send("Ось фото", attachments: [attachment])
        #expect(service.messages.contains { !$0.attachments.isEmpty })

        await service.startNewConversation()
        #expect(service.messages.isEmpty)
    }

    @Test("attachments remain isolated between conversations — Chat B never resolves Chat A's image")
    func attachmentsIsolatedBetweenConversations() async throws {
        let service = makeService()
        await service.open()
        let attachmentA = try await service.importPhotoAttachment(realJPEGData(color: .systemBlue))
        await service.send("Фото A", attachments: [attachmentA])
        let conversationIDA = try #require(service.conversationID)

        await service.startNewConversation()
        #expect(service.messages.contains { $0.attachments.contains(attachmentA) } == false)
        let attachmentB = try await service.importPhotoAttachment(realJPEGData(color: .systemOrange))
        await service.send("Фото B", attachments: [attachmentB])
        let conversationIDB = try #require(service.conversationID)
        #expect(conversationIDA != conversationIDB)

        await service.openConversation(conversationIDA)
        #expect(service.messages.flatMap(\.attachments).map(\.id) == [attachmentA.id])

        await service.openConversation(conversationIDB)
        #expect(service.messages.flatMap(\.attachments).map(\.id) == [attachmentB.id])
    }

    @Test("a missing attachment resolves as nil, not a crash — the exact signal the renderer uses for its placeholder")
    func missingAttachmentResolvesSafely() async throws {
        let service = makeService()
        let resolved = try await service.attachmentImageData(for: UUID())
        #expect(resolved == nil)
    }

    // MARK: - Memory boundary (Phase A invariant, still holds through the new send paths)

    private final class SpyMemoryExtractor: MemoryExtracting, @unchecked Sendable {
        private(set) var capturedExchanges: [PersonalAIExchange] = []
        func extract(from exchange: PersonalAIExchange, existing: [MemoryRecord], excludedConversationIDs: Set<UUID>, memoryEnabled: Bool) async -> [MemoryCandidate] {
            capturedExchanges.append(exchange)
            return []
        }
    }

    @Test("image bytes/base64 never reach MemoryExtracting through the photo-only send path, including the Phase B notice reply")
    func photoOnlySendNeverLeaksBytesToMemoryExtractor() async throws {
        let spy = SpyMemoryExtractor()
        let service = PersonalAIService(
            store: InMemoryPersonalMemoryStore(),
            contextBuilder: DefaultPersonalAIContextBuilder(store: InMemoryPersonalMemoryStore()),
            modelProvider: FakePersonalAIModelProvider(),
            conversationStore: InMemoryPersonalAIConversationStore(),
            attachmentStore: InMemoryPersonalAIAttachmentStore(),
            extractor: spy
        )
        await service.open()
        let jpeg = realJPEGData()
        let base64 = jpeg.base64EncodedString()
        let attachment = try await service.importPhotoAttachment(jpeg)

        await service.send("Це мій автомобіль", attachments: [attachment])

        let exchange = try #require(spy.capturedExchanges.first)
        #expect(exchange.userText == "Це мій автомобіль")
        #expect(!exchange.userText.contains(base64))
        #expect(exchange.assistantText == "Фото додано. Аналіз зображень буде доступний після підключення мультимодального AI.")
        #expect(!(exchange.assistantText ?? "").contains(base64))
    }

    @Test("a real HeuristicMemoryExtractor run on a text+photo turn stores only the text-derived fact, never the image bytes")
    func realExtractorOnTextAndPhotoExcludesImageBytes() async throws {
        let memoryStore = InMemoryPersonalMemoryStore()
        let service = PersonalAIService(
            store: memoryStore,
            contextBuilder: DefaultPersonalAIContextBuilder(store: memoryStore),
            modelProvider: FakePersonalAIModelProvider(),
            conversationStore: InMemoryPersonalAIConversationStore(),
            attachmentStore: InMemoryPersonalAIAttachmentStore(),
            extractor: HeuristicMemoryExtractor()
        )
        await service.open()
        let jpeg = realJPEGData()
        let base64 = jpeg.base64EncodedString()
        let attachment = try await service.importPhotoAttachment(jpeg)

        await service.send("Remember that my car is blue", attachments: [attachment])

        let allMemories = await memoryStore.allMemories()
        for record in allMemories {
            #expect(!record.canonicalContent.contains(base64))
        }
    }
}
