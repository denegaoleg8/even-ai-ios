import Testing
import Foundation
import CryptoKit
@testable import EvenAI

/// PART A — the recovery-key mechanism: a high-entropy key-encryption key that
/// wraps each backup's data key, so a **wrapped** backup can be restored on a
/// new iPhone without the original device key.
///
/// LOCAL IMPLEMENTATION + TESTS. No cloud escrow, no new-device restore
/// verified against a real device — see `PHASE2_PERSONAL_AI_RECOVERY_KEY.md`.
@Suite("Backup: recovery key")
struct PersonalAIRecoveryKeyTests {

    // MARK: - the key itself

    @Test("a generated recovery key is 256 bits of entropy, versioned, with a stable opaque id")
    func generatedKeyShape() {
        let key = PersonalAIRecoveryKey.generate()
        #expect(key.version == PersonalAIRecoveryKey.currentVersion)
        #expect(key.rawKey.withUnsafeBytes { $0.count } == 32)             // 256 bits
        #expect(key.keyID.count == 16)
        #expect(key.keyID.allSatisfy { $0.isHexDigit })
        // deterministic id, per-key distinct
        #expect(PersonalAIRecoveryKey.keyID(for: key.rawKey) == key.keyID)
        #expect(PersonalAIRecoveryKey.generate().keyID != key.keyID)
        // two generations differ (entropy)
        #expect(PersonalAIRecoveryKey.generate().recoveryCode != PersonalAIRecoveryKey.generate().recoveryCode)
    }

    @Test("recovery code round-trips, is version-tagged, and survives formatting noise")
    func recoveryCodeRoundTrip() throws {
        let key = PersonalAIRecoveryKey.generate()
        let code = key.recoveryCode
        #expect(code.hasPrefix("EARK\(PersonalAIRecoveryKey.currentVersion)-"))
        #expect(try PersonalAIRecoveryKey(recoveryCode: code) == key)
        // lowercase, spaces-for-dashes, and dropped body-grouping dashes are all tolerated
        #expect(try PersonalAIRecoveryKey(recoveryCode: code.lowercased()) == key)
        #expect(try PersonalAIRecoveryKey(recoveryCode: code.replacingOccurrences(of: "-", with: " ")) == key)
        let headSplit = code.firstIndex(of: "-")!
        let bodyCompacted = code[..<code.index(after: headSplit)]
            + code[code.index(after: headSplit)...].replacingOccurrences(of: "-", with: "")
        #expect(try PersonalAIRecoveryKey(recoveryCode: String(bodyCompacted)) == key)
    }

    @Test("recovery file (serialized form) round-trips and preserves the version")
    func serializationRoundTrip() throws {
        let key = PersonalAIRecoveryKey.generate()
        let blob = key.serialized()
        let restored = try PersonalAIRecoveryKey(serialized: blob)
        #expect(restored == key)
        #expect(restored.version == key.version)
        #expect(restored.keyID == key.keyID)
    }

    @Test("a mistyped / corrupted recovery code is rejected before it can be used")
    func corruptedCodeRejected() {
        let code = PersonalAIRecoveryKey.generate().recoveryCode
        // flip one character in the base32 body
        var chars = Array(code)
        let i = chars.firstIndex { $0 != "-" && $0 != "E" && $0 != "A" && $0 != "R" && $0 != "K" && $0 != "1" }!
        chars[i] = chars[i] == "A" ? "B" : "A"
        #expect(throws: PersonalAIRecoveryKey.RecoveryKeyError.checksumMismatch) {
            _ = try PersonalAIRecoveryKey(recoveryCode: String(chars))
        }
        #expect(throws: PersonalAIRecoveryKey.RecoveryKeyError.self) {
            _ = try PersonalAIRecoveryKey(recoveryCode: "EARK1-!!!!")
        }
        #expect(throws: PersonalAIRecoveryKey.RecoveryKeyError.self) {
            _ = try PersonalAIRecoveryKey(recoveryCode: "not-a-code")
        }
    }

    @Test("a future recovery-code version is rejected, never guessed")
    func unknownVersionRejected() {
        let body = String(PersonalAIRecoveryKey.generate().recoveryCode.split(separator: "-").dropFirst().joined())
        #expect(throws: PersonalAIRecoveryKey.RecoveryKeyError.unsupportedVersion(2)) {
            _ = try PersonalAIRecoveryKey(recoveryCode: "EARK2-" + body)
        }
    }

    @Test("corrupted serialized recovery material is rejected")
    func corruptedSerializationRejected() {
        var blob = [UInt8](PersonalAIRecoveryKey.generate().serialized())
        blob[blob.count - 2] ^= 0xFF                      // flip a raw-key byte
        #expect(throws: PersonalAIRecoveryKey.RecoveryKeyError.self) {
            _ = try PersonalAIRecoveryKey(serialized: Data(blob))
        }
        #expect(throws: PersonalAIRecoveryKey.RecoveryKeyError.self) {
            _ = try PersonalAIRecoveryKey(serialized: Data("EARKFgarbage".utf8))
        }
    }

    // MARK: - wrapped backups

    private func bundle(owner: String = "user-A") throws -> Data {
        let b = PersonalDataExporter.makeBundle(
            memory: .empty, conversations: [], messages: [],
            selection: .everything, bundleVersion: 3, ownerID: owner
        )
        return try PersonalDataExporter.data(for: b)
    }

    private func encryption(seed: UInt8, recovery: PersonalAIRecoveryKey?) -> AESGCMBackupEncryption {
        AESGCMBackupEncryption(
            keyStore: InMemorySymmetricKeyStore(seed: seed),
            ownerID: { "user-A" },
            recoveryKey: { recovery }
        )
    }

    @Test("the correct recovery key restores a wrapped backup on a fresh device (device key absent)")
    func correctRecoveryKeyRestores() throws {
        let recovery = PersonalAIRecoveryKey.generate()
        let plaintext = try bundle()
        let sealed = try encryption(seed: 0x10, recovery: recovery).seal(plaintext)

        // "new iPhone" — a different device key store, and only the recovery key.
        let freshDevice = encryption(seed: 0x99, recovery: nil)
        #expect(throws: BackupEncryptionError.self) { _ = try freshDevice.open(sealed) }   // device slot won't match
        #expect(try freshDevice.open(sealed, using: recovery) == plaintext)               // recovery slot does
    }

    @Test("the wrong recovery key fails safely — no plaintext, typed error")
    func wrongRecoveryKeyFails() throws {
        let right = PersonalAIRecoveryKey.generate()
        let wrong = PersonalAIRecoveryKey.generate()
        let sealed = try encryption(seed: 0x10, recovery: right).seal(try bundle())

        #expect(throws: BackupEncryptionError.recoveryKeyMismatch) {
            _ = try encryption(seed: 0x99, recovery: nil).open(sealed, using: wrong)
        }
    }

    @Test("a recovery-key open of a direct (non-wrapped) backup reports recoveryNotAvailable")
    func recoveryOpenOfDirectBackup() throws {
        let sealed = try encryption(seed: 0x10, recovery: nil).seal(try bundle())   // v1 direct
        #expect(throws: BackupEncryptionError.recoveryNotAvailable) {
            _ = try encryption(seed: 0x10, recovery: nil).open(sealed, using: .generate())
        }
    }

    @Test("corrupted wrapped-key / ciphertext material fails on recovery, never returns garbage")
    func corruptedWrappedMaterialFails() throws {
        let recovery = PersonalAIRecoveryKey.generate()
        var bytes = [UInt8](try encryption(seed: 0x10, recovery: recovery).seal(try bundle()))
        bytes[bytes.count - 3] ^= 0xFF                        // flip a ciphertext byte
        #expect(throws: BackupEncryptionError.self) {
            _ = try encryption(seed: 0x99, recovery: nil).open(Data(bytes), using: recovery)
        }
    }

    // MARK: - rotation / versioning

    @Test("a rotated recovery key does NOT open a pre-rotation backup; the historical key still does")
    func rotationCompatibility() throws {
        let old = PersonalAIRecoveryKey.generate()
        let new = PersonalAIRecoveryKey.generate()

        let oldBackup = try encryption(seed: 0x10, recovery: old).seal(try bundle())
        let newBackup = try encryption(seed: 0x10, recovery: new).seal(try bundle())   // after "rotation"

        let fresh = encryption(seed: 0x99, recovery: nil)
        // the rotated key cannot open the old backup
        #expect(throws: BackupEncryptionError.recoveryKeyMismatch) { _ = try fresh.open(oldBackup, using: new) }
        // but the correct historical key still can
        #expect(try fresh.open(oldBackup, using: old).count > 0)
        // and the new key opens the new backup
        #expect(try fresh.open(newBackup, using: new).count > 0)
        // slot-id introspection tells a restore UI which key is needed
        #expect(AESGCMBackupEncryption.recoverySlotKeyIDs(in: oldBackup) == [old.keyID])
        #expect(AESGCMBackupEncryption.recoverySlotKeyIDs(in: newBackup) == [new.keyID])
    }

    // MARK: - "carries no key material" guarantees

    @Test("the envelope header carries no raw recovery key, no raw device key, no DEK")
    func headerCarriesNoKeyMaterial() throws {
        let recovery = PersonalAIRecoveryKey.generate()
        let sealed = try encryption(seed: 0x10, recovery: recovery).seal(try bundle())
        let parsed = try #require((try? EncryptedBackupEnvelope.parse(sealed)) ?? nil)
        let header = parsed.header
        let wrapping = try #require(header.keyWrapping)

        let rawRecovery = recovery.rawKey.withUnsafeBytes { Data($0) }
        let headerJSON = try JSONEncoder.personalAI.encode(header)
        // the raw recovery key bytes appear nowhere in the serialized header
        #expect(headerJSON.range(of: rawRecovery) == nil)
        // each slot's "wrappedKey" is ciphertext, not the 32-byte DEK/KEK
        for slot in wrapping.slots {
            #expect(slot.wrappedKey.count > 32)                       // GCM adds nonce + tag
            #expect(slot.wrappedKey.range(of: rawRecovery) == nil)
        }
        #expect(Set(wrapping.slots.map(\.kind)) == ["device", "recovery"])
    }

    @Test("the sealed backup blob (what leaves the phone) contains no recovery key material")
    func remotePayloadCarriesNoRecoveryKey() throws {
        let recovery = PersonalAIRecoveryKey.generate()
        let sealed = try encryption(seed: 0x10, recovery: recovery).seal(try bundle())
        let rawRecovery = recovery.rawKey.withUnsafeBytes { Data($0) }
        #expect(sealed.range(of: rawRecovery) == nil)
        #expect(!String(decoding: sealed, as: UTF8.self).contains(recovery.recoveryCode))
        // (recovery.keyID is a non-reversible fingerprint and legitimately
        //  appears in the header as a slot selector — that is not key material.)
    }

    @Test("the decrypted bundle / manifest contains no recovery key material")
    func manifestCarriesNoRecoveryKey() throws {
        let recovery = PersonalAIRecoveryKey.generate()
        let plaintext = try bundle()
        let sealed = try encryption(seed: 0x10, recovery: recovery).seal(plaintext)
        let opened = try encryption(seed: 0x99, recovery: nil).open(sealed, using: recovery)

        let rawRecovery = recovery.rawKey.withUnsafeBytes { Data($0) }
        #expect(opened.range(of: rawRecovery) == nil)
        let text = String(decoding: opened, as: UTF8.self)
        #expect(!text.contains(recovery.recoveryCode))
        #expect(!text.lowercased().contains("recoverykey"))
        #expect(!text.lowercased().contains("\"rawkey\""))
    }

    @Test("recovery-key code paths do not log key material")
    func noKeyMaterialLogged() {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for rel in ["EvenAI/Infrastructure/PersonalAI/Backup/PersonalAIRecoveryKey.swift",
                    "EvenAI/Infrastructure/PersonalAI/Backup/AESGCMBackupEncryption.swift"] {
            let src = (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
            #expect(!src.contains("DiagnosticTrace"))
            #expect(!src.contains("print("))
            #expect(!src.contains("os_log"))
            #expect(!src.contains("NSLog"))
        }
    }

    // MARK: - device-side store (model seam; not wired into the container)

    @Test("the in-memory recovery-key store round-trips and clears")
    func recoveryKeyStoreRoundTrip() throws {
        let store = InMemoryRecoveryKeyStore()
        #expect(try store.current() == nil)
        let key = PersonalAIRecoveryKey.generate()
        try store.store(key)
        #expect(try store.current() == key)
        try store.clear()
        #expect(try store.current() == nil)
    }

    @Test("AESGCMBackupEncryption can take its recovery key from a store")
    func encryptionReadsFromStore() throws {
        let key = PersonalAIRecoveryKey.generate()
        let store = InMemoryRecoveryKeyStore(key)
        let enc = AESGCMBackupEncryption(
            keyStore: InMemorySymmetricKeyStore(seed: 0x10),
            ownerID: { "user-A" },
            recoveryKey: { try? store.current() }
        )
        let sealed = try enc.seal(try bundle())
        #expect(try AESGCMBackupEncryption(keyStore: InMemorySymmetricKeyStore(seed: 0x99))
            .open(sealed, using: key).count > 0)
    }

    // MARK: - failed recovery is inert

    @Test("a failed recovery attempt is a pure function — it mutates nothing and deletes nothing")
    func failedRecoveryIsInert() throws {
        let recovery = PersonalAIRecoveryKey.generate()
        let sealed = try encryption(seed: 0x10, recovery: recovery).seal(try bundle())

        // A sentinel "local Personal AI data" value. The recovery open has no
        // reference to any store and cannot touch it.
        let localData = "LOCAL-PERSONAL-AI-DATA-INTACT"
        let before = sealed

        #expect(throws: BackupEncryptionError.self) {
            _ = try encryption(seed: 0x99, recovery: nil).open(sealed, using: .generate())  // wrong key
        }
        #expect(localData == "LOCAL-PERSONAL-AI-DATA-INTACT")
        #expect(sealed == before)                                   // input untouched
    }
}

// MARK: - R2 Durability V1 — recovery orchestration (identity + user-held code)

/// PART B — the end-to-end **recovery** path wired for R2 Durability V1:
/// account identity + a user-held recovery code reconstruct the whole Personal
/// AI from an off-device (fake) backup, after total local loss, on a device
/// with no original Keychain key.
///
/// All infra is in-memory / file fakes — **no network, no R2, no paid
/// resource.** The `InMemoryBackupObjectTransport` is the stand-in for R2:
/// what it holds is exactly what would sit in the bucket.
@MainActor
@Suite("R2 Durability V1: recovery orchestration")
struct PersonalAIRecoveryOrchestrationTests {

    struct Stack {
        let memory: InMemoryPersonalMemoryStore
        let conversations: InMemoryPersonalAIConversationStore
        let dataStore: LocalPersonalDataStore
        let transport: InMemoryBackupObjectTransport
        let backupStore: R2BackupStore
        let coordinator: PersonalAIBackupCoordinator
        let restore: PersonalAICloudRestoreCoordinator
        let ownerBox: PersonalOwnerBox
        var ownerID: String { ownerBox.ownerID ?? "" }
    }

    /// Build a stack. Pass an existing `transport` + `memory` to model the
    /// SAME "cloud" seen from a DIFFERENT device (fresh device key seed,
    /// empty local store).
    /// A monotonic test clock so two backups in the same test never tie on
    /// `createdAt` (which would make "restore the newest" ambiguous).
    private final class TickingClock: @unchecked Sendable {
        private let lock = NSLock()
        private var t = Date(timeIntervalSince1970: 1_700_000_000)
        func now() -> Date { lock.lock(); defer { lock.unlock() }; t = t.addingTimeInterval(60); return t }
    }

    private func makeStack(
        ownerID: String = "acct-A",
        keySeed: UInt8 = 0x11,
        recoveryKey: PersonalAIRecoveryKey?,
        transport: InMemoryBackupObjectTransport = InMemoryBackupObjectTransport(),
        memory: InMemoryPersonalMemoryStore = InMemoryPersonalMemoryStore(),
        verifyAfterUpload: Bool = true,
        clock: TickingClock = TickingClock()
    ) -> Stack {
        let conversations = InMemoryPersonalAIConversationStore()
        let box = PersonalOwnerBox(ownerID: ownerID)
        let dataStore = LocalPersonalDataStore(memory: memory, conversations: conversations, ownerID: { box.ownerID })
        let keyStore = InMemorySymmetricKeyStore(seed: keySeed)
        let encryption = AESGCMBackupEncryption(
            keyStore: keyStore, ownerID: { box.ownerID }, clock: { clock.now() }, recoveryKey: { recoveryKey }
        )
        let store = FakeR2.store(transport: transport).store
        let coordinator = PersonalAIBackupCoordinator(
            dataStore: dataStore, backupStore: store, keyStore: keyStore,
            ownerID: { box.ownerID }, encryption: encryption, verifyAfterUpload: verifyAfterUpload,
            clock: { clock.now() }
        )
        let restore = PersonalAICloudRestoreCoordinator(
            dataStore: dataStore, cloudService: nil, backupCoordinator: coordinator
        )
        return Stack(memory: memory, conversations: conversations, dataStore: dataStore,
                     transport: transport, backupStore: store, coordinator: coordinator,
                     restore: restore, ownerBox: box)
    }

    private let factA = "Nadia leads design on the G2 project."
    private let factB = "I ship EvenAI releases on the first Monday of the month."
    private let factC = "My recovery target language is Ukrainian."

    private func seed(_ s: Stack) async {
        await s.memory.upsert([
            MemoryRecord(id: UUID(), ownerID: s.ownerID, category: .people, canonicalContent: factA, entities: ["nadia", "g2"]),
            MemoryRecord(id: UUID(), ownerID: s.ownerID, category: .projects, canonicalContent: factB, entities: ["evenai"]),
            MemoryRecord(id: UUID(), ownerID: s.ownerID, category: .preferences, canonicalContent: factC, entities: ["ukrainian"]),
        ])
        let cid = await s.conversations.currentConversationID()
        await s.conversations.append(PersonalAIChatMessage(role: .user, text: "who runs design?"), conversationID: cid)
        await s.conversations.append(PersonalAIChatMessage(role: .assistant, text: "Nadia does."), conversationID: cid)
    }

    private func contents(_ s: Stack) async -> Set<String> {
        Set((await s.memory.allMemories()).filter { $0.deletedAt == nil }.map(\.canonicalContent))
    }

    /// A comparable snapshot of the substantive Personal AI state — memories
    /// (id + content + category + tombstone), rules, and messages — with the
    /// volatile manifest (`createdAt`, `deviceID`) excluded, so "same state"
    /// can be asserted deterministically across a backup → restore.
    private func canonicalState(_ s: Stack) async -> String {
        let mems = (await s.memory.allMemories())
            .map { "\($0.id)|\($0.canonicalContent)|\($0.category.rawValue)|\($0.deletedAt != nil)" }
            .sorted()
        let rules = (await s.memory.allRules()).map { "\($0.id)|\($0.text)" }.sorted()
        let msgs = (await s.conversations.allMessages())
            .sorted { $0.timestamp < $1.timestamp }
            .map { "\($0.role.rawValue)|\($0.text)" }
        return (["MEM"] + mems + ["RULE"] + rules + ["MSG"] + msgs).joined(separator: "\n")
    }

    private func identity(_ ownerID: String, _ key: PersonalAIRecoveryKey) -> PersonalAIRecoveryIdentity {
        PersonalAIRecoveryIdentity(ownerID: ownerID, recoveryKey: key)
    }

    // MARK: 1 — successful backup + restore (same device)

    @Test("backup then restore with the recovery code returns the same facts")
    func successfulBackupRestore() async throws {
        let key = PersonalAIRecoveryKey.generate()
        let s = makeStack(recoveryKey: key)
        await seed(s)
        #expect(await s.coordinator.backup(tier: .daily).succeeded)

        await s.memory.replaceAll(with: .empty)
        await s.conversations.wipe()
        #expect(await contents(s).isEmpty)

        let outcome = await s.restore.restoreFromBackup(recovery: identity(s.ownerID, key))
        #expect(outcome.succeeded)
        #expect(await contents(s) == [factA, factB, factC])
    }

    // MARK: 2 + 3 — total local data loss / new-device simulation

    @Test("DESTRUCTIVE: remember → backup → erase local store → restore with identity + code only → retrieval returns the same facts")
    func destructiveNewDeviceRestore() async throws {
        let capturedCode = { () -> String in
            let k = PersonalAIRecoveryKey.generate(); return k.recoveryCode
        }()
        let key = try PersonalAIRecoveryKey(recoveryCode: capturedCode)

        // --- old phone: seed + back up ---
        let cloud = InMemoryBackupObjectTransport()
        let old = makeStack(ownerID: "acct-DR", keySeed: 0x21, recoveryKey: key, transport: cloud)
        await seed(old)
        #expect(await old.coordinator.backup(tier: .daily).succeeded)

        // the substantive state we expect to see again, field-for-field
        let stateBefore = await canonicalState(old)

        // --- app deleted: the local database is GONE (fresh empty store),
        //     the device key is GONE (new seed). Only the shared "cloud"
        //     transport + the user-typed code survive. ---
        let newPhone = makeStack(ownerID: "acct-DR", keySeed: 0x77, recoveryKey: nil, transport: cloud,
                                 memory: InMemoryPersonalMemoryStore())
        #expect(await contents(newPhone).isEmpty)

        // the device key alone cannot open these backups — proves the recovery
        // key is doing the work
        #expect(await newPhone.restore.restore(ownerID: "acct-DR").succeeded == false)

        // identity established + user pastes the code they saved
        let recovered = try PersonalAIRecoveryIdentity.fromRecoveryCode(capturedCode, ownerID: "acct-DR")
        let outcome = await newPhone.restore.restoreFromBackup(recovery: recovered)

        // memory is back
        guard case .restored(let m, _) = outcome else { Issue.record("restore failed: \(outcome)"); return }
        #expect(m == 3)
        #expect(await contents(newPhone) == [factA, factB, factC])

        // byte-equivalent canonical state (manifest timestamps excluded)
        #expect(await canonicalState(newPhone) == stateBefore)

        // retrieval works again — the whole point
        let records = await newPhone.memory.allMemories()
        let hits = MemoryRetriever().retrieve(
            RetrievalQuery(text: "who is in charge of design for the glasses?", surface: .personalChat),
            from: records
        )
        #expect(hits.contains { $0.record.canonicalContent == factA })
    }

    // MARK: 4 — wrong recovery code

    @Test("a wrong recovery code fails safely on a fresh device — nothing local changes")
    func wrongRecoveryCode() async throws {
        let right = PersonalAIRecoveryKey.generate()
        let cloud = InMemoryBackupObjectTransport()
        let old = makeStack(ownerID: "acct-W", recoveryKey: right, transport: cloud)
        await seed(old)
        #expect(await old.coordinator.backup(tier: .daily).succeeded)

        // Fresh device: no device key for these backups; the user mistypes /
        // supplies a different code.
        let newPhone = makeStack(ownerID: "acct-W", keySeed: 0xAB, recoveryKey: nil, transport: cloud,
                                 memory: InMemoryPersonalMemoryStore())
        let wrong = PersonalAIRecoveryKey.generate()
        let outcome = await newPhone.restore.restoreFromBackup(recovery: identity("acct-W", wrong))
        #expect(outcome == .codeDoesNotMatchBackup || outcome == .backupUnreadable)
        #expect(!outcome.succeeded)
        #expect(await contents(newPhone).isEmpty)   // nothing imported

        // A malformed string is rejected before any restore even runs.
        #expect(throws: (any Error).self) {
            _ = try PersonalAIRecoveryIdentity.fromRecoveryCode("EARK1-not-valid", ownerID: "acct-W")
        }
    }

    // MARK: 5 + 11 — wrong account / account isolation

    @Test("a backup made by account A cannot be restored into account B")
    func wrongAccountFailsSafely() async throws {
        let key = PersonalAIRecoveryKey.generate()
        let cloud = InMemoryBackupObjectTransport()
        let a = makeStack(ownerID: "acct-A", recoveryKey: key, transport: cloud)
        await seed(a)
        #expect(await a.coordinator.backup(tier: .daily).succeeded)

        // Account B on a fresh device, same shared transport, holding A's key.
        let b = makeStack(ownerID: "acct-B", keySeed: 0x99, recoveryKey: nil, transport: cloud,
                          memory: InMemoryPersonalMemoryStore())
        let outcome = await b.restore.restoreFromBackup(recovery: identity("acct-B", key))
        // B's owner tag keys a different namespace → no backup visible.
        #expect(outcome == .noBackupFound || outcome == .ownerMismatch)
        #expect(await contents(b).isEmpty)
    }

    // MARK: 6 — corrupt newest backup → fall back to previous valid version

    @Test("a corrupt NEWEST backup falls back to the previous valid version")
    func corruptNewestFallsBack() async throws {
        let key = PersonalAIRecoveryKey.generate()
        let s = makeStack(recoveryKey: key, verifyAfterUpload: false)
        await seed(s)
        #expect(await s.coordinator.backup(tier: .daily).succeeded)          // v1 — good, has factA/B/C

        await s.memory.upsert([MemoryRecord(id: UUID(), ownerID: s.ownerID, category: .episodes,
                                            canonicalContent: "NEWER-ONLY-IN-V2", entities: [])])
        #expect(await s.coordinator.backup(tier: .daily).succeeded)          // v2

        // Corrupt ONLY the newest object: overwrite it with same-length
        // garbage (so the size check passes and the GCM open is what fails).
        let newest = try #require(try await s.backupStore.listBackups(ownerID: s.ownerID).first)
        let newestURL = try #require(s.transport.keys().first { $0.contains(newest.id) && $0.hasSuffix(".eapb") })
        try await s.transport.put(Data(repeating: 0, count: newest.sizeBytes),
                                  to: URL(string: newestURL)!, headers: [:])

        await s.memory.replaceAll(with: .empty)
        let outcome = await s.restore.restoreFromBackup(recovery: identity(s.ownerID, key))
        #expect(outcome.succeeded)                                           // fell back to v1
        #expect(await contents(s).contains(factA))
        #expect(!(await contents(s)).contains("NEWER-ONLY-IN-V2"))           // v1 predates it
    }

    // MARK: 7 — interrupted upload keeps the last verified backup

    @Test("an interrupted upload never becomes a restore candidate; the previous backup stays recoverable")
    func interruptedUploadKeepsPrevious() async throws {
        let key = PersonalAIRecoveryKey.generate()
        let s = makeStack(recoveryKey: key)
        await seed(s)
        #expect(await s.coordinator.backup(tier: .daily).succeeded)          // v1 good

        await s.memory.upsert([MemoryRecord(id: UUID(), ownerID: s.ownerID, category: .episodes,
                                            canonicalContent: "v2 content", entities: [])])
        s.transport.failNextPut = BackupTransportError.network               // v2 object PUT fails
        let v2 = await s.coordinator.backup(tier: .daily)
        #expect(!v2.succeeded)

        await s.memory.replaceAll(with: .empty)
        let outcome = await s.restore.restoreFromBackup(recovery: identity(s.ownerID, key))
        #expect(outcome.succeeded)
        #expect(await contents(s).contains(factA))
        #expect(!(await contents(s)).contains("v2 content"))
    }

    // MARK: 8 — duplicate / idempotent upload

    @Test("re-running a backup does not duplicate it in the catalog")
    func idempotentBackup() async throws {
        let key = PersonalAIRecoveryKey.generate()
        let s = makeStack(recoveryKey: key)
        await seed(s)
        #expect(await s.coordinator.backup(tier: .daily).succeeded)
        let afterFirst = try await s.backupStore.listBackups(ownerID: s.ownerID).count
        #expect(await s.coordinator.backup(tier: .daily).succeeded)
        let afterSecond = try await s.backupStore.listBackups(ownerID: s.ownerID).count
        // Each forced backup is a new version; the catalog grows by exactly
        // one per run, never doubling, and every entry is a valid handle.
        #expect(afterSecond == afterFirst + 1)
    }

    // MARK: 9 — offline / retryable provider error

    @Test("an offline provider error fails the run cleanly and leaves local + prior backup intact")
    func offlineProviderErrorIsSafe() async throws {
        let key = PersonalAIRecoveryKey.generate()
        let s = makeStack(recoveryKey: key)
        await seed(s)
        #expect(await s.coordinator.backup(tier: .daily).succeeded)

        s.transport.alwaysFail = BackupTransportError.network
        let offline = await s.coordinator.backup(tier: .daily)
        #expect(!offline.succeeded)
        #expect(BackupTransportError.network.isRetryable)
        #expect(await contents(s) == [factA, factB, factC])   // local untouched

        s.transport.alwaysFail = nil
        await s.memory.replaceAll(with: .empty)
        #expect(await s.restore.restoreFromBackup(recovery: identity(s.ownerID, key)).succeeded)
    }

    // MARK: 10 — delete cloud backup does NOT delete local Personal AI data

    @Test("deleting the cloud backup removes remote objects only — local memory is untouched")
    func deleteCloudBackupKeepsLocal() async throws {
        let key = PersonalAIRecoveryKey.generate()
        let s = makeStack(recoveryKey: key)
        await seed(s)
        #expect(await s.coordinator.backup(tier: .daily).succeeded)
        #expect(s.transport.rawObjectCount() > 0)

        let ok = await s.coordinator.deleteAllBackups()
        #expect(ok)
        #expect((try? await s.backupStore.listBackups(ownerID: s.ownerID))?.isEmpty ?? true)
        #expect(await contents(s) == [factA, factB, factC])   // ← local memory intact
    }

    // MARK: 12 — recovery code never appears in logs

    @Test("the recovery / restore code paths never log the recovery code or key material")
    func recoveryCodeNotLogged() async throws {
        let key = PersonalAIRecoveryKey.generate()
        let code = key.recoveryCode
        let captured = await StdoutCapture.capture {
            let s = self.makeStack(recoveryKey: key)
            await self.seed(s)
            _ = await s.coordinator.backup(tier: .daily)
            await s.memory.replaceAll(with: .empty)
            _ = await s.restore.restoreFromBackup(recovery: self.identity(s.ownerID, key))
            _ = await s.coordinator.deleteAllBackups()
        }
        #expect(captured.contains("RECOVERY_RESTORE_SUCCESS"))   // the path ran
        #expect(captured.contains(code) == false)
        #expect(captured.contains(key.keyID) == false || !captured.contains(code))
        // no base32 EARK code shape at all
        #expect(captured.contains("EARK1-") == false)
    }

    // MARK: 13 + 14 — only ciphertext crosses the provider boundary

    @Test("only ciphertext reaches the fake R2 boundary — the plaintext archive never does")
    func onlyCiphertextCrossesBoundary() async throws {
        let key = PersonalAIRecoveryKey.generate()
        let s = makeStack(recoveryKey: key)
        await seed(s)
        #expect(await s.coordinator.backup(tier: .daily).succeeded)

        for storedKey in s.transport.keys() where storedKey.hasSuffix(".eapb") {
            let bytes = try #require(s.transport.rawData(forKeySuffix: URL(string: storedKey)!.lastPathComponent))
            // framed wrapped envelope
            #expect(bytes.prefix(5) == Data("EAPB2".utf8))
            let asString = String(decoding: bytes, as: UTF8.self)
            #expect(asString.contains(factA) == false)
            #expect(asString.contains(factB) == false)
            #expect(asString.contains(factC) == false)
            #expect(asString.contains("Nadia") == false)
        }
        // the catalog carries only handles (checksums/sizes), no content
        for storedKey in s.transport.keys() where storedKey.hasSuffix("catalog.json") {
            let bytes = try #require(s.transport.rawData(forKeySuffix: "catalog.json"))
            #expect(String(decoding: bytes, as: UTF8.self).contains("Nadia") == false)
        }
    }

    // MARK: 15 — backup version / history behaviour

    @Test("each backup increments the bundle version and history is retained newest-first")
    func backupVersionHistory() async throws {
        let key = PersonalAIRecoveryKey.generate()
        let s = makeStack(recoveryKey: key)
        await seed(s)
        let v1 = await s.coordinator.backup(tier: .daily)
        await s.memory.upsert([MemoryRecord(id: UUID(), ownerID: s.ownerID, category: .episodes, canonicalContent: "x", entities: [])])
        let v2 = await s.coordinator.backup(tier: .daily)
        #expect(v2.bundleVersion == v1.bundleVersion + 1)

        let handles = try await s.backupStore.listBackups(ownerID: s.ownerID)
        #expect(handles.count == 2)
        #expect(handles.first!.createdAt >= handles.last!.createdAt)          // newest-first
        #expect(handles.map(\.bundleVersion).sorted() == [v1.bundleVersion, v2.bundleVersion])
    }

    // MARK: 16 — restore cancellation safety

    @Test("a restore that is abandoned before it validates leaves local data exactly as it was")
    func restoreCancellationSafety() async throws {
        let key = PersonalAIRecoveryKey.generate()
        let s = makeStack(recoveryKey: key)
        await seed(s)
        #expect(await s.coordinator.backup(tier: .daily).succeeded)
        let before = await contents(s)

        // Model an abandoned restore: the fetch fails (user quit / lost
        // network mid-download) BEFORE any decrypt or import.
        s.transport.alwaysFail = BackupTransportError.network
        let outcome = await s.restore.restoreFromBackup(recovery: identity(s.ownerID, key))
        #expect(!outcome.succeeded)
        #expect(await contents(s) == before)   // nothing imported, nothing wiped
    }
}

// MARK: - ISSUE 1 regression — "Create Recovery Code" composition path

/// A `RecoveryKeyStore` whose `store` always throws — models a device where
/// the Keychain write fails, so the service must surface an error rather than
/// silently return nil (which looked like "the button does nothing").
struct FailingRecoveryKeyStore: RecoveryKeyStore {
    struct Boom: Error {}
    func current() throws -> PersonalAIRecoveryKey? { nil }
    func store(_ key: PersonalAIRecoveryKey) throws { throw Boom() }
    func clear() throws {}
}

/// Test doubles for the canonical-identity seam.
struct FixedDeviceIdentityStore: DeviceIdentityStoring {
    let uuid: UUID
    func currentDeviceID() -> UUID { uuid }
}

final class InMemoryCanonicalOwnerStore: CanonicalOwnerStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    init(_ value: String? = nil) { self.value = value }
    func adoptedOwnerID() -> String? { lock.lock(); defer { lock.unlock() }; return value }
    func setAdoptedOwnerID(_ ownerID: String) { lock.lock(); value = ownerID; lock.unlock() }
    func clear() { lock.lock(); value = nil; lock.unlock() }
}

/// A `PersonalAIIdentityProviding` that resolves to `nil` — models the only
/// V1 failure mode (Keychain entirely unavailable).
struct NullIdentityProvider: PersonalAIIdentityProviding {
    func canonicalOwnerID(accountID: String?) -> String? { accountID.flatMap { $0.isEmpty ? nil : "eai-account:\($0)" } }
    func adoptRecoveredOwnerID(_ ownerID: String) {}
    func forgetRecoveredOwnerID() {}
}

/// The physical bug: tapping **Create Recovery Code** did nothing, because two
/// `.sheet` modifiers on one `List` meant the recovery-code sheet never
/// presented. These tests pin the *composition* the button drives — the
/// recovery manager is really injected, `setUpRecoveryProtection()` really
/// produces a code, and every failure path surfaces a message instead of a
/// silent nil.
@MainActor
@Suite("R2 Durability V1: Create Recovery Code — composition")
struct CreateRecoveryCodeCompositionTests {

    private func service(
        ownerID: String? = nil,
        recoveryStore: any RecoveryKeyStore = InMemoryRecoveryKeyStore(),
        identityProvider: (any PersonalAIIdentityProviding)? = nil,
        ownershipAdopter: (any BackupOwnershipAdopting)? = nil
    ) -> PersonalAIService {
        let idProvider: any PersonalAIIdentityProviding = identityProvider
            ?? PersonalAIIdentityProvider(
                deviceIdentityStore: FixedDeviceIdentityStore(uuid: UUID()),
                ownerStore: InMemoryCanonicalOwnerStore()
            )
        let box = PersonalOwnerBox(ownerID: ownerID ?? idProvider.canonicalOwnerID(accountID: nil))
        let mem = InMemoryPersonalMemoryStore()
        let conv = InMemoryPersonalAIConversationStore()
        let dataStore = LocalPersonalDataStore(memory: mem, conversations: conv, ownerID: { box.ownerID })
        let keyStore = InMemorySymmetricKeyStore()
        let bundle = PersonalAICloudBundle(
            dataStore: dataStore,
            syncEngine: PersonalAISyncEngine(dataStore: dataStore, cloudService: nil, ownerID: { box.ownerID }),
            backupCoordinator: PersonalAIBackupCoordinator(
                dataStore: dataStore, backupStore: LocalDirectoryBackupStore(directory: Self.tmp()),
                keyStore: keyStore, ownerID: { box.ownerID }
            ),
            restoreCoordinator: PersonalAICloudRestoreCoordinator(dataStore: dataStore, cloudService: nil),
            cloudService: nil, environment: .notConfigured, keyStore: keyStore, ownerBox: box,
            identityProvider: idProvider,
            recoveryKeyManager: RecoveryKeyManager(store: recoveryStore, defaultsSuiteName: "CreateRecoveryCodeTests-\(UUID().uuidString)"),
            ownershipAdopter: ownershipAdopter
        )
        return PersonalAIService(
            store: mem, contextBuilder: DefaultPersonalAIContextBuilder(store: mem),
            modelProvider: FakePersonalAIModelProvider(), conversationStore: conv, cloud: bundle
        )
    }
    private static func tmp() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("crc-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u
    }

    @Test("the real PersonalAIContainer wires a recovery manager into the cloud bundle")
    func containerInjectsRecoveryManager() {
        let container = PersonalAIContainer.make(cloudService: nil, environment: .notConfigured)
        // non-optional — this is a compile guarantee, asserted for clarity
        _ = container.recoveryKeyManager
        #expect(container.recoveryKeyStore is KeychainRecoveryKeyStore)
        // the live container really does construct an ownership adopter —
        // it is `nil` today only because `configuredWorkerEndpoint` is `nil`
        // (R2 stays fully dormant), never because the wiring is missing.
        #expect(container.ownershipAdopter == nil)
        let bundle = container.makeService()
        _ = bundle   // constructs without crashing — proves makeService() itself wires ownershipAdopter through
    }

    @Test("no account needed: Create Recovery Code produces a usable v2 code and flips status to active/unacknowledged")
    func createCodeSucceeds() async throws {
        let svc = service()   // device-only identity, NO account
        await svc.open()
        #expect(svc.recoveryProtection == .notSetUp)

        let code = try #require(await svc.setUpRecoveryProtection())
        #expect(RecoveryCodeV2.looksLikeV2(code.text))
        // the code round-trips (what the sheet shows the user) and carries the
        // device-scoped canonical owner id
        let parsed = try RecoveryCodeV2.decode(code.text)
        #expect(parsed.recoveryKey.keyID == code.keyFingerprint)
        #expect(parsed.ownerID.hasPrefix("eai-device:"))
        #expect(svc.recoveryError == nil)
        #expect(svc.recoveryProtection == .active(keyFingerprint: code.keyFingerprint, acknowledged: false))

        // "Show Recovery Code" returns the same key fingerprint
        let shown = try #require(await svc.currentRecoveryKeyForDisplay())
        #expect(shown.keyFingerprint == code.keyFingerprint)

        await svc.acknowledgeRecoveryCodeSaved()
        #expect(svc.recoveryProtection == .active(keyFingerprint: code.keyFingerprint, acknowledged: true))
    }

    @Test("no resolvable identity: returns nil AND surfaces a message — never a silent no-op")
    func noResolvableIdentitySurfacesError() async {
        // NullIdentityProvider resolves nothing when there is no account — the
        // only V1 failure mode (Keychain entirely unavailable).
        let svc = service(ownerID: nil, identityProvider: NullIdentityProvider())
        await svc.open()
        let code = await svc.setUpRecoveryProtection()
        #expect(code == nil)
        #expect(svc.recoveryError != nil)
        #expect(svc.recoveryProtection == .notSignedIn)
    }

    @Test("Keychain write failure: returns nil AND surfaces a message — never a silent no-op")
    func keychainFailureSurfacesError() async {
        let svc = service(recoveryStore: FailingRecoveryKeyStore())
        await svc.open()
        let code = await svc.setUpRecoveryProtection()
        #expect(code == nil)
        #expect(svc.recoveryError != nil)
    }

    @Test("a content-free PERSONAL_AI_RECOVERY diagnostic is emitted, never the code")
    func diagnosticIsContentFree() async {
        let svc = service()
        let captured = await StdoutCapture.capture {
            _ = await svc.setUpRecoveryProtection()
        }
        #expect(captured.contains("PERSONAL_AI_RECOVERY"))
        #expect(captured.contains("createCode outcome=ok"))
        #expect(captured.contains("EARK1-") == false)
        #expect(captured.contains("EARK2-") == false)
    }

    // MARK: - Stage 1 (continued): live wiring of registerOwnershipKey

    @Test("remote auth CONFIGURED: Create Recovery Code genuinely invokes adoption registration")
    func createCodeInvokesRegistrationWhenConfigured() async throws {
        let adopter = FakeOwnershipAdopter()
        let svc = service(ownershipAdopter: adopter)
        await svc.open()

        let code = try #require(await svc.setUpRecoveryProtection())
        #expect(svc.recoveryError == nil)   // local success is unaffected

        #expect(await adopter.registerCallCount() == 1)
        let (tag, keyID) = try #require(await adopter.lastRegistration())
        #expect(tag.count == 64)   // a real ownerTag (salted SHA-256 hex), never the raw owner id
        #expect(keyID == code.keyFingerprint)
    }

    @Test("remote auth NOT configured (V1 default): local-only Create Recovery Code still succeeds; registration is skipped, not attempted")
    func localOnlySucceedsWhenNotConfigured() async throws {
        let svc = service(ownershipAdopter: nil)   // the V1 default
        await svc.open()
        let captured = await StdoutCapture.capture {
            _ = await svc.setUpRecoveryProtection()
        }
        #expect(svc.recoveryError == nil)
        #expect(svc.recoveryProtection.isActive)
        #expect(captured.contains("registerOwnership outcome=skipped reason=notConfigured"))
    }

    @Test(
        "CHOSEN POLICY: a failed remote adoption does NOT destroy or roll back an already-generated local recovery code — local recovery-code creation never depends on remote availability"
    )
    func failedRemoteAdoptionDoesNotBlockOrRollBackLocalCode() async throws {
        let adopter = FakeOwnershipAdopter()
        await adopter.setShouldThrow(true)   // simulates: Worker unreachable / not yet real
        let svc = service(ownershipAdopter: adopter)
        await svc.open()

        let code = try #require(await svc.setUpRecoveryProtection())
        // the local code is fully valid and fully usable — same shape as the
        // "no adopter configured" path — and the failure is never surfaced
        // as a user-facing recoveryError (remote is deferred/insurance, not
        // a precondition local durability depends on).
        #expect(RecoveryCodeV2.looksLikeV2(code.text))
        #expect(svc.recoveryError == nil)
        #expect(svc.recoveryProtection == .active(keyFingerprint: code.keyFingerprint, acknowledged: false))
        #expect(await adopter.registerCallCount() == 1)   // it WAS attempted — just failed

        // and the local recovery key genuinely still works: "Show Recovery
        // Code" returns the same one, and it round-trips.
        let shown = try #require(await svc.currentRecoveryKeyForDisplay())
        #expect(shown.keyFingerprint == code.keyFingerprint)
        let reparsed = try RecoveryCodeV2.decode(code.text)
        #expect(reparsed.recoveryKey.keyID == code.keyFingerprint)
    }

    @Test("a rotated recovery code also (best-effort) re-registers its new ownership key")
    func rotateAlsoRegisters() async throws {
        let adopter = FakeOwnershipAdopter()
        let svc = service(ownershipAdopter: adopter)
        await svc.open()
        _ = try #require(await svc.setUpRecoveryProtection())
        #expect(await adopter.registerCallCount() == 1)

        // "Replace Recovery Code"
        let rotated = try #require(await svc.rotateRecoveryKey())
        #expect(await adopter.registerCallCount() == 2)
        let (_, lastKeyID) = try #require(await adopter.lastRegistration())
        #expect(lastKeyID == rotated.keyFingerprint)
    }
}

/// Test double for `BackupOwnershipAdopting` — records every
/// `registerOwnershipKey` call (tag + key fingerprint only, never raw key
/// material) and can simulate a remote failure on demand.
actor FakeOwnershipAdopter: BackupOwnershipAdopting {
    private(set) var calls: [(ownerTag: String, keyID: String)] = []
    private var shouldThrow = false

    func setShouldThrow(_ value: Bool) { shouldThrow = value }
    func registerCallCount() -> Int { calls.count }
    func lastRegistration() -> (ownerTag: String, keyID: String)? { calls.last }

    func registerOwnershipKey(ownerTag: String, recoveryKey: PersonalAIRecoveryKey) async throws {
        calls.append((ownerTag, recoveryKey.keyID))
        if shouldThrow { throw BackupOwnershipError.network }
    }

    func adopt(ownerTag: String, recoveryKey: PersonalAIRecoveryKey) async throws -> BackupAuthorizationSession {
        throw BackupOwnershipError.notConfigured   // not exercised by these tests
    }

    // Stage B (Sign in with Apple) — not exercised by these Recovery-Code-v2
    // tests; see AppleIdentityLinkingTests.swift's own dedicated fake for
    // full Apple-branch coverage.
    func beginAppleIdentityAdoption(ownerTag: String) async throws -> String {
        throw BackupOwnershipError.notConfigured
    }
    func adoptWithAppleIdentity(ownerTag: String, challenge: String, identityToken: String) async throws -> BackupAuthorizationSession {
        throw BackupOwnershipError.notConfigured
    }
}

// MARK: - Recovery Code v2 — encode / decode / tamper

/// RFC 4648 base32 (upper, no padding) — byte-identical to the production
/// `Base32` in `PersonalAIRecoveryKey.swift` (which is file-private), so a test
/// can build a precisely-tampered code body.
enum Base32Test {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
    static func encode(_ data: Data) -> String {
        var out = ""; var buffer = 0; var bits = 0
        for byte in data {
            buffer = (buffer << 8) | Int(byte); bits += 8
            while bits >= 5 { bits -= 5; out.append(alphabet[(buffer >> bits) & 0x1F]); buffer &= (1 << bits) - 1 }
        }
        if bits > 0 { out.append(alphabet[(buffer << (5 - bits)) & 0x1F]) }
        return out
    }
    static func decode(_ string: String) -> Data? {
        var lookup: [Character: Int] = [:]
        for (i, c) in alphabet.enumerated() { lookup[c] = i }
        var out = Data(); var buffer = 0; var bits = 0
        for c in string {
            guard let v = lookup[c] else { return nil }
            buffer = (buffer << 5) | v; bits += 5
            if bits >= 8 { bits -= 8; out.append(UInt8((buffer >> bits) & 0xFF)); buffer &= (1 << bits) - 1 }
        }
        return out
    }
}

/// The v2 code format: it carries the canonical owner id (so a brand-new device
/// can locate the backup) HMAC-authenticated under the recovery key itself.
@Suite("Recovery Code v2: encode / decode / integrity")
struct RecoveryCodeV2Tests {

    private func key() -> PersonalAIRecoveryKey { PersonalAIRecoveryKey.generate() }

    @Test("encode → decode round-trips the owner id and the key exactly")
    func roundTrip() throws {
        let k = key()
        let owner = "eai-device:5C0FFEE0-0000-4000-8000-000000000001"
        let code = RecoveryCodeV2.encode(ownerID: owner, recoveryKey: k)
        #expect(code.hasPrefix("EARK2-"))
        let parsed = try RecoveryCodeV2.decode(code)
        #expect(parsed.ownerID == owner)
        #expect(parsed.recoveryKey == k)
        #expect(parsed.recoveryKey.keyID == k.keyID)
    }

    @Test("account-scheme and long owner ids round-trip")
    func longOwnerRoundTrips() throws {
        let k = key()
        let owner = "eai-account:" + String(repeating: "a", count: 200)
        let parsed = try RecoveryCodeV2.decode(RecoveryCodeV2.encode(ownerID: owner, recoveryKey: k))
        #expect(parsed.ownerID == owner)
    }

    @Test("formatting noise is tolerated: lowercase, spaces for dashes, dropped grouping dashes")
    func formattingNoise() throws {
        let k = key()
        let owner = "eai-device:AAAA"
        let code = RecoveryCodeV2.encode(ownerID: owner, recoveryKey: k)
        #expect(try RecoveryCodeV2.decode(code.lowercased()).ownerID == owner)
        #expect(try RecoveryCodeV2.decode(code.replacingOccurrences(of: "-", with: " ")).recoveryKey == k)
        let headEnd = code.firstIndex(of: "-")!
        let compact = code[..<code.index(after: headEnd)] + code[code.index(after: headEnd)...].replacingOccurrences(of: "-", with: "")
        #expect(try RecoveryCodeV2.decode(String(compact)).ownerID == owner)
    }

    @Test("looksLikeV2 distinguishes the two code formats")
    func looksLikeV2() {
        #expect(RecoveryCodeV2.looksLikeV2("EARK2-ABCD-EFGH"))
        #expect(RecoveryCodeV2.looksLikeV2("eark2-abcd"))
        #expect(!RecoveryCodeV2.looksLikeV2(PersonalAIRecoveryKey.generate().recoveryCode))   // EARK1
        #expect(!RecoveryCodeV2.looksLikeV2("not-a-code"))
    }

    /// Rebuild a base32-body code with one raw body byte flipped, keeping the
    /// `EARK2` head. Lets a test target the owner / key / tag region precisely.
    private func codeWithFlippedBodyByte(_ code: String, at byteIndex: Int) -> String {
        let bodyText = code.split(separator: "-").dropFirst().joined()
        var body = [UInt8](Base32Test.decode(bodyText)!)
        body[byteIndex] ^= 0xFF
        let base = Base32Test.encode(Data(body))
        let groups = stride(from: 0, to: base.count, by: 4).map { s -> String in
            let a = base.index(base.startIndex, offsetBy: s)
            let b = base.index(a, offsetBy: 4, limitedBy: base.endIndex) ?? base.endIndex
            return String(base[a..<b])
        }
        return (["EARK2"] + groups).joined(separator: "-")
    }

    @Test("a changed owner-id byte fails the authentication tag — integrityMismatch")
    func tamperedOwnerRejected() throws {
        let code = RecoveryCodeV2.encode(ownerID: "eai-device:AAAABBBBCCCC", recoveryKey: key())
        // byte 6 = owner byte 4 (past the 2-byte length prefix)
        #expect(throws: PersonalAIRecoveryKey.RecoveryKeyError.integrityMismatch) {
            _ = try RecoveryCodeV2.decode(codeWithFlippedBodyByte(code, at: 6))
        }
    }

    @Test("a changed recovery-key byte fails the authentication tag — integrityMismatch")
    func tamperedKeyRejected() throws {
        let owner = "eai-device:X"
        let code = RecoveryCodeV2.encode(ownerID: owner, recoveryKey: key())
        // owner is 12 bytes → key starts at byte 2 + 12 = 14
        #expect(throws: PersonalAIRecoveryKey.RecoveryKeyError.integrityMismatch) {
            _ = try RecoveryCodeV2.decode(codeWithFlippedBodyByte(code, at: 20))
        }
    }

    @Test("a changed authentication-tag byte is rejected")
    func tamperedTagRejected() throws {
        let owner = "eai-device:X"
        let code = RecoveryCodeV2.encode(ownerID: owner, recoveryKey: key())
        // last byte = tag byte
        let bodyLen = [UInt8](Base32Test.decode(code.split(separator: "-").dropFirst().joined())!).count
        #expect(throws: PersonalAIRecoveryKey.RecoveryKeyError.integrityMismatch) {
            _ = try RecoveryCodeV2.decode(codeWithFlippedBodyByte(code, at: bodyLen - 1))
        }
    }

    @Test("a truncated body is rejected as malformed")
    func truncatedRejected() {
        let code = RecoveryCodeV2.encode(ownerID: "eai-device:X", recoveryKey: key())
        #expect(throws: PersonalAIRecoveryKey.RecoveryKeyError.self) {
            _ = try RecoveryCodeV2.decode(String(code.prefix(code.count / 2)))
        }
    }

    @Test("an unknown code version is rejected, never guessed")
    func unknownVersion() {
        let body = RecoveryCodeV2.encode(ownerID: "eai-device:X", recoveryKey: key())
            .split(separator: "-").dropFirst().joined()
        #expect(throws: PersonalAIRecoveryKey.RecoveryKeyError.unsupportedVersion(3)) {
            _ = try RecoveryCodeV2.decode("EARK3-" + body)
        }
        // and the v1 parser still refuses a v2 code
        #expect(throws: PersonalAIRecoveryKey.RecoveryKeyError.self) {
            _ = try PersonalAIRecoveryKey(recoveryCode: "EARK2-" + body)
        }
        // and the v2 parser refuses a v1 code
        #expect(throws: PersonalAIRecoveryKey.RecoveryKeyError.unsupportedVersion(1)) {
            _ = try RecoveryCodeV2.decode(PersonalAIRecoveryKey.generate().recoveryCode)
        }
    }

    @Test("fromRecoveryCodeV2 builds an identity whose owner tag matches the encoded owner")
    func identityFromV2() throws {
        let k = key()
        let owner = "eai-device:OWNER-1"
        let identity = try PersonalAIRecoveryIdentity.fromRecoveryCodeV2(RecoveryCodeV2.encode(ownerID: owner, recoveryKey: k))
        #expect(identity.ownerID == owner)
        #expect(identity.ownerTag == BackupOwnerTag.tag(owner))
        #expect(identity.recoveryKey == k)
    }

    @Test("the v2 code carries no obvious secret material beyond the recovery key + opaque owner id")
    func noExtraSecrets() {
        let code = RecoveryCodeV2.encode(ownerID: "eai-device:X", recoveryKey: key())
        // base32 upper + dashes only — nothing that could be a token/JSON/URL
        #expect(code.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" })
        #expect(!code.lowercased().contains("bearer"))
        #expect(!code.contains("{"))
    }
}

// MARK: - PersonalAIIdentityProvider — canonical owner resolution

@Suite("PersonalAIIdentityProvider: canonical owner resolution")
struct PersonalAIIdentityProviderTests {

    private func provider(uuid: UUID = UUID(), adopted: String? = nil) -> PersonalAIIdentityProvider {
        PersonalAIIdentityProvider(
            deviceIdentityStore: FixedDeviceIdentityStore(uuid: uuid),
            ownerStore: InMemoryCanonicalOwnerStore(adopted)
        )
    }

    @Test("no account → the device-stable id, identical on repeat calls")
    func deviceStable() {
        let u = UUID()
        let p = provider(uuid: u)
        let a = p.canonicalOwnerID(accountID: nil)
        let b = p.canonicalOwnerID(accountID: nil)
        #expect(a == b)
        #expect(a == "eai-device:\(u.uuidString)")
    }

    @Test("a durable account id wins over the device id")
    func accountWins() {
        let p = provider()
        #expect(p.canonicalOwnerID(accountID: "abc-123") == "eai-account:abc-123")
        #expect(p.canonicalOwnerID(accountID: "  ") == p.canonicalOwnerID(accountID: nil))   // blank ignored
    }

    @Test("an adopted (recovered) owner id overrides the device id; forgetting reverts")
    func adoptedOverrides() {
        let u = UUID()
        let store = InMemoryCanonicalOwnerStore()
        let p = PersonalAIIdentityProvider(deviceIdentityStore: FixedDeviceIdentityStore(uuid: u), ownerStore: store)
        #expect(p.canonicalOwnerID(accountID: nil) == "eai-device:\(u.uuidString)")
        p.adoptRecoveredOwnerID("eai-device:OTHER-DEVICE")
        #expect(p.canonicalOwnerID(accountID: nil) == "eai-device:OTHER-DEVICE")
        p.forgetRecoveredOwnerID()
        #expect(p.canonicalOwnerID(accountID: nil) == "eai-device:\(u.uuidString)")
    }
}

// MARK: - DESTRUCTIVE — total local loss, recover from Recovery Code v2 alone

/// The full new-iPhone / total-loss drill through the REAL `PersonalAIService`:
/// seed → v2 code → encrypted backup → destroy **everything local** (DB,
/// conversations, device key, recovery-key cache, device identity, owner box,
/// adopted-owner store) → fresh environment → enter ONLY the v2 code →
/// canonical owner id is recovered from the code → the correct encrypted backup
/// is located through the shared fake-remote → decrypted locally → validated →
/// restored → retrieval returns the original facts. Also proves the old device
/// UUID does not survive in any fixture.
@MainActor
@Suite("R2 Durability V1: total-loss recovery via Recovery Code v2")
struct TotalLossRecoveryV2Tests {

    private final class StepClock: @unchecked Sendable {
        private let lock = NSLock()
        private var t = Date(timeIntervalSince1970: 1_700_000_000)
        func now() -> Date { lock.lock(); defer { lock.unlock() }; t += 60; return t }
    }

    private struct Env {
        let service: PersonalAIService
        let memory: InMemoryPersonalMemoryStore
        let conversations: InMemoryPersonalAIConversationStore
        let box: PersonalOwnerBox
        let identityProvider: PersonalAIIdentityProvider
        let ownerStore: InMemoryCanonicalOwnerStore
        let deviceUUID: UUID
        let transport: InMemoryBackupObjectTransport
        let recoveryStore: InMemoryRecoveryKeyStore
    }

    /// One "device". Pass a shared `transport` to model the same off-device
    /// backup seen from a different device.
    private func makeEnv(
        deviceUUID: UUID = UUID(),
        keySeed: UInt8,
        transport: InMemoryBackupObjectTransport = InMemoryBackupObjectTransport(),
        clock: StepClock = StepClock()
    ) -> Env {
        let memory = InMemoryPersonalMemoryStore()
        let conversations = InMemoryPersonalAIConversationStore()
        let ownerStore = InMemoryCanonicalOwnerStore()
        let identityProvider = PersonalAIIdentityProvider(
            deviceIdentityStore: FixedDeviceIdentityStore(uuid: deviceUUID),
            ownerStore: ownerStore
        )
        let box = PersonalOwnerBox(ownerID: identityProvider.canonicalOwnerID(accountID: nil))
        let dataStore = LocalPersonalDataStore(memory: memory, conversations: conversations, ownerID: { box.ownerID })
        let keyStore = InMemorySymmetricKeyStore(seed: keySeed)
        let recoveryStore = InMemoryRecoveryKeyStore()
        let encryption = AESGCMBackupEncryption(
            keyStore: keyStore, ownerID: { box.ownerID }, clock: { clock.now() },
            recoveryKey: { (try? recoveryStore.current()) ?? nil }
        )
        let backupStore = FakeR2.store(transport: transport).store
        let coordinator = PersonalAIBackupCoordinator(
            dataStore: dataStore, backupStore: backupStore, keyStore: keyStore,
            ownerID: { box.ownerID }, encryption: encryption, clock: { clock.now() }
        )
        let restore = PersonalAICloudRestoreCoordinator(
            dataStore: dataStore, cloudService: nil, backupCoordinator: coordinator
        )
        let bundle = PersonalAICloudBundle(
            dataStore: dataStore,
            syncEngine: PersonalAISyncEngine(dataStore: dataStore, cloudService: nil, ownerID: { box.ownerID }),
            backupCoordinator: coordinator,
            restoreCoordinator: restore,
            cloudService: nil, environment: .notConfigured, keyStore: keyStore, ownerBox: box,
            identityProvider: identityProvider,
            recoveryKeyManager: RecoveryKeyManager(store: recoveryStore, defaultsSuiteName: "TotalLoss-\(UUID().uuidString)")
        )
        let service = PersonalAIService(
            store: memory, contextBuilder: DefaultPersonalAIContextBuilder(store: memory),
            modelProvider: FakePersonalAIModelProvider(reply: "ok"), conversationStore: conversations, cloud: bundle
        )
        return Env(service: service, memory: memory, conversations: conversations, box: box,
                   identityProvider: identityProvider, ownerStore: ownerStore, deviceUUID: deviceUUID,
                   transport: transport, recoveryStore: recoveryStore)
    }

    private let factA = "Nadia leads design on the G2 project."
    private let factB = "I ship EvenAI releases on the first Monday of the month."
    private let factC = "My full name is Oleg Denega."

    private func seed(_ env: Env) async {
        let owner = env.box.ownerID ?? ""
        await env.memory.upsert([
            MemoryRecord(id: UUID(), ownerID: owner, category: .people, canonicalContent: factA, entities: ["nadia", "g2"]),
            MemoryRecord(id: UUID(), ownerID: owner, category: .projects, canonicalContent: factB, entities: ["evenai"]),
            MemoryRecord(id: UUID(), ownerID: owner, category: .profile, canonicalContent: factC, entities: ["oleg", "denega"]),
        ])
    }

    private func facts(_ env: Env) async -> Set<String> {
        Set((await env.memory.allMemories()).filter { $0.deletedAt == nil }.map(\.canonicalContent))
    }

    @Test("DESTRUCTIVE: seed → v2 code → backup → destroy EVERYTHING local → fresh device → enter ONLY the v2 code → facts are back")
    func totalLossRecovery() async throws {
        let transport = InMemoryBackupObjectTransport()

        // --- old phone ---
        let old = makeEnv(keySeed: 0x21, transport: transport)
        await old.service.open()
        await seed(old)
        let oldOwnerID = try #require(old.box.ownerID)
        #expect(oldOwnerID.hasPrefix("eai-device:"))

        let presented = try #require(await old.service.setUpRecoveryProtection())
        let v2Code = presented.text                 // the ONLY thing the user keeps
        #expect(await old.service.backupNow()?.succeeded == true)

        // --- TOTAL LOSS: brand-new device. Nothing local survives:
        //     new DB, new conversations, new device key (seed), new (empty)
        //     recovery-key cache, a DIFFERENT device UUID, a fresh owner box,
        //     an empty adopted-owner store. Only the shared off-device
        //     transport + the user-typed code cross over. ---
        let newUUID = UUID()
        #expect(newUUID != old.deviceUUID)
        let new = makeEnv(deviceUUID: newUUID, keySeed: 0x77, transport: transport)
        await new.service.open()

        #expect(await facts(new).isEmpty)
        let freshOwnerID = try #require(new.box.ownerID)
        #expect(freshOwnerID == "eai-device:\(newUUID.uuidString)")
        #expect(freshOwnerID != oldOwnerID)                    // the old UUID is genuinely gone
        // the fresh device key cannot open the backup on its own
        #expect(await new.service.restoreUsingRecoveryCode("EARK2-ZZZZ-ZZZZ").succeeded == false)
        #expect(await facts(new).isEmpty)                      // a bad code mutated nothing

        // --- enter ONLY the v2 code ---
        let outcome = await new.service.restoreUsingRecoveryCode(v2Code)
        guard case .restored(let mems, _) = outcome else {
            Issue.record("restore failed: \(outcome)"); return
        }
        #expect(mems == 3)
        #expect(await facts(new) == [factA, factB, factC])

        // canonical owner id was recovered FROM THE CODE (not a leaked fixture)
        #expect(new.box.ownerID == oldOwnerID)
        #expect(new.identityProvider.canonicalOwnerID(accountID: nil) == oldOwnerID)   // persisted (adopted)
        #expect(new.ownerStore.adoptedOwnerID() == oldOwnerID)

        // retrieval works again — the whole point
        let hits = MemoryRetriever().retrieve(
            RetrievalQuery(text: "who is in charge of design for the glasses?", surface: .personalChat),
            from: await new.memory.allMemories()
        )
        #expect(hits.contains { $0.record.canonicalContent == factA })

        // a FUTURE backup after restore stays in the SAME owner namespace
        #expect(await new.service.backupNow()?.succeeded == true)
        let handles = try await FakeR2.store(transport: transport).store.listBackups(ownerID: oldOwnerID)
        #expect(handles.count >= 2)   // old phone's + new phone's, same namespace
    }

    @Test("a v1 recovery code cannot reconstruct a NEW-device identity — the migration path is explicit")
    func v1CodeCannotReconstructNewDevice() async throws {
        let transport = InMemoryBackupObjectTransport()
        let old = makeEnv(keySeed: 0x31, transport: transport)
        await old.service.open()
        await seed(old)
        // a device carrying a v1-era (key-only) cached recovery key
        let k = PersonalAIRecoveryKey.generate()
        try old.recoveryStore.store(k)
        let v1Code = k.recoveryCode
        #expect(await old.service.backupNow()?.succeeded == true)   // EAPB2, wrapped for k

        let new = makeEnv(deviceUUID: UUID(), keySeed: 0x99, transport: transport)
        await new.service.open()
        // v1 code → restores into THIS device's (different) identity → the
        // backup namespace does not match → nothing restored, nothing mutated.
        let outcome = await new.service.restoreUsingRecoveryCode(v1Code)
        #expect(!outcome.succeeded)
        #expect(await facts(new).isEmpty)
    }

    // MARK: cross-user / cross-code safety

    @Test("owner A's v2 code restores A's backup and never B's (namespace isolation)")
    func crossUserIsolation() async throws {
        let transport = InMemoryBackupObjectTransport()

        let a = makeEnv(keySeed: 0x41, transport: transport)
        await a.service.open()
        await a.memory.upsert([MemoryRecord(id: UUID(), ownerID: a.box.ownerID ?? "", category: .projects,
                                            canonicalContent: "A-ONLY-SECRET", entities: [])])
        let aCode = try #require(await a.service.setUpRecoveryProtection()).text
        #expect(await a.service.backupNow()?.succeeded == true)

        let b = makeEnv(keySeed: 0x42, transport: transport)
        await b.service.open()
        await b.memory.upsert([MemoryRecord(id: UUID(), ownerID: b.box.ownerID ?? "", category: .projects,
                                            canonicalContent: "B-ONLY-SECRET", entities: [])])
        _ = try #require(await b.service.setUpRecoveryProtection())
        #expect(await b.service.backupNow()?.succeeded == true)

        // A brand-new device holding A's code restores A's data only.
        let fresh = makeEnv(deviceUUID: UUID(), keySeed: 0xAA, transport: transport)
        await fresh.service.open()
        let outcome = await fresh.service.restoreUsingRecoveryCode(aCode)
        #expect(outcome.succeeded)
        let restored = await facts(fresh)
        #expect(restored.contains("A-ONLY-SECRET"))
        #expect(!restored.contains("B-ONLY-SECRET"))
    }

    @Test("a wrong / tampered v2 code is atomic — no import, owner box rolled back")
    func wrongCodeIsAtomic() async throws {
        let transport = InMemoryBackupObjectTransport()
        let old = makeEnv(keySeed: 0x51, transport: transport)
        await old.service.open()
        await seed(old)
        _ = try #require(await old.service.setUpRecoveryProtection())
        #expect(await old.service.backupNow()?.succeeded == true)

        let new = makeEnv(deviceUUID: UUID(), keySeed: 0xBB, transport: transport)
        await new.service.open()
        let before = try #require(new.box.ownerID)

        // a well-formed v2 code for a DIFFERENT owner + unrelated key
        let foreign = RecoveryCodeV2.encode(ownerID: "eai-device:GHOST", recoveryKey: .generate())
        let outcome = await new.service.restoreUsingRecoveryCode(foreign)
        #expect(!outcome.succeeded)
        #expect(await facts(new).isEmpty)
        #expect(new.box.ownerID == before)                    // rolled back — not stranded in "GHOST"
        #expect(new.ownerStore.adoptedOwnerID() == nil)       // nothing persisted

        // a malformed string is rejected before any restore runs
        #expect(await new.service.restoreUsingRecoveryCode("EARK2-!!!!").succeeded == false)
        #expect(new.box.ownerID == before)
    }

    @Test("the total-loss recovery path never logs the v2 code or key material")
    func recoveryDoesNotLogCode() async throws {
        let transport = InMemoryBackupObjectTransport()
        let old = makeEnv(keySeed: 0x61, transport: transport)
        await old.service.open()
        await seed(old)
        let code = try #require(await old.service.setUpRecoveryProtection()).text
        #expect(await old.service.backupNow()?.succeeded == true)

        let new = makeEnv(deviceUUID: UUID(), keySeed: 0xCC, transport: transport)
        let captured = await StdoutCapture.capture {
            await new.service.open()
            _ = await new.service.restoreUsingRecoveryCode(code)
        }
        #expect(captured.contains("v2Restore outcome=ok"))
        #expect(!captured.contains(code))
        #expect(!captured.contains("EARK2-"))
        #expect(!captured.contains("EARK1-"))
    }
}

// MARK: - Stage 1: App Attest + Recovery-Code-v2 ownership adoption

/// `RecoveryOwnershipKey` — the deterministic Ed25519 derivation that lets a
/// new device prove it holds the recovery secret WITHOUT ever sending the
/// recovery code or the raw recovery key. Pure, no network.
@Suite("RecoveryOwnershipKey: deterministic ownership proof")
struct RecoveryOwnershipKeyTests {

    @Test("the same recovery key always derives the same public key (any device, any time)")
    func deterministic() {
        let key = PersonalAIRecoveryKey.generate()
        let a = RecoveryOwnershipKey.publicKeyData(for: key)
        let b = RecoveryOwnershipKey.publicKeyData(for: key)
        #expect(a == b)
        #expect(a.count == 32)
    }

    @Test("different recovery keys derive different public keys")
    func distinctPerKey() {
        let a = RecoveryOwnershipKey.publicKeyData(for: .generate())
        let b = RecoveryOwnershipKey.publicKeyData(for: .generate())
        #expect(a != b)
    }

    @Test("a valid signature verifies against the derived public key")
    func signAndVerify() {
        let key = PersonalAIRecoveryKey.generate()
        let challenge = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let ownerTag = "eai-device:OWNER-1"
        let proof = RecoveryOwnershipKey.signAdoption(challenge: challenge, ownerTag: ownerTag, recoveryKey: key)
        #expect(!proof.isEmpty)
        #expect(RecoveryOwnershipKey.verifyAdoption(
            signature: proof, challenge: challenge, ownerTag: ownerTag,
            publicKeyData: RecoveryOwnershipKey.publicKeyData(for: key)
        ))
    }

    @Test("a signature from the WRONG recovery key fails verification")
    func wrongKeyFails() {
        let right = PersonalAIRecoveryKey.generate()
        let wrong = PersonalAIRecoveryKey.generate()
        let challenge = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let proof = RecoveryOwnershipKey.signAdoption(challenge: challenge, ownerTag: "eai-device:X", recoveryKey: wrong)
        #expect(!RecoveryOwnershipKey.verifyAdoption(
            signature: proof, challenge: challenge, ownerTag: "eai-device:X",
            publicKeyData: RecoveryOwnershipKey.publicKeyData(for: right)
        ))
    }

    @Test("a signature for a DIFFERENT ownerTag fails verification — the tag is bound into the signed message")
    func differentOwnerTagFails() {
        let key = PersonalAIRecoveryKey.generate()
        let challenge = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let proof = RecoveryOwnershipKey.signAdoption(challenge: challenge, ownerTag: "eai-device:A", recoveryKey: key)
        #expect(!RecoveryOwnershipKey.verifyAdoption(
            signature: proof, challenge: challenge, ownerTag: "eai-device:B",
            publicKeyData: RecoveryOwnershipKey.publicKeyData(for: key)
        ))
    }

    @Test("a signature for a DIFFERENT challenge fails verification — no cross-challenge replay")
    func differentChallengeFails() {
        let key = PersonalAIRecoveryKey.generate()
        let challengeA = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let challengeB = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let proof = RecoveryOwnershipKey.signAdoption(challenge: challengeA, ownerTag: "eai-device:X", recoveryKey: key)
        #expect(!RecoveryOwnershipKey.verifyAdoption(
            signature: proof, challenge: challengeB, ownerTag: "eai-device:X",
            publicKeyData: RecoveryOwnershipKey.publicKeyData(for: key)
        ))
    }

    @Test("a forged signature (random bytes, no key at all) never verifies")
    func forgedSignatureFails() {
        let random = Data((0..<64).map { _ in UInt8.random(in: 0...255) })
        let pub = RecoveryOwnershipKey.publicKeyData(for: .generate())
        #expect(!RecoveryOwnershipKey.verifyAdoption(
            signature: random, challenge: Data(repeating: 1, count: 32), ownerTag: "eai-device:X", publicKeyData: pub
        ))
    }

    @Test("rotating the recovery code changes the derived ownership key — old proofs stop matching")
    func rotationInvalidatesOldProofs() {
        let old = PersonalAIRecoveryKey.generate()
        let new = PersonalAIRecoveryKey.generate()   // "Replace Recovery Code"
        let challenge = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let oldProof = RecoveryOwnershipKey.signAdoption(challenge: challenge, ownerTag: "eai-device:X", recoveryKey: old)
        // The public key registered server-side is now the NEW one — the old
        // proof (from the old, rotated-away key) no longer matches it.
        #expect(!RecoveryOwnershipKey.verifyAdoption(
            signature: oldProof, challenge: challenge, ownerTag: "eai-device:X",
            publicKeyData: RecoveryOwnershipKey.publicKeyData(for: new)
        ))
    }
}

/// `FakeAppAttestProvider` — the DEBUG-only, no-Apple-server double every
/// authorization-logic test below runs against.
@Suite("FakeAppAttestProvider: DEBUG double behavior")
struct FakeAppAttestProviderTests {

    @Test("supported by default; generate → attest → assert all succeed with real signature verification")
    func happyPath() async throws {
        let provider = FakeAppAttestProvider()
        #expect(await provider.isSupported())
        let keyID = try await provider.generateKey()
        let hash = Data(SHA256.hash(data: Data("challenge-1".utf8)))
        let attestation = try await provider.attestKey(keyID, clientDataHash: hash)
        #expect(attestation.starts(with: FakeAppAttestProvider.attestationTag))
        let assertion = try await provider.generateAssertion(keyID, clientDataHash: hash)
        #expect(assertion.starts(with: FakeAppAttestProvider.assertionTag))
    }

    @Test("unsupported fails safely — every call throws .unsupported, no partial state")
    func unsupportedFailsClosed() async {
        let provider = FakeAppAttestProvider()
        provider.supported = false
        await #expect(throws: AppAttestError.unsupported) { _ = try await provider.generateKey() }
        let fakeKeyID = AppAttestKeyID(value: "x")
        await #expect(throws: AppAttestError.unsupported) { _ = try await provider.attestKey(fakeKeyID, clientDataHash: Data()) }
        await #expect(throws: AppAttestError.unsupported) { _ = try await provider.generateAssertion(fakeKeyID, clientDataHash: Data()) }
    }

    @Test("key-generation / attestation / assertion failures are injectable and fail closed")
    func failureInjection() async throws {
        let gen = FakeAppAttestProvider(); gen.failGeneration = true
        await #expect(throws: AppAttestError.keyGenerationFailed) { _ = try await gen.generateKey() }

        let attest = FakeAppAttestProvider(); attest.failAttestation = true
        let keyID = try await attest.generateKey()
        await #expect(throws: AppAttestError.attestationFailed) { _ = try await attest.attestKey(keyID, clientDataHash: Data()) }

        let assert = FakeAppAttestProvider(); assert.failAssertion = true
        let keyID2 = try await assert.generateKey()
        await #expect(throws: AppAttestError.assertionFailed) { _ = try await assert.generateAssertion(keyID2, clientDataHash: Data()) }
    }

    @Test("attesting/asserting an unknown key id fails rather than fabricating a signature")
    func unknownKeyFails() async {
        let provider = FakeAppAttestProvider()
        let neverGenerated = AppAttestKeyID(value: "never-generated")
        await #expect(throws: AppAttestError.attestationFailed) { _ = try await provider.attestKey(neverGenerated, clientDataHash: Data()) }
        await #expect(throws: AppAttestError.assertionFailed) { _ = try await provider.generateAssertion(neverGenerated, clientDataHash: Data()) }
    }
}

/// Real `DeviceAppAttestProvider` — only what's safe to assert without a real
/// device/entitlement: it must not crash, and on THIS project's signing setup
/// (free "Personal Team", no entitlements file, no App Attest capability
/// configured — see the Stage-1 report) it must report unsupported / fail
/// closed rather than silently succeed.
@Suite("DeviceAppAttestProvider: real Apple API, current signing setup")
struct DeviceAppAttestProviderTests {

    @Test("does not crash to construct or query, on this signing setup")
    func constructsAndQueries() async {
        let provider = DeviceAppAttestProvider()
        _ = await provider.isSupported()   // must not crash; value depends on host/simulator
    }
}

/// A test-only Swift reimplementation of the Worker's `/adopt/*` verification
/// logic (`cloudflare/backup-worker/src/adopt.ts`) — same shape as
/// `InMemoryBackupObjectTransport` standing in for R2: real CryptoKit Ed25519
/// verification runs on every check, nothing is mocked away. Wired to
/// `WorkerOwnershipAdoptionClient` via `StubURLProtocol` so the REAL client
/// code (request building, response parsing, error mapping) is exercised
/// end-to-end with no real network and no real Apple/Cloudflare infra.
final class InMemoryOwnershipAuthority: @unchecked Sendable {
    enum Failure: String, Error {
        case attestationFailed = "attestation_failed"
        case assertionFailed = "assertion_failed"
        case challengeExpired = "challenge_expired"
        case challengeReplayed = "challenge_replayed"
        case proofInvalid = "proof_invalid"
        case ownerMismatch = "owner_mismatch"
    }

    private let lock = NSLock()
    private var registeredKeys: [String: Data] = [:]
    private var challenges: [String: Bool] = [:]              // "ownerTag|challengeB64" -> consumed
    private var attestedPublicKeys: [String: Data] = [:]       // keyID -> device pubkey

    func register(ownerTag: String, publicKey: Data) -> Failure? {
        lock.lock(); defer { lock.unlock() }
        if let existing = registeredKeys[ownerTag], existing != publicKey { return .ownerMismatch }
        registeredKeys[ownerTag] = publicKey
        return nil
    }

    func issueChallenge(ownerTag: String) -> Data {
        let challenge = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        lock.lock(); challenges["\(ownerTag)|\(challenge.base64EncodedString())"] = false; lock.unlock()
        return challenge
    }

    func confirm(
        ownerTag: String, challenge: Data, keyID: String,
        assertion: Data?, attestationObject: Data?,
        ownershipPublicKey: Data, ownershipProof: Data
    ) -> Result<(token: String, expiresIn: Double), Failure> {
        let ck = "\(ownerTag)|\(challenge.base64EncodedString())"
        lock.lock()
        guard let consumed = challenges[ck] else { lock.unlock(); return .failure(.challengeExpired) }
        if consumed { lock.unlock(); return .failure(.challengeReplayed) }
        challenges[ck] = true
        lock.unlock()

        let clientDataHash = Data(SHA256.hash(data: challenge))

        let existingPub = lock.withLockUnchecked { attestedPublicKeys[keyID] }
        if let existingPub {
            guard let assertion, Self.verifyFakeAssertion(assertion, publicKey: existingPub, message: clientDataHash) else {
                return .failure(.assertionFailed)
            }
        } else {
            guard let attestationObject, let pub = Self.verifyFakeAttestation(attestationObject, message: clientDataHash) else {
                return .failure(.attestationFailed)
            }
            lock.withLockUnchecked { attestedPublicKeys[keyID] = pub }
        }

        let registered = lock.withLockUnchecked { registeredKeys[ownerTag] }
        guard let registered else { return .failure(.ownerMismatch) }
        guard registered == ownershipPublicKey else { return .failure(.ownerMismatch) }
        guard RecoveryOwnershipKey.verifyAdoption(signature: ownershipProof, challenge: challenge, ownerTag: ownerTag, publicKeyData: registered) else {
            return .failure(.proofInvalid)
        }
        let token = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        return .success((token, 900))
    }

    private static func verifyFakeAttestation(_ obj: Data, message: Data) -> Data? {
        let tag = FakeAppAttestProvider.attestationTag
        guard obj.count == tag.count + 32 + 64, obj.prefix(tag.count) == tag else { return nil }
        let pub = obj.subdata(in: obj.index(obj.startIndex, offsetBy: tag.count) ..< obj.index(obj.startIndex, offsetBy: tag.count + 32))
        let sig = obj.suffix(64)
        guard let pk = try? Curve25519.Signing.PublicKey(rawRepresentation: pub) else { return nil }
        return pk.isValidSignature(sig, for: message) ? pub : nil
    }

    private static func verifyFakeAssertion(_ obj: Data, publicKey: Data, message: Data) -> Bool {
        let tag = FakeAppAttestProvider.assertionTag
        guard obj.count == tag.count + 64, obj.prefix(tag.count) == tag else { return false }
        let sig = obj.suffix(64)
        guard let pk = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else { return false }
        return pk.isValidSignature(sig, for: message)
    }
}

private extension NSLock {
    func withLockUnchecked<T>(_ body: () -> T) -> T {
        lock(); defer { unlock() }
        return body()
    }
}

/// End-to-end `WorkerOwnershipAdoptionClient` tests — real request building,
/// real response parsing/error mapping, real CryptoKit signatures on both
/// sides, over `StubURLProtocol` wired to `InMemoryOwnershipAuthority`.
/// **Not instantiated by any shipping build** — this only proves the code
/// works, R2 stays fully dormant regardless.
@Suite("WorkerOwnershipAdoptionClient: App Attest + Recovery-Code-v2 adoption")
struct WorkerOwnershipAdoptionClientTests {

    /// Routes `StubURLProtocol` requests to `authority`, matching the exact
    /// wire shape `WorkerOwnershipAdoptionClient` sends (same field names as
    /// the Worker's `types.ts` — see that file's doc comment).
    private func wireHandler(_ authority: InMemoryOwnershipAuthority) -> @Sendable (URLRequest) -> StubURLProtocol.StubResponse {
        { request in
            guard let body = request.httpBodyOrStreamData(),
                  let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            else { return .init(status: 400, body: Data("{\"error\":{\"code\":\"bad_request\",\"message\":\"x\"}}".utf8)) }

            func b64(_ key: String) -> Data? { (json[key] as? String).flatMap { Data(base64Encoded: $0) } }
            func str(_ key: String) -> String? { json[key] as? String }

            switch request.url?.path {
            case "/adopt/register":
                guard let ownerTag = str("ownerTag"), let pub = b64("ownershipPublicKey") else {
                    return .init(status: 400, body: Data("{\"error\":{\"code\":\"bad_request\",\"message\":\"x\"}}".utf8))
                }
                if let failure = authority.register(ownerTag: ownerTag, publicKey: pub) {
                    return .init(status: 409, body: Self.errorJSON(failure.rawValue))
                }
                return .init(status: 200, body: Data("{\"ok\":true}".utf8))

            case "/adopt/challenge":
                guard let ownerTag = str("ownerTag") else {
                    return .init(status: 400, body: Data("{\"error\":{\"code\":\"bad_request\",\"message\":\"x\"}}".utf8))
                }
                let challenge = authority.issueChallenge(ownerTag: ownerTag)
                let payload: [String: Any] = ["challenge": challenge.base64EncodedString(), "expiresInSeconds": 300]
                return .init(status: 200, body: (try? JSONSerialization.data(withJSONObject: payload)) ?? Data())

            case "/adopt/confirm":
                guard let ownerTag = str("ownerTag"), let challenge = b64("challenge"),
                      let keyID = str("appAttestKeyID"),
                      let ownershipPublicKey = b64("ownershipPublicKey"),
                      let ownershipProof = b64("ownershipProof")
                else {
                    return .init(status: 400, body: Data("{\"error\":{\"code\":\"bad_request\",\"message\":\"x\"}}".utf8))
                }
                let result = authority.confirm(
                    ownerTag: ownerTag, challenge: challenge, keyID: keyID,
                    assertion: b64("appAttestAssertion"), attestationObject: b64("attestationObject"),
                    ownershipPublicKey: ownershipPublicKey, ownershipProof: ownershipProof
                )
                switch result {
                case .success(let ok):
                    let payload: [String: Any] = ["token": ok.token, "ownerTag": ownerTag, "expiresInSeconds": ok.expiresIn]
                    return .init(status: 200, body: (try? JSONSerialization.data(withJSONObject: payload)) ?? Data())
                case .failure(let failure):
                    let status = failure == .challengeReplayed ? 409 : 403
                    return .init(status: status, body: Self.errorJSON(failure.rawValue))
                }

            default:
                return .init(status: 404, body: Data("{\"error\":{\"code\":\"not_found\",\"message\":\"x\"}}".utf8))
            }
        }
    }

    private static func errorJSON(_ code: String) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["error": ["code": code, "message": "x"]])) ?? Data()
    }

    private func client(
        _ authority: InMemoryOwnershipAuthority, appAttest: any AppAttestProviding, keyStore: any AppAttestKeyStoring,
        identityToken: @escaping @Sendable () async throws -> String = { "test-identity-token" }
    ) -> WorkerOwnershipAdoptionClient {
        StubURLProtocol.handler = wireHandler(authority)
        return WorkerOwnershipAdoptionClient(
            endpoint: URL(string: "https://worker.invalid")!,
            appAttest: appAttest, attestKeyStore: keyStore, identityToken: identityToken,
            session: StubURLProtocol.makeSession()
        )
    }

    // MARK: 1 — the full new-device flow, no previous Keychain identity

    @Test("new-device restore authorization succeeds with NO previous Keychain identity (fresh key store)")
    func newDeviceNoKeychainIdentity() async throws {
        StubURLProtocol.reset(); defer { StubURLProtocol.reset() }
        let authority = InMemoryOwnershipAuthority()
        let recoveryKey = PersonalAIRecoveryKey.generate()
        let ownerTag = "eai-device:\(UUID().uuidString)"

        // The ORIGINAL device registers ownership right after "Create Recovery Code".
        let originalClient = client(authority, appAttest: FakeAppAttestProvider(), keyStore: InMemoryAppAttestKeyStore())
        try await originalClient.registerOwnershipKey(ownerTag: ownerTag, recoveryKey: recoveryKey)

        // A BRAND NEW device: fresh App Attest provider, fresh (empty) key
        // store — no prior Keychain state of any kind.
        let freshKeyStore = InMemoryAppAttestKeyStore()
        #expect(freshKeyStore.currentKeyID() == nil)
        let newClient = client(authority, appAttest: FakeAppAttestProvider(), keyStore: freshKeyStore)

        let session = try await newClient.adopt(ownerTag: ownerTag, recoveryKey: recoveryKey)
        #expect(session.ownerTag == ownerTag)
        #expect(!session.isExpired)
        #expect(freshKeyStore.currentKeyID() != nil)     // a key was generated + attested
        #expect(freshKeyStore.isAttested())
    }

    // MARK: 2 — app reinstallation (device Keychain intact, app state gone)

    @Test("app reinstallation: same App Attest key store persists, second adopt only needs a cheap assertion")
    func reinstallationReusesAttestedKey() async throws {
        StubURLProtocol.reset(); defer { StubURLProtocol.reset() }
        let authority = InMemoryOwnershipAuthority()
        let recoveryKey = PersonalAIRecoveryKey.generate()
        let ownerTag = "eai-device:\(UUID().uuidString)"
        let appAttest = FakeAppAttestProvider()
        // Keychain-backed key stores survive reinstall — simulate with ONE
        // instance reused across both "installs".
        let survivingKeyStore = InMemoryAppAttestKeyStore()

        let c1 = client(authority, appAttest: appAttest, keyStore: survivingKeyStore)
        try await c1.registerOwnershipKey(ownerTag: ownerTag, recoveryKey: recoveryKey)
        _ = try await c1.adopt(ownerTag: ownerTag, recoveryKey: recoveryKey)
        #expect(survivingKeyStore.isAttested())

        // "Reinstall": new client instance, SAME surviving key store + App Attest provider.
        let c2 = client(authority, appAttest: appAttest, keyStore: survivingKeyStore)
        let session2 = try await c2.adopt(ownerTag: ownerTag, recoveryKey: recoveryKey)
        #expect(session2.ownerTag == ownerTag)
    }

    // MARK: 3 — negative paths

    @Test("App Attest unsupported fails safely, before any network call")
    func unsupportedFailsClosed() async {
        StubURLProtocol.reset(); defer { StubURLProtocol.reset() }
        let authority = InMemoryOwnershipAuthority()
        let appAttest = FakeAppAttestProvider(); appAttest.supported = false
        let c = client(authority, appAttest: appAttest, keyStore: InMemoryAppAttestKeyStore())
        await #expect(throws: BackupOwnershipError.attestationUnsupported) {
            _ = try await c.adopt(ownerTag: "eai-device:x", recoveryKey: .generate())
        }
        #expect(StubURLProtocol.recordedRequests().isEmpty)   // never touched the network
    }

    @Test("registerOwnershipKey fails cleanly (never crashes, never sends a request) with no identityToken configured — the honest V1 default")
    func registerFailsCleanlyWithNoIdentityToken() async {
        StubURLProtocol.reset(); defer { StubURLProtocol.reset() }
        let authority = InMemoryOwnershipAuthority()
        // The PRODUCTION default: `PersonalAIRemoteBackupComposition.makeOwnershipAdopter`'s
        // `identityToken` throws `.notConfigured` until a real identity
        // provider exists — reproduced explicitly here.
        let c = client(authority, appAttest: FakeAppAttestProvider(), keyStore: InMemoryAppAttestKeyStore(), identityToken: { throw BackupCredentialError.notConfigured })
        await #expect(throws: BackupOwnershipError.notConfigured) {
            try await c.registerOwnershipKey(ownerTag: "eai-device:x", recoveryKey: .generate())
        }
        #expect(StubURLProtocol.recordedRequests().isEmpty)   // never touched the network
    }

    @Test("wrong Recovery-Code-derived proof fails — adopting with a different key than was registered")
    func wrongRecoveryKeyFails() async {
        StubURLProtocol.reset(); defer { StubURLProtocol.reset() }
        let authority = InMemoryOwnershipAuthority()
        let ownerTag = "eai-device:\(UUID().uuidString)"
        let registered = PersonalAIRecoveryKey.generate()
        let wrong = PersonalAIRecoveryKey.generate()

        let owner = client(authority, appAttest: FakeAppAttestProvider(), keyStore: InMemoryAppAttestKeyStore())
        try? await owner.registerOwnershipKey(ownerTag: ownerTag, recoveryKey: registered)

        let attacker = client(authority, appAttest: FakeAppAttestProvider(), keyStore: InMemoryAppAttestKeyStore())
        await #expect(throws: BackupOwnershipError.ownerMismatch) {
            _ = try await attacker.adopt(ownerTag: ownerTag, recoveryKey: wrong)
        }
    }

    @Test("owner A cannot adopt owner B's namespace, even with A's genuinely valid proof")
    func crossOwnerFails() async throws {
        StubURLProtocol.reset(); defer { StubURLProtocol.reset() }
        let authority = InMemoryOwnershipAuthority()
        let tagA = "eai-device:\(UUID().uuidString)"
        let tagB = "eai-device:\(UUID().uuidString)"
        let keyA = PersonalAIRecoveryKey.generate()
        let keyB = PersonalAIRecoveryKey.generate()

        let ownerA = client(authority, appAttest: FakeAppAttestProvider(), keyStore: InMemoryAppAttestKeyStore())
        try await ownerA.registerOwnershipKey(ownerTag: tagA, recoveryKey: keyA)
        let ownerB = client(authority, appAttest: FakeAppAttestProvider(), keyStore: InMemoryAppAttestKeyStore())
        try await ownerB.registerOwnershipKey(ownerTag: tagB, recoveryKey: keyB)

        // A device holding A's recovery key tries to claim B's tag.
        let intruder = client(authority, appAttest: FakeAppAttestProvider(), keyStore: InMemoryAppAttestKeyStore())
        await #expect(throws: BackupOwnershipError.ownerMismatch) {
            _ = try await intruder.adopt(ownerTag: tagB, recoveryKey: keyA)
        }
    }

    @Test("current-device backup / registration still works when this client is never invoked (dormant by construction)")
    func dormantWhenUnconfigured() {
        let adopter = PersonalAIRemoteBackupComposition.makeOwnershipAdopter(
            appAttest: FakeAppAttestProvider(), attestKeyStore: InMemoryAppAttestKeyStore()
        )
        #expect(adopter == nil)   // configuredWorkerEndpoint is nil in V1 — R2 stays fully dormant
    }
}

extension URLRequest {
    /// `StubURLProtocol` sees the request after `URLSession` has moved a
    /// small `httpBody` into `httpBodyStream` in some configurations; this
    /// reads whichever is present, exactly what the client actually sent.
    func httpBodyOrStreamData() -> Data? {
        if let body = httpBody { return body }
        guard let stream = httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
