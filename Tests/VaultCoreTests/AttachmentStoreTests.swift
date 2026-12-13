import CryptoKit
import Darwin
import Foundation
import Testing
@testable import VaultCore

private func fastKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

private func makeTempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appending(path: "vaultkeep-att-test-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func filePermissions(at url: URL) throws -> mode_t {
    var st = stat()
    let path = url.path(percentEncoded: false)
    guard lstat(path, &st) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return st.st_mode & 0o777
}

@Suite struct AttachmentStoreTests {
    @Test func roundTripEncryptsDecryptsAndSetsStrictPermissions() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AttachmentStore(vaultDirectory: dir)
        var key = randomBytes(32)
        defer { AttachmentStore.zeroize(&key) }

        let vaultID = UUID()
        let credID = UUID()
        let plaintext = Data("recovery-code-alpha-9876543210\n".utf8)

        let ref = try store.store(plaintext: plaintext,
                                  filename: "recovery-codes.txt",
                                  vaultKeyData: key,
                                  vaultID: vaultID,
                                  credentialID: credID)

        #expect(ref.filename == "recovery-codes.txt")
        #expect(ref.mimeType == "text/plain")
        #expect(ref.byteCount == plaintext.count)
        #expect(ref.sha256Hex == AttachmentStore.sha256Hex(of: plaintext))
        #expect(AttachmentStore.isValidSHA256Hex(ref.sha256Hex))

        // Hardened 0700 directory and 0600 encrypted blob file.
        #expect(try filePermissions(at: store.attachmentsDirectory) == 0o700)
        #expect(try filePermissions(at: store.blobURL(for: ref.id)) == 0o600)

        // Ciphertext on disk must not expose plaintext or filename.
        let rawBlob = try store.readBlob(id: ref.id)
        #expect(rawBlob.count >= AttachmentStore.minimumBlobBytes)
        #expect(rawBlob.range(of: plaintext) == nil)
        #expect(rawBlob.range(of: Data("recovery-codes.txt".utf8)) == nil)

        // Decrypt and verify exact round-trip.
        let decrypted = try store.load(ref: ref, vaultKeyData: key, vaultID: vaultID, credentialID: credID)
        #expect(decrypted == plaintext)

        // Storing identical plaintext twice produces distinct ciphertexts (fresh random salt & nonce).
        let ref2 = try store.store(plaintext: plaintext,
                                   filename: "recovery-codes.txt",
                                   vaultKeyData: key,
                                   vaultID: vaultID,
                                   credentialID: credID)
        let rawBlob2 = try store.readBlob(id: ref2.id)
        #expect(rawBlob != rawBlob2)
    }

    @Test func enforcesSizeAndKeyBounds() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AttachmentStore(vaultDirectory: dir)
        var key = randomBytes(32)
        defer { AttachmentStore.zeroize(&key) }
        let vaultID = UUID()
        let credID = UUID()

        // Empty plaintext rejected.
        #expect(throws: AttachmentError.emptyFile) {
            try AttachmentStore.seal(plaintext: Data(), filename: "empty.txt",
                                     vaultKeyData: key, vaultID: vaultID, credentialID: credID)
        }

        // Exact 512 KiB boundary accepted.
        let maxData = Data(repeating: 0x5A, count: AttachmentStore.maxAttachmentBytes)
        let ref = try store.store(plaintext: maxData, filename: "max.bin",
                                  vaultKeyData: key, vaultID: vaultID, credentialID: credID)
        let loaded = try store.load(ref: ref, vaultKeyData: key, vaultID: vaultID, credentialID: credID)
        #expect(loaded.count == AttachmentStore.maxAttachmentBytes)

        // 512 KiB + 1 rejected by seal AND by readPlaintextFile.
        let oversized = Data(repeating: 0x5A, count: AttachmentStore.maxAttachmentBytes + 1)
        #expect(throws: AttachmentError.fileTooLarge(maxBytes: AttachmentStore.maxAttachmentBytes)) {
            try AttachmentStore.seal(plaintext: oversized, filename: "too-big.bin",
                                     vaultKeyData: key, vaultID: vaultID, credentialID: credID)
        }

        let bigURL = dir.appending(path: "big.bin")
        try oversized.write(to: bigURL)
        #expect(throws: AttachmentError.fileTooLarge(maxBytes: AttachmentStore.maxAttachmentBytes)) {
            try AttachmentStore.readPlaintextFile(at: bigURL)
        }

        // Invalid vault key lengths rejected.
        for badLen in [0, 16, 31, 33] {
            let badKey = Data(repeating: 0xAB, count: badLen)
            #expect(throws: AttachmentError.invalidVaultKey) {
                try AttachmentStore.seal(plaintext: Data("ok".utf8), filename: "a.txt",
                                         vaultKeyData: badKey, vaultID: vaultID, credentialID: credID)
            }
            #expect(throws: AttachmentError.invalidVaultKey) {
                try store.load(ref: ref, vaultKeyData: badKey, vaultID: vaultID, credentialID: credID)
            }
        }
    }

    @Test func rejectsSymlinksAndNonRegularFiles() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let targetURL = dir.appending(path: "real.txt")
        try Data("hello".utf8).write(to: targetURL)
        let symlinkURL = dir.appending(path: "link.txt")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: targetURL)

        #expect(throws: AttachmentError.symlinkRejected) {
            try AttachmentStore.readPlaintextFile(at: symlinkURL)
        }
        #expect(throws: AttachmentError.notRegularFile) {
            try AttachmentStore.readPlaintextFile(at: dir)
        }

        // Symlinked Attachments directory rejected on writeBlob, readBlob, and purgeOrphans.
        let vaultDirWithSymlink = dir.appending(path: "vault-symlink-dir", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: vaultDirWithSymlink, withIntermediateDirectories: true)
        let outsideDir = dir.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: vaultDirWithSymlink.appending(path: AttachmentStore.directoryName),
            withDestinationURL: outsideDir
        )

        let badStore = AttachmentStore(vaultDirectory: vaultDirWithSymlink)
        let key = randomBytes(32)
        let (ref, blob) = try AttachmentStore.seal(plaintext: Data("secret".utf8), filename: "k.txt",
                                                   vaultKeyData: key, vaultID: UUID(), credentialID: UUID())
        #expect(throws: AttachmentError.symlinkRejected) {
            try badStore.writeBlob(blob, id: ref.id)
        }
        #expect(throws: AttachmentError.symlinkRejected) {
            try badStore.readBlob(id: ref.id)
        }
        #expect(throws: AttachmentError.symlinkRejected) {
            try badStore.purgeOrphans(keeping: [])
        }

        // Symlinked .vkblob file rejected on load and writeBlob.
        let cleanVaultDir = dir.appending(path: "vault-symlink-blob", directoryHint: .isDirectory)
        let cleanStore = AttachmentStore(vaultDirectory: cleanVaultDir)
        let vaultID = UUID()
        let credID = UUID()
        let realRef = try cleanStore.store(plaintext: Data("real".utf8), filename: "real.txt",
                                           vaultKeyData: key, vaultID: vaultID, credentialID: credID)
        let decoyID = UUID()
        let decoyBlobURL = cleanStore.blobURL(for: decoyID)
        try FileManager.default.createSymbolicLink(at: decoyBlobURL,
                                                   withDestinationURL: cleanStore.blobURL(for: realRef.id))
        #expect(throws: AttachmentError.symlinkRejected) {
            try cleanStore.readBlob(id: decoyID)
        }
        #expect(throws: AttachmentError.symlinkRejected) {
            try cleanStore.writeBlob(blob, id: decoyID)
        }
    }

    @Test func rejectsCrossVaultCrossCredentialAndTamperedBlobs() throws {
        let vaultKey = randomBytes(32)
        let wrongKey = randomBytes(32)
        let vaultA = UUID()
        let vaultB = UUID()
        let credA = UUID()
        let credB = UUID()
        let plaintext = Data("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA".utf8)

        let (ref, blob) = try AttachmentStore.seal(plaintext: plaintext, filename: "id_ed25519.pub",
                                                   vaultKeyData: vaultKey, vaultID: vaultA, credentialID: credA)

        // Wrong vault key.
        #expect(throws: AttachmentError.authenticationFailed) {
            try AttachmentStore.open(blob: blob, ref: ref, vaultKeyData: wrongKey, vaultID: vaultA, credentialID: credA)
        }

        // Cross-vault replay.
        #expect(throws: AttachmentError.authenticationFailed) {
            try AttachmentStore.open(blob: blob, ref: ref, vaultKeyData: vaultKey, vaultID: vaultB, credentialID: credA)
        }

        // Cross-credential replay.
        #expect(throws: AttachmentError.authenticationFailed) {
            try AttachmentStore.open(blob: blob, ref: ref, vaultKeyData: vaultKey, vaultID: vaultA, credentialID: credB)
        }

        // Tampered attachment ID.
        var wrongIDRef = ref
        wrongIDRef.id = UUID()
        #expect(throws: AttachmentError.authenticationFailed) {
            try AttachmentStore.open(blob: blob, ref: wrongIDRef, vaultKeyData: vaultKey, vaultID: vaultA, credentialID: credA)
        }

        // Tampered SHA-256 hex (valid 64-char hex, wrong digest -> AAD mismatch).
        var wrongHashRef = ref
        wrongHashRef.sha256Hex = AttachmentStore.sha256Hex(of: Data("different".utf8))
        #expect(throws: AttachmentError.authenticationFailed) {
            try AttachmentStore.open(blob: blob, ref: wrongHashRef, vaultKeyData: vaultKey, vaultID: vaultA, credentialID: credA)
        }

        // Invalid SHA-256 format (uppercase / wrong length).
        var uppercaseHashRef = ref
        uppercaseHashRef.sha256Hex = ref.sha256Hex.uppercased()
        #expect(throws: AttachmentError.invalidMetadata) {
            try AttachmentStore.open(blob: blob, ref: uppercaseHashRef, vaultKeyData: vaultKey, vaultID: vaultA, credentialID: credA)
        }

        // Tampered byteCount in metadata (decrypts, then fails integrity check).
        var wrongCountRef = ref
        wrongCountRef.byteCount = ref.byteCount + 1
        #expect(throws: AttachmentError.integrityMismatch) {
            try AttachmentStore.open(blob: blob, ref: wrongCountRef, vaultKeyData: vaultKey, vaultID: vaultA, credentialID: credA)
        }

        // Bit-flipped ciphertext / tag / salt.
        var flipped = blob
        flipped[flipped.count - 1] ^= 0x01
        #expect(throws: AttachmentError.authenticationFailed) {
            try AttachmentStore.open(blob: flipped, ref: ref, vaultKeyData: vaultKey, vaultID: vaultA, credentialID: credA)
        }

        // Bad magic & truncated blob.
        var badMagic = blob
        badMagic[0] ^= 0xFF
        #expect(throws: AttachmentError.invalidBlobFormat) {
            try AttachmentStore.open(blob: badMagic, ref: ref, vaultKeyData: vaultKey, vaultID: vaultA, credentialID: credA)
        }
        #expect(throws: AttachmentError.invalidBlobFormat) {
            try AttachmentStore.open(blob: Data(repeating: 0, count: 20), ref: ref,
                                     vaultKeyData: vaultKey, vaultID: vaultA, credentialID: credA)
        }
    }

    @Test func sanitizesFilenamesSafely() {
        #expect(AttachmentStore.sanitizeFilename("../../etc/passwd") == "passwd")
        #expect(AttachmentStore.sanitizeFilename("C:\\Users\\alice\\..\\secret.pem") == "secret.pem")
        #expect(AttachmentStore.sanitizeFilename("my\u{0000}\u{0007}\u{202E}file:name.txt") == "myfilename.txt")
        #expect(AttachmentStore.sanitizeFilename("...hidden") == "hidden")
        #expect(AttachmentStore.sanitizeFilename(" . .hidden") == "hidden")
        #expect(AttachmentStore.sanitizeFilename(". .. ..") == "attachment")
        #expect(AttachmentStore.sanitizeFilename(". . .") == "attachment")
        #expect(AttachmentStore.sanitizeFilename(".. . ..") == "attachment")
        #expect(AttachmentStore.sanitizeFilename("..") == "attachment")
        #expect(AttachmentStore.sanitizeFilename("   ") == "attachment")

        // Long multibyte filename truncated to <= 255 UTF-8 bytes preserving extension.
        let longName = String(repeating: "🔐", count: 100) + ".pdf"
        let safe = AttachmentStore.sanitizeFilename(longName)
        #expect(safe.utf8.count <= AttachmentStore.maxFilenameUTF8Bytes)
        #expect(safe.hasSuffix(".pdf"))

        // Post-truncation edge case: truncation landing on trailing dots/spaces must never expose edge dots.
        let trailingDotBoundary = String(repeating: "a", count: 253) + " ." + String(repeating: "b", count: 40)
        let safeBoundary = AttachmentStore.sanitizeFilename(trailingDotBoundary)
        #expect(safeBoundary.utf8.count <= AttachmentStore.maxFilenameUTF8Bytes)
        #expect(safeBoundary == String(repeating: "a", count: 253))
        #expect(!safeBoundary.hasPrefix(".") && !safeBoundary.hasSuffix("."))

        let dotsBeforeExt = String(repeating: "a", count: 250) + "....txt"
        let safeDotsBeforeExt = AttachmentStore.sanitizeFilename(dotsBeforeExt)
        #expect(safeDotsBeforeExt.utf8.count <= AttachmentStore.maxFilenameUTF8Bytes)
        #expect(safeDotsBeforeExt == String(repeating: "a", count: 250) + ".txt")
    }

    @Test func purgesOrphansAndDeletesIdempotently() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AttachmentStore(vaultDirectory: dir)
        let key = randomBytes(32)
        let vaultID = UUID()
        let credID = UUID()

        // Nonexistent Attachments/ directory returns 0 orphans cleanly.
        #expect(try store.purgeOrphans(keeping: []) == 0)

        let r1 = try store.store(plaintext: Data("one".utf8), filename: "one.txt",
                                 vaultKeyData: key, vaultID: vaultID, credentialID: credID)
        let r2 = try store.store(plaintext: Data("two".utf8), filename: "two.txt",
                                 vaultKeyData: key, vaultID: vaultID, credentialID: credID)
        let r3 = try store.store(plaintext: Data("three".utf8), filename: "three.txt",
                                 vaultKeyData: key, vaultID: vaultID, credentialID: credID)

        let removed = try store.purgeOrphans(keeping: [r1.id])
        #expect(removed == 2)
        #expect(try store.load(ref: r1, vaultKeyData: key, vaultID: vaultID, credentialID: credID) == Data("one".utf8))
        #expect(throws: AttachmentError.attachmentNotFound(r2.id)) {
            try store.load(ref: r2, vaultKeyData: key, vaultID: vaultID, credentialID: credID)
        }
        #expect(throws: AttachmentError.attachmentNotFound(r3.id)) {
            try store.load(ref: r3, vaultKeyData: key, vaultID: vaultID, credentialID: credID)
        }

        // Deleting an already-absent attachment does not throw.
        try store.delete(attachmentID: r2.id)
        try store.delete(attachmentID: r1.id)
        #expect(throws: AttachmentError.attachmentNotFound(r1.id)) {
            try store.load(ref: r1, vaultKeyData: key, vaultID: vaultID, credentialID: credID)
        }
    }

    @Test func zeroizeClearsBuffer() {
        var secret = Data("top-secret-attachment-bytes".utf8)
        AttachmentStore.zeroize(&secret)
        #expect(secret.isEmpty)

        var bytes: [UInt8] = [1, 2, 3, 4]
        AttachmentStore.zeroize(&bytes)
        #expect(bytes.isEmpty)
    }

    @Test func decodesLegacyV1CredentialWithStampZeroAndMergesCorrectly() throws {
        let id = UUID()
        let node = UUID()
        let legacyJSON = """
        {
          "id": "\(id.uuidString)",
          "title": {"value": "Legacy", "stamp": {"millis": 1000, "counter": 0, "node": "\(node.uuidString)"}},
          "urls": {"value": ["https://example.com"], "stamp": {"millis": 1000, "counter": 0, "node": "\(node.uuidString)"}},
          "username": {"value": "alice", "stamp": {"millis": 1000, "counter": 0, "node": "\(node.uuidString)"}},
          "password": {"value": "pw", "stamp": {"millis": 1000, "counter": 0, "node": "\(node.uuidString)"}},
          "notes": {"value": "", "stamp": {"millis": 1000, "counter": 0, "node": "\(node.uuidString)"}},
          "totpSecret": {"value": "", "stamp": {"millis": 1000, "counter": 0, "node": "\(node.uuidString)"}},
          "customFields": {"value": [], "stamp": {"millis": 1000, "counter": 0, "node": "\(node.uuidString)"}},
          "tags": {"value": [], "stamp": {"millis": 1000, "counter": 0, "node": "\(node.uuidString)"}},
          "favorite": {"value": false, "stamp": {"millis": 1000, "counter": 0, "node": "\(node.uuidString)"}},
          "passwordHistory": [],
          "deleted": {"value": false, "stamp": {"millis": 1000, "counter": 0, "node": "\(node.uuidString)"}}
        }
        """

        let legacy = try JSONDecoder().decode(Credential.self, from: Data(legacyJSON.utf8))
        #expect(legacy.attachments.value.isEmpty)
        #expect(legacy.attachments.stamp == .zero)

        // Real attachment edit beats Stamp.zero regardless of merge direction.
        let ref = AttachmentRef(filename: "backup.txt", mimeType: "text/plain",
                                byteCount: 12, sha256Hex: AttachmentStore.sha256Hex(of: Data("backup-codes".utf8)))
        var edited = legacy
        var draft = CredentialDraft(legacy)
        draft.attachments = [ref]
        let newerStamp = Stamp(millis: 500, counter: 0, node: UUID())
        edited.apply(draft, stamp: newerStamp)

        let ab = legacy.merged(with: edited)
        let ba = edited.merged(with: legacy)
        #expect(ab == ba)
        #expect(ab.attachments.value == [ref])
        #expect(ab.attachments.stamp == newerStamp)
    }

    @Test func draftPreservesAttachmentsTombstoneWipesAndOpenNeverReadsBlobs() throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let ref = AttachmentRef(filename: "key.pem", mimeType: "application/x-pem-file",
                                byteCount: 64, sha256Hex: AttachmentStore.sha256Hex(of: Data(repeating: 0x41, count: 64)))

        let attachmentOnlyDraft = CredentialDraft(title: "Key", attachments: [ref])
        #expect(!attachmentOnlyDraft.isEmpty)
        let created = vault.add(attachmentOnlyDraft)
        #expect(created.attachments.value == [ref])

        // Editing another field via CredentialDraft(credential) preserves attachments.
        var favDraft = CredentialDraft(created)
        favDraft.favorite = true
        try vault.update(created.id, to: favDraft)
        #expect(vault[created.id]?.favorite.value == true)
        #expect(vault[created.id]?.attachments.value == [ref])

        // Reopening vault succeeds without any .vkblob file on disk (AutoFill memory safety).
        let serialized = try vault.serialized()
        let reopened = try UnlockedVault.open(serialized, password: "pw")
        #expect(reopened[created.id]?.attachments.value == [ref])

        // Concurrent deletion wipes attachments in tombstone and after merge.
        let peerA = try UnlockedVault.open(serialized, password: "pw")
        let peerB = try UnlockedVault.open(serialized, password: "pw")
        try peerA.delete(created.id)
        peerB.merge(peerA.changes(since: 0))

        #expect(peerB[created.id] == nil)
        let tombstone = peerB.changes(since: 0).first { $0.id == created.id }
        #expect(tombstone?.deleted.value == true)
        #expect(tombstone?.attachments.value.isEmpty == true)
    }
}
