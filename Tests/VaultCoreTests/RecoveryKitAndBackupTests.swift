import CryptoKit
import Darwin
import Foundation
import Testing
@testable import VaultCore

private func fastRecoveryKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

private func makeTempDirectory(prefix: String = "vk-r9-s3-") throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appending(path: "\(prefix)\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite struct RecoveryKitTests {
    @Test func roundTripsAllZeroAllFFAndRandomKeys() throws {
        let vaultID = UUID()
        let testKeys: [Data] = [
            Data(repeating: 0x00, count: 32),
            Data(repeating: 0xFF, count: 32),
            SymmetricKey(size: .bits256).rawData,
            SymmetricKey(size: .bits256).rawData,
        ]

        for key in testKeys {
            let material = try RecoveryKit.makeMaterial(vaultKey: key, vaultID: vaultID)

            // Format assertions
            #expect(material.vaultID == vaultID)
            #expect(material.mnemonicWords.count == 27)
            #expect(material.recoveryCode.hasPrefix("VK1-"))
            let codeGroups = material.recoveryCode.dropFirst(4).split(separator: "-")
            #expect(codeGroups.count == 11)
            #expect(codeGroups.allSatisfy { $0.count == 5 })

            // Fingerprint format: AAAA-BBBB-CCCC-DDDD (domain-separated)
            let fpGroups = material.keyFingerprint.split(separator: "-")
            #expect(fpGroups.count == 4)
            #expect(fpGroups.allSatisfy { $0.count == 4 })
            let rawSHA = SHA256.hash(data: key).prefix(8).map { String(format: "%02X", $0) }.joined()
            #expect(material.keyFingerprint.replacingOccurrences(of: "-", with: "") != rawSHA)

            // Round-trip VK1 Base32 code
            let decodedCode = try RecoveryKit.decodeCode(material.recoveryCode, expectedVaultID: vaultID)
            #expect(decodedCode == key)

            // Round-trip 27-word mnemonic
            let decodedMnemonic = try RecoveryKit.decodeMnemonic(material.mnemonicText, expectedVaultID: vaultID)
            #expect(decodedMnemonic == key)

            // Round-trip QR payload
            let qrDecoded = try RecoveryKit.decodeQRPayload(material.qrPayload)
            #expect(qrDecoded.vaultID == vaultID)
            #expect(qrDecoded.vaultKey == key)

            // Unified auto-detection
            #expect(try RecoveryKit.decodeRecoveryInput(material.recoveryCode, expectedVaultID: vaultID) == key)
            #expect(try RecoveryKit.decodeRecoveryInput(material.mnemonicText, expectedVaultID: vaultID) == key)
            #expect(try RecoveryKit.decodeRecoveryInput(material.qrPayload, expectedVaultID: vaultID) == key)
        }
    }

    @Test func mnemonicPreservesHyphenatedYoYoDistinctFromYoyo() throws {
        let wordList = PasswordGenerator.wordList
        let yoYoIndex = try #require(wordList.firstIndex(of: "yo-yo"))
        let yoyoIndex = try #require(wordList.firstIndex(of: "yoyo"))
        #expect(yoYoIndex != yoyoIndex)

        // Construct a 34-byte integer < 2^272 whose base-1296 digits place "yo-yo" at slot 1 and "yoyo" at slot 2.
        // Slot 0 = 0 ensures value < 1296^26 < 2^272. Changing the 2-byte vault-bound checksum at the end only
        // alters the bottom 2 base-1296 digits (slots 25 and 26), leaving slots 1 and 2 intact.
        var digits = [Int](repeating: 0, count: 27)
        digits[1] = yoYoIndex
        digits[2] = yoyoIndex
        digits[5] = 42
        digits[10] = 777

        var payload34 = [UInt8](repeating: 0, count: 34)
        for digit in digits {
            var carry = UInt32(digit)
            for i in stride(from: payload34.count - 1, through: 0, by: -1) {
                let acc = UInt32(payload34[i]) * 1296 + carry
                payload34[i] = UInt8(acc & 0xFF)
                carry = acc >> 8
            }
            #expect(carry == 0)
        }

        let key = Data(payload34[0..<32])
        let vaultID = UUID()
        let encodedWords = try RecoveryKit.encodeMnemonic(vaultKey: key, vaultID: vaultID)
        #expect(encodedWords.count == 27)
        #expect(encodedWords[1] == "yo-yo")
        #expect(encodedWords[2] == "yoyo")

        // Round-trip plain whitespace
        let plainText = encodedWords.joined(separator: " ")
        #expect(try RecoveryKit.decodeMnemonic(plainText, expectedVaultID: vaultID) == key)

        // Round-trip numbered multi-line list with mixed markers and trailing punctuation
        let numbered = encodedWords.enumerated().map { idx, word in
            switch idx % 3 {
            case 0: return "\(idx + 1). \(word)"
            case 1: return "\(String(format: "%02d", idx + 1)))\(word),"
            default: return "\(idx + 1): \(word);"
            }
        }.joined(separator: "\n")
        #expect(try RecoveryKit.decodeMnemonic(numbered, expectedVaultID: vaultID) == key)

        // Swapping "yo-yo" with "yoyo" must NOT silently normalize hyphens — must fail checksum!
        var swapped = encodedWords
        swapped[1] = "yoyo"
        #expect(throws: RecoveryKitError.checksumMismatch) {
            try RecoveryKit.decodeMnemonic(swapped.joined(separator: " "), expectedVaultID: vaultID)
        }
    }

    @Test func strictBase32RejectsWrongLengthInvalidCharsAndNonZeroPaddingBits() throws {
        let vaultID = UUID()
        let key = SymmetricKey(size: .bits256).rawData
        let validCode = try RecoveryKit.encodeCode(vaultKey: key, vaultID: vaultID)
        let rawSymbols = Array(validCode.dropFirst(4).replacingOccurrences(of: "-", with: ""))
        #expect(rawSymbols.count == 55)

        // 54 symbols (too short)
        let shortCode = "VK1-" + String(rawSymbols.dropLast())
        #expect(throws: RecoveryKitError.invalidFormat) {
            try RecoveryKit.decodeCode(shortCode, expectedVaultID: vaultID)
        }

        // 56 symbols (too long)
        let longCode = "VK1-" + String(rawSymbols) + "A"
        #expect(throws: RecoveryKitError.invalidFormat) {
            try RecoveryKit.decodeCode(longCode, expectedVaultID: vaultID)
        }

        // Missing prefix
        #expect(throws: RecoveryKitError.invalidFormat) {
            try RecoveryKit.decodeCode(String(rawSymbols), expectedVaultID: vaultID)
        }

        // Padding '=' or invalid Base32 digits ('0', '1', '8', '9')
        for badChar in ["=", "0", "1", "8", "9"] {
            var mutated = rawSymbols
            mutated[0] = Character(badChar)
            #expect(throws: RecoveryKitError.invalidFormat) {
                try RecoveryKit.decodeCode("VK1-" + String(mutated), expectedVaultID: vaultID)
            }
        }

        // Non-zero trailing 3 padding bits in the 55th symbol MUST be rejected with .invalidFormat
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        let lastIndex = try #require(alphabet.firstIndex(of: rawSymbols[54]))
        #expect((lastIndex & 0x07) == 0)

        for padBits in [1, 2, 3, 4, 5, 6, 7] {
            var mutated = rawSymbols
            mutated[54] = alphabet[lastIndex | padBits]
            #expect(throws: RecoveryKitError.invalidFormat) {
                try RecoveryKit.decodeCode("VK1-" + String(mutated), expectedVaultID: vaultID)
            }
        }
    }

    @Test func mnemonicRejectsOverflowWrongCountUnknownWordTypoAndWrongVault() throws {
        let vaultID = UUID()
        let otherVaultID = UUID()
        let key = SymmetricKey(size: .bits256).rawData
        let words = try RecoveryKit.encodeMnemonic(vaultKey: key, vaultID: vaultID)

        // Overflow: 27x "zoom" (1296^27 - 1 >= 2^272)
        let maxOverflow = Array(repeating: "zoom", count: 27).joined(separator: " ")
        #expect(throws: RecoveryKitError.invalidFormat) {
            try RecoveryKit.decodeMnemonic(maxOverflow, expectedVaultID: vaultID)
        }

        // Exact boundary overflow: 2^272 in base-1296 (one more than 34 bytes of 0xFF)
        var twoTo272 = [UInt8](repeating: 0, count: 35)
        twoTo272[0] = 1
        var exactOverflowWords = [String](repeating: "", count: 27)
        for slot in stride(from: 26, through: 0, by: -1) {
            var rem: UInt32 = 0
            for i in 0..<twoTo272.count {
                let acc = (rem << 8) | UInt32(twoTo272[i])
                twoTo272[i] = UInt8(acc / 1296)
                rem = acc % 1296
            }
            exactOverflowWords[slot] = PasswordGenerator.wordList[Int(rem)]
        }
        #expect(throws: RecoveryKitError.invalidFormat) {
            try RecoveryKit.decodeMnemonic(exactOverflowWords.joined(separator: " "), expectedVaultID: vaultID)
        }

        // Wrong word count (26 and 28)
        #expect(throws: RecoveryKitError.invalidFormat) {
            try RecoveryKit.decodeMnemonic(words.dropLast().joined(separator: " "), expectedVaultID: vaultID)
        }
        #expect(throws: RecoveryKitError.invalidFormat) {
            try RecoveryKit.decodeMnemonic((words + ["acid"]).joined(separator: " "), expectedVaultID: vaultID)
        }

        // Unknown word
        var withUnknown = words
        withUnknown[13] = "notawordxyz"
        #expect(throws: RecoveryKitError.unknownWord("notawordxyz")) {
            try RecoveryKit.decodeMnemonic(withUnknown.joined(separator: " "), expectedVaultID: vaultID)
        }

        // Single-word typo
        var withTypo = words
        withTypo[10] = (withTypo[10] == "acid") ? "acorn" : "acid"
        #expect(throws: RecoveryKitError.checksumMismatch) {
            try RecoveryKit.decodeMnemonic(withTypo.joined(separator: " "), expectedVaultID: vaultID)
        }

        // Wrong vault ID
        #expect(throws: RecoveryKitError.checksumMismatch) {
            try RecoveryKit.decodeMnemonic(words.joined(separator: " "), expectedVaultID: otherVaultID)
        }
        let qr = try RecoveryKit.encodeQRPayload(vaultKey: key, vaultID: vaultID)
        #expect(throws: RecoveryKitError.vaultMismatch) {
            try RecoveryKit.decodeRecoveryInput(qr, expectedVaultID: otherVaultID)
        }
    }

    @Test func verifyAndRecoverVaultEndToEnd() throws {
        let vault = try UnlockedVault.create(password: "old-master-pass", kdf: fastRecoveryKDF())
        let c1 = vault.add(CredentialDraft(title: "Mail", username: "alice@example.com", password: "mail-secret"))
        let c2 = vault.add(CredentialDraft(title: "Git", username: "alice", password: "git-secret"))
        let serialized = try vault.serialized()

        let material = try RecoveryKit.makeMaterial(for: vault)

        // Dry-run verification succeeds for all 3 formats
        for input in [material.recoveryCode, material.mnemonicText, material.qrPayload] {
            let report = try RecoveryKit.verify(input: input, vaultData: serialized, expectedVaultID: vault.vaultID)
            #expect(report.vaultID == vault.vaultID)
            #expect(report.keyFingerprint == material.keyFingerprint)
            #expect(report.credentialCount == 2)
        }

        // Mismatched expected vault ID fails
        #expect(throws: RecoveryKitError.vaultMismatch) {
            try RecoveryKit.verify(input: material.recoveryCode, vaultData: serialized, expectedVaultID: UUID())
        }

        // Empty new password is rejected
        #expect(throws: RecoveryKitError.emptyPassword) {
            try RecoveryKit.recoverVault(from: serialized, recoveryInput: material.mnemonicText,
                                         newPassword: "", kdf: fastRecoveryKDF())
        }

        // Full recovery with new password preserves all credentials and invalidates old password
        let recovered = try RecoveryKit.recoverVault(
            from: serialized,
            recoveryInput: material.mnemonicText,
            newPassword: "brand-new-password",
            kdf: fastRecoveryKDF()
        )
        #expect(recovered.vaultID == vault.vaultID)
        #expect(recovered[c1.id]?.password.value == "mail-secret")
        #expect(recovered[c2.id]?.password.value == "git-secret")

        let reserialized = try recovered.serialized()
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(reserialized, password: "old-master-pass")
        }
        let reopened = try UnlockedVault.open(reserialized, password: "brand-new-password")
        #expect(reopened.credentials.count == 2)
        #expect(reopened[c1.id]?.password.value == "mail-secret")
    }
}

@Suite struct BackupRelayTests {
    @Test func atomicWritePermissionsVerifyAndRetentionPrune() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let vault = try UnlockedVault.create(password: "backup-pass", kdf: fastRecoveryKDF())
        vault.add(CredentialDraft(title: "Bank", username: "bob", password: "vault-secret"))
        let vaultData = try vault.serialized()

        // Invalid retention limits rejected
        #expect(throws: BackupRelayError.invalidRetentionLimit(0)) {
            try BackupRelay.relaySnapshot(vaultData: vaultData, to: dir, keepLast: 0)
        }
        #expect(throws: BackupRelayError.invalidRetentionLimit(101)) {
            try BackupRelay.relaySnapshot(vaultData: vaultData, to: dir, keepLast: 101)
        }

        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        var infos: [BackupRelay.SnapshotInfo] = []
        for i in 0..<5 {
            let info = try BackupRelay.relaySnapshot(
                vaultData: vaultData,
                to: dir,
                keepLast: 3,
                now: baseDate.addingTimeInterval(Double(i * 10))
            )
            infos.append(info)

            // Verify 0600 mode bits on every written snapshot
            var st = stat()
            #expect(lstat(info.url.path(percentEncoded: false), &st) == 0)
            #expect((st.st_mode & 0o777) == 0o600)
            #expect((st.st_mode & S_IFMT) == S_IFREG)
        }

        // Only the 3 newest snapshots remain
        let remaining = try BackupRelay.listSnapshots(in: dir)
        #expect(remaining.count == 3)
        #expect(remaining.map(\.fileName) == [infos[4].fileName, infos[3].fileName, infos[2].fileName])

        // Latest snapshot verifies and decrypts cleanly
        let verified = try BackupRelay.verifySnapshot(at: infos[4].url)
        #expect(verified.info.vaultID == vault.vaultID)
        #expect(verified.vaultData == vaultData)
        let reopened = try UnlockedVault.open(verified.vaultData, password: "backup-pass")
        #expect(reopened.credentials.count == 1)
    }

    @Test func detectsCorruptedSnapshots() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let vault = try UnlockedVault.create(password: "pass", kdf: fastRecoveryKDF())
        let vaultData = try vault.serialized()
        let info = try BackupRelay.relaySnapshot(vaultData: vaultData, to: dir, keepLast: 5)

        // Corrupt checksum in envelope
        var env = try JSONDecoder().decode(BackupSnapshotEnvelope.self, from: Data(contentsOf: info.url))
        let corruptedURL = dir.appending(path: "vaultkeep-20250101-000001-0001.vkbackup")
        env.sha256Hex = String(repeating: "0", count: 64)
        try JSONEncoder().encode(env).write(to: corruptedURL)
        #expect(throws: BackupRelayError.checksumMismatch) {
            try BackupRelay.verifySnapshot(at: corruptedURL)
        }

        // Corrupt vaultID in envelope
        var wrongIDEnv = try JSONDecoder().decode(BackupSnapshotEnvelope.self, from: Data(contentsOf: info.url))
        wrongIDEnv.vaultID = UUID()
        let wrongIDURL = dir.appending(path: "vaultkeep-20250101-000002-0002.vkbackup")
        try JSONEncoder().encode(wrongIDEnv).write(to: wrongIDURL)
        #expect(throws: BackupRelayError.vaultIDMismatch) {
            try BackupRelay.verifySnapshot(at: wrongIDURL)
        }

        // Unsupported version
        var futureEnv = try JSONDecoder().decode(BackupSnapshotEnvelope.self, from: Data(contentsOf: info.url))
        futureEnv.version = 99
        let futureURL = dir.appending(path: "vaultkeep-20250101-000003-0003.vkbackup")
        try JSONEncoder().encode(futureEnv).write(to: futureURL)
        #expect(throws: BackupRelayError.unsupportedVersion(99)) {
            try BackupRelay.verifySnapshot(at: futureURL)
        }

        // Audit reports 1 valid + 3 invalid
        let audit = try BackupRelay.auditSnapshots(in: dir)
        #expect(audit.count == 4)
        #expect(audit.filter(\.isValid).count == 1)
        #expect(audit.filter { !$0.isValid }.count == 3)
    }

    @Test func rejectsSymlinkDestinationAndSymlinkSnapshot() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let realDir = root.appending(path: "real-dest", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)

        let symlinkDir = root.appending(path: "link-dest", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: realDir)

        let vaultData = try UnlockedVault.create(password: "pw", kdf: fastRecoveryKDF()).serialized()

        // Both URL with trailing slash (directoryHint: .isDirectory) and without trailing slash MUST reject symlink
        let symlinkDirNoSlash = URL(fileURLWithPath: symlinkDir.path(percentEncoded: false), isDirectory: false)
        for url in [symlinkDir, symlinkDirNoSlash] {
            do {
                _ = try BackupRelay.relaySnapshot(vaultData: vaultData, to: url)
                Issue.record("Expected symlinkRejected for \(url.path(percentEncoded: false))")
            } catch BackupRelayError.symlinkRejected {
                // Expected
            }
        }

        // Valid snapshot inside realDir, plus a symlink pointing to it
        let realSnapshot = try BackupRelay.relaySnapshot(vaultData: vaultData, to: realDir)
        let symlinkFile = realDir.appending(path: "vaultkeep-20250101-000000-ffff.vkbackup")
        try FileManager.default.createSymbolicLink(at: symlinkFile, withDestinationURL: realSnapshot.url)

        do {
            _ = try BackupRelay.verifySnapshot(at: symlinkFile)
            Issue.record("Expected symlinkRejected for symlink snapshot")
        } catch BackupRelayError.symlinkRejected {
            // Expected
        }

        do {
            _ = try BackupRelay.extractVaultData(from: symlinkFile)
            Issue.record("Expected symlinkRejected on extractVaultData")
        } catch BackupRelayError.symlinkRejected {
            // Expected
        }

        let audit = try BackupRelay.auditSnapshots(in: realDir)
        let linkAudit = try #require(audit.first { $0.fileName == symlinkFile.lastPathComponent })
        #expect(!linkAudit.isValid)
    }

    @Test func rejectsOversizedArchiveWithoutAllocating() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let hugeURL = dir.appending(path: "huge.vkbackup")
        let fd = open(hugeURL.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        #expect(fd >= 0)
        // Sparse file > 64 MiB (uses negligible actual disk blocks)
        #expect(ftruncate(fd, off_t(BackupRelay.maxArchiveBytes + 1)) == 0)
        #expect(close(fd) == 0)

        #expect(throws: BackupRelayError.archiveTooLarge(limitBytes: BackupRelay.maxArchiveBytes)) {
            try BackupRelay.verifySnapshot(at: hugeURL)
        }
        #expect(throws: BackupRelayError.archiveTooLarge(limitBytes: BackupRelay.maxArchiveBytes)) {
            try BackupRelay.extractVaultData(from: hugeURL)
        }
    }

    @Test func rapidConsecutiveWritesAreCollisionSafe() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let vaultData = try UnlockedVault.create(password: "pw", kdf: fastRecoveryKDF()).serialized()
        let fixedTimestamp = Date(timeIntervalSince1970: 1_750_000_123.456)

        var fileNames = Set<String>()
        for _ in 0..<6 {
            let info = try BackupRelay.relaySnapshot(vaultData: vaultData, to: dir, keepLast: 10, now: fixedTimestamp)
            fileNames.insert(info.fileName)
        }
        #expect(fileNames.count == 6)

        let listed = try BackupRelay.listSnapshots(in: dir)
        #expect(listed.count == 6)
    }

    @Test func extractVaultDataSupportsEnvelopeAndRawVaultkeep() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let vault = try UnlockedVault.create(password: "pw", kdf: fastRecoveryKDF())
        let vaultData = try vault.serialized()

        // Envelope (.vkbackup)
        let snapshot = try BackupRelay.relaySnapshot(vaultData: vaultData, to: dir)
        let fromEnvelope = try BackupRelay.extractVaultData(from: snapshot.url)
        #expect(fromEnvelope.isEnvelope)
        #expect(fromEnvelope.vaultID == vault.vaultID)
        #expect(fromEnvelope.vaultData == vaultData)

        // Raw (.vaultkeep)
        let rawURL = dir.appending(path: "vault.vaultkeep")
        try vaultData.write(to: rawURL)
        let fromRaw = try BackupRelay.extractVaultData(from: rawURL)
        #expect(!fromRaw.isEnvelope)
        #expect(fromRaw.vaultID == vault.vaultID)
        #expect(fromRaw.vaultData == vaultData)
    }

    @Test func remoteUploadCommandEscapingAndInjectionDefense() throws {
        let localWithSpacesAndQuote = URL(fileURLWithPath: "/Users/alice/My Backups/bob's vault.vkbackup")
        let targetWithQuote = "alice@backup.example.com:/srv/o'connor/backups/"

        let rsyncCmd = try BackupRelay.remoteUploadCommand(
            kind: .rsync,
            localFile: localWithSpacesAndQuote,
            remoteTarget: targetWithQuote
        )
        #expect(rsyncCmd == "rsync -avz -- '/Users/alice/My Backups/bob'\\''s vault.vkbackup' 'alice@backup.example.com:/srv/o'\\''connor/backups/'")

        let sftpCmd = try BackupRelay.remoteUploadCommand(
            kind: .sftp,
            localFile: localWithSpacesAndQuote,
            remoteTarget: targetWithQuote
        )
        #expect(sftpCmd.hasPrefix("sftp -- 'alice@backup.example.com:/srv/o'\\''connor/backups/' <<< "))
        #expect(sftpCmd.contains("put \"/Users/alice/My Backups/bob'\\''s vault.vkbackup\""))

        // Double quotes & backslashes in local path escaped inside sftp put command
        let localWithQuoteAndSlash = URL(fileURLWithPath: "/tmp/a\"b\\c.vkbackup")
        let sftpEscaped = try BackupRelay.remoteUploadCommand(
            kind: .sftp,
            localFile: localWithQuoteAndSlash,
            remoteTarget: "user@host:/backups/"
        )
        #expect(sftpEscaped == "sftp -- 'user@host:/backups/' <<< 'put \"/tmp/a\\\"b\\\\c.vkbackup\"'")

        // Reject empty / whitespace remote target
        for badTarget in ["", "   ", "\t"] {
            do {
                _ = try BackupRelay.remoteUploadCommand(kind: .rsync, localFile: localWithSpacesAndQuote, remoteTarget: badTarget)
                Issue.record("Expected invalidUploadArgument for empty target")
            } catch BackupRelayError.invalidUploadArgument {
                // Expected
            }
        }

        // Reject leading '-' option injection
        for optionTarget in ["-oProxyCommand=id", " -v", "--delete"] {
            for kind in BackupRelay.UploadTool.allCases {
                do {
                    _ = try BackupRelay.remoteUploadCommand(kind: kind, localFile: localWithSpacesAndQuote, remoteTarget: optionTarget)
                    Issue.record("Expected invalidUploadArgument for \(optionTarget)")
                } catch BackupRelayError.invalidUploadArgument {
                    // Expected
                }
            }
        }

        // Reject control chars in target or local path
        for badTarget in ["user@host:/dir\nrm -rf /", "user@host:/dir\r", "user@host:/dir\u{00}", "user@host:/dir\u{7F}"] {
            do {
                _ = try BackupRelay.remoteUploadCommand(kind: .sftp, localFile: localWithSpacesAndQuote, remoteTarget: badTarget)
                Issue.record("Expected invalidUploadArgument for control char target")
            } catch BackupRelayError.invalidUploadArgument {
                // Expected
            }
        }
        let badLocal = URL(fileURLWithPath: "/tmp/evil\n.vkbackup")
        do {
            _ = try BackupRelay.remoteUploadCommand(kind: .rsync, localFile: badLocal, remoteTarget: "user@host:/dir")
            Issue.record("Expected invalidUploadArgument for control char local path")
        } catch BackupRelayError.invalidUploadArgument {
            // Expected
        }
    }
}
