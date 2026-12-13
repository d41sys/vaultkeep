import CryptoKit
import Darwin
import Foundation
import Testing
@testable import VaultCore

private func fastKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

private func withTempDir<T>(_ body: (URL) throws -> T) throws -> T {
    let dir = FileManager.default.temporaryDirectory
        .appending(path: "vaultkeep-keyfile-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    return try body(dir)
}

@Suite struct KeyFileTests {

    // MARK: Structured & Arbitrary Key File Parsing

    @Test func structuredKeyFileGeneratesAndParsesRoundTrip() throws {
        let (secret, fileData) = KeyFileSecret.generateStructuredKeyFile()
        let text = try #require(String(data: fileData, encoding: .utf8))
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count == 3)
        #expect(lines[0] == "VAULTKEEP-KEYFILE-V1")
        #expect(lines[1].count == 64)
        #expect(lines[2].isEmpty)

        let parsed = try KeyFileSecret.parse(fileData)
        #expect(parsed == secret)
        #expect(parsed.fingerprint == secret.fingerprint)
        #expect(parsed.fingerprint.count == 64)
        #expect(parsed.shortFingerprint.count == 19) // XXXX-XXXX-XXXX-XXXX

        // Descriptions must redact secret material.
        #expect(secret.description == "KeyFileSecret(<redacted>)")
        #expect(secret.debugDescription == "KeyFileSecret(<redacted>)")
        #expect(!secret.description.contains(String(lines[1])))
        #expect(!secret.debugDescription.contains(String(lines[1])))

        // Accepts CRLF and missing trailing newline as well.
        let crlf = Data("VAULTKEEP-KEYFILE-V1\r\n\(lines[1])\r\n".utf8)
        #expect(try KeyFileSecret.parse(crlf) == secret)
        let noTrailingNewline = Data("VAULTKEEP-KEYFILE-V1\n\(lines[1])".utf8)
        #expect(try KeyFileSecret.parse(noTrailingNewline) == secret)
        let upperHex = Data("VAULTKEEP-KEYFILE-V1\n\(lines[1].uppercased())\n".utf8)
        #expect(try KeyFileSecret.parse(upperHex) == secret)
    }

    @Test func truncatedOrMalformedStructuredKeyFileThrowsInvalidStructuredKeyFile() throws {
        // Gate A/B catch: truncated `.vkkey` (< 32 bytes) MUST throw `.invalidStructuredKeyFile`, NOT `.fileTooSmall`.
        #expect(throws: KeyFileError.invalidStructuredKeyFile) {
            try KeyFileSecret.parse(Data("VAULTKEEP-KEYFILE-V1".utf8))
        }
        #expect(throws: KeyFileError.invalidStructuredKeyFile) {
            try KeyFileSecret.parse(Data("VAULTKEEP-KEYFILE-V1\nabcd\n".utf8))
        }
        // Wrong length (63 hex chars)
        #expect(throws: KeyFileError.invalidStructuredKeyFile) {
            try KeyFileSecret.parse(Data(("VAULTKEEP-KEYFILE-V1\n" + String(repeating: "a", count: 63) + "\n").utf8))
        }
        // Non-hex character
        #expect(throws: KeyFileError.invalidStructuredKeyFile) {
            try KeyFileSecret.parse(Data(("VAULTKEEP-KEYFILE-V1\n" + String(repeating: "a", count: 63) + "g\n").utf8))
        }
        // Missing newline after header
        #expect(throws: KeyFileError.invalidStructuredKeyFile) {
            try KeyFileSecret.parse(Data(("VAULTKEEP-KEYFILE-V1" + String(repeating: "a", count: 64) + "\n").utf8))
        }
        // Trailing junk after valid hex
        #expect(throws: KeyFileError.invalidStructuredKeyFile) {
            try KeyFileSecret.parse(Data(("VAULTKEEP-KEYFILE-V1\n" + String(repeating: "a", count: 64) + "\nextra\n").utf8))
        }
        // Extra trailing blank line
        #expect(throws: KeyFileError.invalidStructuredKeyFile) {
            try KeyFileSecret.parse(Data(("VAULTKEEP-KEYFILE-V1\n" + String(repeating: "a", count: 64) + "\n\n").utf8))
        }
        // Stray carriage return without LF
        #expect(throws: KeyFileError.invalidStructuredKeyFile) {
            try KeyFileSecret.parse(Data(("VAULTKEEP-KEYFILE-V1\r" + String(repeating: "a", count: 64) + "\n").utf8))
        }
    }

    @Test func arbitraryLocalFileSizeBoundsAndSHA256Hashing() throws {
        // Empty and < 32 B rejected.
        #expect(throws: KeyFileError.fileTooSmall) {
            try KeyFileSecret.parse(Data())
        }
        #expect(throws: KeyFileError.fileTooSmall) {
            try KeyFileSecret.parse(Data(repeating: 0x42, count: 31))
        }

        // Exactly 32 B accepted and hashed via SHA-256.
        let minPayload = Data((0..<32).map { UInt8($0) })
        let minSecret = try KeyFileSecret.parse(minPayload)
        let expectedHash = Data(SHA256.hash(data: minPayload))
        #expect(minSecret == KeyFileSecret(rawBytes: expectedHash))

        // Exactly 1 MiB accepted.
        let maxPayload = Data(repeating: 0x7A, count: KeyFileSecret.maxBytes)
        let maxSecret = try KeyFileSecret.parse(maxPayload)
        #expect(maxSecret == KeyFileSecret(rawBytes: Data(SHA256.hash(data: maxPayload))))

        // > 1 MiB rejected.
        let oversized = Data(repeating: 0x7A, count: KeyFileSecret.maxBytes + 1)
        #expect(throws: KeyFileError.fileTooLarge) {
            try KeyFileSecret.parse(oversized)
        }
    }

    @Test func atomicWriteEnforces0600AndLoadRefusesSymlinksAndOversizedFiles() throws {
        try withTempDir { dir in
            let (secret, fileData) = KeyFileSecret.generateStructuredKeyFile()
            let keyURL = dir.appending(path: "vault.vkkey")

            try KeyFileSecret.writeStructured(fileData, to: keyURL)

            var st = stat()
            #expect(stat(keyURL.path(percentEncoded: false), &st) == 0)
            #expect((st.st_mode & 0o777) == 0o600)

            let loaded = try KeyFileSecret.load(from: keyURL)
            #expect(loaded == secret)

            // Reject non-structured data in writeStructured.
            let badURL = dir.appending(path: "bad.vkkey")
            #expect(throws: KeyFileError.invalidStructuredKeyFile) {
                try KeyFileSecret.writeStructured(Data(repeating: 0x55, count: 64), to: badURL)
            }
            #expect(!FileManager.default.fileExists(atPath: badURL.path(percentEncoded: false)))

            // Symlink rejected by O_NOFOLLOW.
            let linkURL = dir.appending(path: "link.vkkey")
            try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: keyURL)
            #expect(throws: KeyFileError.unreadableFile) {
                try KeyFileSecret.load(from: linkURL)
            }

            // Directory rejected (not S_IFREG).
            #expect(throws: KeyFileError.unreadableFile) {
                try KeyFileSecret.load(from: dir)
            }

            // Oversized file on disk rejected.
            let bigURL = dir.appending(path: "big.bin")
            try Data(repeating: 0x11, count: KeyFileSecret.maxBytes + 1).write(to: bigURL)
            #expect(throws: KeyFileError.fileTooLarge) {
                try KeyFileSecret.load(from: bigURL)
            }

            // Missing file rejected.
            #expect(throws: KeyFileError.unreadableFile) {
                try KeyFileSecret.load(from: dir.appending(path: "missing.vkkey"))
            }
        }
    }

    // MARK: v1 Backward Compatibility & Key-File Crypto

    @Test func passwordOnlyVaultKeepsBitForBitV1EncodingAndHMAC() throws {
        let vault = try UnlockedVault.create(password: "v1-password", kdf: fastKDF())
        let data = try vault.serialized()

        #expect(!vault.requiresKeyFile)
        #expect(try UnlockedVault.requiresKeyFile(in: data) == false)
        #expect(vault.passwordKey.value.keyFileRequired == nil)

        // Password-only JSON omits `keyFileRequired` completely.
        let wrappedJSON = try JSONEncoder.canonical.encode(vault.passwordKey.value)
        let wrappedText = try #require(String(data: wrappedJSON, encoding: .utf8))
        #expect(!wrappedText.contains("keyFileRequired"))

        // Verify exact legacy 4-field canonical HMAC message matches.
        struct LegacyAuthenticated: Codable {
            var vaultID: UUID
            var kdf: KDFParams
            var sealed: Data
            var stamp: Stamp
        }
        let legacyMessage = try JSONEncoder.canonical.encode(
            LegacyAuthenticated(
                vaultID: vault.vaultID,
                kdf: vault.passwordKey.value.kdf,
                sealed: vault.passwordKey.value.sealed,
                stamp: vault.passwordKey.stamp
            )
        )
        let authKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: vault.vaultKeyData),
            info: Data("vaultkeep.password-key-auth.v1".utf8),
            outputByteCount: 32
        )
        #expect(HMAC<SHA256>.isValidAuthenticationCode(
            vault.passwordKey.value.tag,
            authenticating: legacyMessage,
            using: authKey
        ))

        // Verify exact v1 AAD decrypts the sealed vault key.
        let kek = try vault.passwordKey.value.kdf.deriveKey(password: "v1-password")
        let box = try AES.GCM.SealedBox(combined: vault.passwordKey.value.sealed)
        let plain = try AES.GCM.open(box, using: kek, authenticating: Data("vaultkeep.vault-key.v1".utf8))
        #expect(plain == vault.vaultKeyData)

        // Providing an unexpected key file to a password-only vault is rejected.
        let (unusedKeyFile, _) = KeyFileSecret.generateStructuredKeyFile()
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(data, password: "v1-password", keyFile: unusedKeyFile)
        }
    }

    @Test func keyFileVaultRoundTripAndErrorHandling() throws {
        let (keyFile, _) = KeyFileSecret.generateStructuredKeyFile()
        let (wrongKeyFile, _) = KeyFileSecret.generateStructuredKeyFile()

        let vault = try UnlockedVault.create(password: "master-pass", keyFile: keyFile, kdf: fastKDF())
        let item = vault.add(CredentialDraft(title: "Bank", username: "alice", password: "s3cret-value"))
        let data = try vault.serialized()

        #expect(vault.requiresKeyFile)
        #expect(vault.passwordKey.value.keyFileRequired == true)
        #expect(try UnlockedVault.requiresKeyFile(in: data) == true)

        // Opens with both password and key file.
        let reopened = try UnlockedVault.open(data, password: "master-pass", keyFile: keyFile)
        #expect(reopened[item.id] == item)
        #expect(reopened.requiresKeyFile)

        // Biometric path (raw vault key) still opens cleanly.
        let bioReopened = try UnlockedVault.open(data, vaultKey: vault.vaultKeyData)
        #expect(bioReopened[item.id] == item)

        // Missing key file throws `.keyFileRequired` (with clear LocalizedError description).
        #expect(throws: KeyFileError.keyFileRequired) {
            try UnlockedVault.open(data, password: "master-pass")
        }
        #expect(KeyFileError.keyFileRequired.errorDescription?.isEmpty == false)

        // Wrong key file or wrong password throws `.wrongPasswordOrCorrupted`.
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(data, password: "master-pass", keyFile: wrongKeyFile)
        }
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(data, password: "wrong-pass", keyFile: keyFile)
        }
    }

    @Test func tamperingOrStrippingKeyFileRequiredIsRejectedByAEADAndHMAC() throws {
        let (keyFile, _) = KeyFileSecret.generateStructuredKeyFile()
        let vault = try UnlockedVault.create(password: "pw", keyFile: keyFile, kdf: fastKDF())
        let rawData = try vault.serialized()
        let original = try JSONDecoder().decode(VaultFile.self, from: rawData)

        // Attack 1: Strip `keyFileRequired` (true -> nil) to try downgrading to password-only.
        var stripped = original
        stripped.passwordKey.value.keyFileRequired = nil
        let strippedData = try JSONEncoder.canonical.encode(stripped)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(strippedData, password: "pw")
        }
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(strippedData, password: "pw", keyFile: keyFile)
        }
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(strippedData, vaultKey: vault.vaultKeyData)
        }

        // Attack 2: Forge `keyFileRequired = false`.
        var forgedFalse = original
        forgedFalse.passwordKey.value.keyFileRequired = false
        let forgedFalseData = try JSONEncoder.canonical.encode(forgedFalse)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.requiresKeyFile(in: forgedFalseData)
        }
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(forgedFalseData, password: "pw")
        }
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(forgedFalseData, vaultKey: vault.vaultKeyData)
        }

        // Attack 3: Flip `keyFileRequired` nil -> true on a password-only vault.
        let pwdOnly = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        var upgraded = try JSONDecoder().decode(VaultFile.self, from: pwdOnly.serialized())
        upgraded.passwordKey.value.keyFileRequired = true
        let upgradedData = try JSONEncoder.canonical.encode(upgraded)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(upgradedData, vaultKey: pwdOnly.vaultKeyData)
        }
    }

    @Test func kdfEnforcesLowerBounds() throws {
        let validSalt = randomBytes(16)
        // parallelism == 0
        #expect(throws: VaultError.unsupportedKDF) {
            try KDFParams(memoryKiB: 8192, iterations: 1, parallelism: 0, salt: validSalt).deriveKey(password: "pw")
        }
        // iterations == 0
        #expect(throws: VaultError.unsupportedKDF) {
            try KDFParams(memoryKiB: 8192, iterations: 0, parallelism: 1, salt: validSalt).deriveKey(password: "pw")
        }
        // memoryKiB < 8 * parallelism
        #expect(throws: VaultError.unsupportedKDF) {
            try KDFParams(memoryKiB: 15, iterations: 1, parallelism: 2, salt: validSalt).deriveKey(password: "pw")
        }
        // salt.count < 8
        #expect(throws: VaultError.unsupportedKDF) {
            try KDFParams(memoryKiB: 8192, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 7))
                .deriveKey(password: "pw")
        }
    }

    // MARK: Snapshot Rotation & Sync Propagation

    @Test func preparePasswordKeyUpdateAddsRotatesRemovesAndSyncsKeyFile() throws {
        let (kf1, _) = KeyFileSecret.generateStructuredKeyFile()
        let (kf2, _) = KeyFileSecret.generateStructuredKeyFile()

        let vaultA = try UnlockedVault.create(password: "pw1", kdf: fastKDF())
        let vaultB = UnlockedVault.join(vaultA.identity)
        vaultA.add(CredentialDraft(title: "Mail", username: "bob", password: "secret"))
        #expect(!vaultA.requiresKeyFile)
        #expect(!vaultB.requiresKeyFile)

        // 1. Add key file via off-actor snapshot + prepare + mergePasswordKey.
        var snap1 = vaultA.keyFileUpdateSnapshot()
        defer { snap1.zeroize() }
        // Wrong current password rejected.
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.preparePasswordKeyUpdate(
                snapshot: snap1,
                currentPassword: "wrong",
                currentKeyFile: nil,
                newPassword: "pw1",
                newKeyFile: kf1,
                kdf: fastKDF()
            )
        }
        let prepared1 = try UnlockedVault.preparePasswordKeyUpdate(
            snapshot: snap1,
            currentPassword: "pw1",
            currentKeyFile: nil,
            newPassword: "pw1",
            newKeyFile: kf1,
            kdf: fastKDF()
        )
        #expect(vaultA.mergePasswordKey(prepared1))
        #expect(vaultA.requiresKeyFile)

        let data1 = try vaultA.serialized()
        #expect(throws: KeyFileError.keyFileRequired) {
            try UnlockedVault.open(data1, password: "pw1")
        }
        #expect(try UnlockedVault.open(data1, password: "pw1", keyFile: kf1).credentials.count == 1)

        // Sync to peer B via mergePasswordKey + absorb.
        #expect(vaultB.mergePasswordKey(vaultA.passwordKey))
        #expect(vaultB.requiresKeyFile)
        let dataB = try vaultB.serialized()
        #expect(try UnlockedVault.requiresKeyFile(in: dataB))
        #expect(throws: KeyFileError.keyFileRequired) {
            try UnlockedVault.open(dataB, password: "pw1")
        }

        // 2. Rotate kf1 -> kf2 (and password pw1 -> pw2).
        var snap2 = vaultA.keyFileUpdateSnapshot()
        defer { snap2.zeroize() }
        // Missing current key file rejected with `.keyFileRequired`.
        #expect(throws: KeyFileError.keyFileRequired) {
            try UnlockedVault.preparePasswordKeyUpdate(
                snapshot: snap2,
                currentPassword: "pw1",
                currentKeyFile: nil,
                newPassword: "pw2",
                newKeyFile: kf2,
                kdf: fastKDF()
            )
        }
        // Wrong current key file rejected.
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.preparePasswordKeyUpdate(
                snapshot: snap2,
                currentPassword: "pw1",
                currentKeyFile: kf2,
                newPassword: "pw2",
                newKeyFile: kf2,
                kdf: fastKDF()
            )
        }
        let prepared2 = try UnlockedVault.preparePasswordKeyUpdate(
            snapshot: snap2,
            currentPassword: "pw1",
            currentKeyFile: kf1,
            newPassword: "pw2",
            newKeyFile: kf2,
            kdf: fastKDF()
        )
        #expect(vaultA.mergePasswordKey(prepared2))
        let data2 = try vaultA.serialized()
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(data2, password: "pw1", keyFile: kf1)
        }
        #expect(try UnlockedVault.open(data2, password: "pw2", keyFile: kf2).credentials.count == 1)

        // Peer B absorbs serialized data2 even when no records changed.
        try vaultB.absorb(data2)
        #expect(vaultB.requiresKeyFile)
        #expect(try UnlockedVault.open(try vaultB.serialized(), password: "pw2", keyFile: kf2).credentials.count == 1)

        // 3. Remove key file (kf2 -> nil) returning to password-only v1 format.
        var snap3 = vaultA.keyFileUpdateSnapshot()
        defer { snap3.zeroize() }
        let prepared3 = try UnlockedVault.preparePasswordKeyUpdate(
            snapshot: snap3,
            currentPassword: "pw2",
            currentKeyFile: kf2,
            newPassword: "pw2",
            newKeyFile: nil,
            kdf: fastKDF()
        )
        #expect(vaultA.mergePasswordKey(prepared3))
        #expect(!vaultA.requiresKeyFile)
        #expect(vaultA.passwordKey.value.keyFileRequired == nil)
        let data3 = try vaultA.serialized()
        #expect(try UnlockedVault.requiresKeyFile(in: data3) == false)
        #expect(try UnlockedVault.open(data3, password: "pw2").credentials.count == 1)
    }

    @Test func changePasswordSupportsAddingAndRemovingKeyFile() throws {
        let (kf, _) = KeyFileSecret.generateStructuredKeyFile()
        let vault = try UnlockedVault.create(password: "old", kdf: fastKDF())
        try vault.changePassword(to: "new", keyFile: kf, kdf: fastKDF())
        #expect(vault.requiresKeyFile)
        let withKF = try vault.serialized()
        #expect(throws: KeyFileError.keyFileRequired) {
            try UnlockedVault.open(withKF, password: "new")
        }
        _ = try UnlockedVault.open(withKF, password: "new", keyFile: kf)

        try vault.changePassword(to: "plain", keyFile: nil, kdf: fastKDF())
        #expect(!vault.requiresKeyFile)
        _ = try UnlockedVault.open(try vault.serialized(), password: "plain")
    }
}
