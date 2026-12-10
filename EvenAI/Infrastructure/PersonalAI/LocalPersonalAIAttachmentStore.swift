import Foundation

/// Local, app-private persistence for Personal AI Chat attachment **bytes**
/// — separate from `PersonalAIConversationStore`, which only ever holds
/// `PersonalAIMessageAttachment` *metadata* inline in message JSON. This is
/// where the actual image data lives: one file per attachment, named by its
/// stable `UUID`, through the same `DocumentFileStoring` seam
/// (`EncryptedDocumentFile` in production) the conversation and memory
/// stores already use — identical encryption-at-rest guarantee, no new
/// crypto code, and atomic writes for free (`DocumentFileStoring`'s
/// conformers already write with `.atomic`).
///
/// Deliberately not `PersonalAIConversationStore`'s job: conversation JSON
/// stays small and text-only exactly as before, so decoding an old or new
/// conversation file is equally cheap regardless of how many photos a chat
/// has accumulated.
///
/// **Scoping**: attachments are keyed purely by their own globally-unique
/// `UUID`, never by conversation — there is no lookup-by-conversation API
/// at all. A message can only ever resolve the exact ids listed in its own
/// `attachments` array (see `PersonalAIMessageAttachment`), so one
/// conversation's attachment can never be accidentally resolved while
/// reading a different conversation — there is no code path that would let
/// it happen, since nothing here ever iterates "all attachments" and hands
/// one to the wrong caller.
///
/// **Deferred cleanup (Phase A intentionally does not implement this):**
/// today, deleting a conversation (`PersonalAIService.deleteConversation`)
/// is a *soft* delete — it tombstones the conversation/messages but never
/// removes anything, so there is nothing yet to safely clean up here either.
/// `LocalPersonalAIConversationStore.wipe()` (used for account deletion)
/// *does* hard-remove every conversation/message, and would be the correct,
/// unambiguous hook to also sweep this store's entire directory (every
/// attachment is orphaned the moment `wipe()` runs, with no risk of
/// deleting a live one) — but that integration is deliberately **not**
/// wired up in Phase A, to avoid touching `wipe()`'s existing, unaudited-
/// in-this-pass call sites. A future pass must either wire attachment
/// cleanup into `wipe()`, or introduce a real hard-delete path for a single
/// conversation and sweep only that conversation's attachment ids then.
protocol PersonalAIAttachmentStoring: Sendable {
    /// Persists `data` under `id`, overwriting any existing bytes for that
    /// id. Normal usage always mints a fresh `UUID` per attachment, so this
    /// is an overwrite only if a caller deliberately re-saves.
    func save(_ data: Data, id: UUID) async throws
    /// `nil` when nothing is stored for `id` — a normal, expected outcome
    /// (never attached, or already deleted), never a thrown error. A
    /// **thrown** error means a file exists for `id` but couldn't be read
    /// back intact (corrupt bytes, decryption/authentication failure) — a
    /// genuine fault distinct from "no attachment here."
    func load(id: UUID) async throws -> Data?
    /// Removes the stored bytes for `id`, if any. Idempotent — deleting an
    /// id with nothing stored is not an error.
    func delete(id: UUID) async throws
}

actor LocalPersonalAIAttachmentStore: PersonalAIAttachmentStoring {
    private let directory: URL
    private let fileStore: DocumentFileStoring

    init(directory: URL? = nil, fileStore: DocumentFileStoring = PlaintextDocumentFile()) {
        self.directory = directory ?? Self.defaultDirectory()
        self.fileStore = fileStore
    }

    /// `Application Support/PersonalAI/Attachments/` — a sibling of
    /// `LocalPersonalAIConversationStore`'s own `PersonalAI/` directory,
    /// same base resolution pattern.
    private static func defaultDirectory() -> URL {
        let fm = FileManager.default
        let base = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fm.temporaryDirectory
        let sub = base.appendingPathComponent("PersonalAI", isDirectory: true).appendingPathComponent("Attachments", isDirectory: true)
        try? fm.createDirectory(at: sub, withIntermediateDirectories: true)
        return sub
    }

    private func fileURL(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString, isDirectory: false)
    }

    func save(_ data: Data, id: UUID) async throws {
        try fileStore.write(data, to: fileURL(for: id))
    }

    func load(id: UUID) async throws -> Data? {
        try fileStore.read(from: fileURL(for: id))
    }

    func delete(id: UUID) async throws {
        try fileStore.delete(at: fileURL(for: id))
    }
}

/// In-memory conformer for tests/previews — same semantics, no disk. A
/// deliberately separate `Data` per id (no shared mutable buffer across
/// ids), so a corrupt-file test can simulate "bytes exist but don't decode"
/// without touching the real filesystem.
actor InMemoryPersonalAIAttachmentStore: PersonalAIAttachmentStoring {
    private var storage: [UUID: Data] = [:]

    init() {}

    func save(_ data: Data, id: UUID) async throws {
        storage[id] = data
    }

    func load(id: UUID) async throws -> Data? {
        storage[id]
    }

    func delete(id: UUID) async throws {
        storage.removeValue(forKey: id)
    }
}
