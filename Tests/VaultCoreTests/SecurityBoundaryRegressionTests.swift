import CryptoKit
import Foundation
import Testing
@testable import VaultCore

/// Minimal Argon2id parameters for fast regression tests (never executes 32 MiB production KDF).
private func tinyKDF() -> KDFParams {
    KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

private func repoRootURL() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

@Suite struct SecurityBoundaryRegressionTests {
    // MARK: - KDF Constants & Upper Bounds

    @Test func standardKDFProfileAndUpperBoundsArePinned() throws {
        let standardA = KDFParams.standard()
        let standardB = KDFParams.standard()

        #expect(standardA.memoryKiB == 32 * 1024)
        #expect(standardA.iterations == 4)
        #expect(standardA.parallelism == 4)
        #expect(standardA.salt.count == 16)
        #expect(standardA.salt != standardB.salt)

        #expect(KDFParams.maxMemoryKiB == 1024 * 1024)
        #expect(KDFParams.maxIterations == 64)
        #expect(KDFParams.maxParallelism == 16)
        #expect(KDFParams.maxSaltBytes == 64)

        let overMemory = KDFParams(memoryKiB: KDFParams.maxMemoryKiB + 1, iterations: 1, parallelism: 1, salt: randomBytes(16))
        let overIterations = KDFParams(memoryKiB: 8, iterations: KDFParams.maxIterations + 1, parallelism: 1, salt: randomBytes(16))
        let overParallelism = KDFParams(memoryKiB: 8, iterations: 1, parallelism: KDFParams.maxParallelism + 1, salt: randomBytes(16))
        let overSalt = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 0xAB, count: KDFParams.maxSaltBytes + 1))

        #expect(throws: VaultError.unsupportedKDF) { try overMemory.deriveKey(password: "pw") }
        #expect(throws: VaultError.unsupportedKDF) { try overIterations.deriveKey(password: "pw") }
        #expect(throws: VaultError.unsupportedKDF) { try overParallelism.deriveKey(password: "pw") }
        #expect(throws: VaultError.unsupportedKDF) { try overSalt.deriveKey(password: "pw") }

        let vault = try UnlockedVault.create(password: "pw", kdf: tinyKDF())
        var forgedFile = try JSONDecoder().decode(VaultFile.self, from: vault.serialized())
        forgedFile.passwordKey.value.kdf.memoryKiB = KDFParams.maxMemoryKiB + 1
        let forgedData = try JSONEncoder.canonical.encode(forgedFile)
        #expect(throws: VaultError.unsupportedKDF) {
            try UnlockedVault.open(forgedData, password: "pw")
        }
    }

    // MARK: - AEAD / AAD Cross-Record & Cross-Vault Isolation

    @Test func aeadBindsRecordsToVaultAndRecordID() throws {
        let sharedKey = SymmetricKey(size: .bits256)
        let vaultID1 = UUID()
        let vaultID2 = UUID()
        var clock = HybridClock()
        let recordA = Credential(id: UUID(), draft: CredentialDraft(title: "Alpha", password: "secret-a"), stamp: clock.now())
        let recordB = Credential(id: UUID(), draft: CredentialDraft(title: "Beta", password: "secret-b"), stamp: clock.now())

        let sealedA = try SealedRecord.seal(recordA, sequence: 1, vaultID: vaultID1, key: sharedKey)
        #expect(try sealedA.open(vaultID: vaultID1, key: sharedKey) == recordA)

        // Cross-vault transplant using the exact same symmetric key must fail AAD check.
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try sealedA.open(vaultID: vaultID2, key: sharedKey)
        }

        // Cross-record transplant inside the same vault must fail AAD check.
        let transplantedID = SealedRecord(id: recordB.id, sequence: sealedA.sequence, box: sealedA.box)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try transplantedID.open(vaultID: vaultID1, key: sharedKey)
        }

        // KeyCheck is also bound to vaultID via AAD.
        let check = try KeyCheck.make(vaultID: vaultID1, key: sharedKey)
        try KeyCheck.verify(check, vaultID: vaultID1, key: sharedKey)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try KeyCheck.verify(check, vaultID: vaultID2, key: sharedKey)
        }

        // Swapping ciphertexts inside a serialized VaultFile must fail.
        let vault1 = try UnlockedVault.create(password: "pw", kdf: tinyKDF())
        vault1.add(CredentialDraft(title: "One", password: "p1"))
        vault1.add(CredentialDraft(title: "Two", password: "p2"))
        var file = try JSONDecoder().decode(VaultFile.self, from: vault1.serialized())
        (file.records[0].box, file.records[1].box) = (file.records[1].box, file.records[0].box)
        let swappedData = try JSONEncoder.canonical.encode(file)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(swappedData, vaultKey: vault1.vaultKeyData)
        }

        // absorb() must reject data belonging to another vault.
        let vault2 = try UnlockedVault.create(password: "pw", kdf: tinyKDF())
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try vault1.absorb(vault2.serialized())
        }
    }

    // MARK: - PasswordWrappedKey HMAC Anti-Downgrade & Anti-Replay

    @Test func passwordWrappedKeyHMACBlocksReplayDowngradeAndTampering() throws {
        let vault = try UnlockedVault.create(password: "initial-pw", kdf: tinyKDF())
        let originalKey = vault.passwordKey
        let vaultKey = SymmetricKey(data: vault.vaultKeyData)

        #expect(originalKey.value.isAuthentic(vaultKey: vaultKey, vaultID: vault.vaultID, stamp: originalKey.stamp))
        #expect(!originalKey.value.isAuthentic(vaultKey: vaultKey, vaultID: UUID(), stamp: originalKey.stamp))

        // Rotate password, then attempt to replay the old wrapping with a bumped stamp.
        try vault.changePassword(to: "rotated-pw", kdf: tinyKDF())
        let rotatedKey = vault.passwordKey
        #expect(rotatedKey.stamp > originalKey.stamp)

        let bumpedStamp = Stamp(millis: rotatedKey.stamp.millis + 10_000, counter: 0, node: UUID())
        let replayed = Versioned(value: originalKey.value, stamp: bumpedStamp)
        #expect(!replayed.value.isAuthentic(vaultKey: vaultKey, vaultID: vault.vaultID, stamp: bumpedStamp))
        #expect(!vault.mergePasswordKey(replayed))
        #expect(vault.passwordKey == rotatedKey)

        // Tampering KDF parameters (downgrade attack) invalidates HMAC.
        var downgradedKDF = rotatedKey
        downgradedKDF.value.kdf.iterations = 2
        #expect(!downgradedKDF.value.isAuthentic(vaultKey: vaultKey, vaultID: vault.vaultID, stamp: downgradedKDF.stamp))
        #expect(!vault.mergePasswordKey(downgradedKDF))

        // Tampering sealed bytes or HMAC tag invalidates authenticity.
        var tamperedSealed = rotatedKey
        tamperedSealed.value.sealed[0] ^= 0xFF
        #expect(!tamperedSealed.value.isAuthentic(vaultKey: vaultKey, vaultID: vault.vaultID, stamp: tamperedSealed.stamp))
        #expect(!vault.mergePasswordKey(tamperedSealed))

        var tamperedTag = rotatedKey
        tamperedTag.value.tag[0] ^= 0x01
        #expect(!tamperedTag.value.isAuthentic(vaultKey: vaultKey, vaultID: vault.vaultID, stamp: tamperedTag.stamp))
        #expect(!vault.mergePasswordKey(tamperedTag))

        // Wrapping forged under a foreign vault key is rejected.
        let foreignKey = SymmetricKey(size: .bits256)
        let forgedWrap = try PasswordWrappedKey.wrap(foreignKey, password: "attacker-pw", kdf: tinyKDF(),
                                                     vaultID: vault.vaultID, stamp: bumpedStamp)
        let forgedVersioned = Versioned(value: forgedWrap, stamp: bumpedStamp)
        #expect(!forgedWrap.isAuthentic(vaultKey: vaultKey, vaultID: vault.vaultID, stamp: bumpedStamp))
        #expect(!vault.mergePasswordKey(forgedVersioned))
        #expect(vault.passwordKey == rotatedKey)

        // Opening a vault file with a tampered passwordKey stamp or tag fails even with the valid raw vaultKey.
        var file = try JSONDecoder().decode(VaultFile.self, from: vault.serialized())
        file.passwordKey.stamp = bumpedStamp
        let tamperedFileData = try JSONEncoder.canonical.encode(file)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(tamperedFileData, vaultKey: vault.vaultKeyData)
        }
    }

    // MARK: - Tombstone 10-Field Wipe Boundary

    @Test func tombstoneWipesAllTenFieldsDirectlyAndAfterConcurrentMerge() throws {
        let vaultA = try UnlockedVault.create(password: "pw", kdf: tinyKDF())
        let created = vaultA.add(CredentialDraft(
            title: "Treasury Portal",
            urls: ["https://treasury.example", "https://auth.treasury.example"],
            username: "alice@treasury.example",
            password: "first-secret-password",
            notes: "backup recovery token 998877",
            totpSecret: "JBSWY3DPEHPK3PXP",
            customFields: [CustomField(name: "PIN", value: "4321", isSecret: true)],
            tags: ["finance", "critical"],
            favorite: true
        ))

        // Update password once so passwordHistory is populated before deletion.
        var updatedDraft = CredentialDraft(created)
        updatedDraft.password = "second-secret-password"
        try vaultA.update(created.id, to: updatedDraft)

        let beforeDelete = try #require(vaultA[created.id])
        #expect(beforeDelete.passwordHistory.count == 1)
        #expect(beforeDelete.favorite.value == true)

        // Clone onto peer B before deleting on A so we can also test concurrent edit + delete merge.
        let vaultB = UnlockedVault.join(vaultA.identity)
        vaultB.merge(vaultA.changes(since: 0))

        // Concurrent edit on peer B (still active on B).
        var concurrentDraft = CredentialDraft(try #require(vaultB[created.id]))
        concurrentDraft.password = "concurrent-secret-on-b"
        concurrentDraft.notes = "concurrent note on b"
        concurrentDraft.customFields = [CustomField(name: "Seed", value: "alpha beta", isSecret: true)]
        try vaultB.update(created.id, to: concurrentDraft)

        // Delete on peer A after observing B's stamp so the tombstone wins the LWW merge.
        let bRecord = try #require(vaultB[created.id])
        vaultA.merge([bRecord])
        try vaultA.delete(created.id)

        #expect(vaultA[created.id] == nil)
        #expect(vaultA.credentials.isEmpty)

        let tombstone = try #require(vaultA.changes(since: 0).first { $0.id == created.id })
        assertTombstoneFullyWiped(tombstone)

        // Merge tombstone onto peer B (which held live secrets + history) and verify all 10 fields are wiped.
        vaultB.merge([tombstone])
        #expect(vaultB[created.id] == nil)
        let mergedOnB = try #require(vaultB.changes(since: 0).first { $0.id == created.id })
        assertTombstoneFullyWiped(mergedOnB)

        // Also test direct Credential.merged(with:) when an older edit merges with a newer tombstone in either order.
        let mergedForward = bRecord.merged(with: tombstone)
        let mergedReverse = tombstone.merged(with: bRecord)
        assertTombstoneFullyWiped(mergedForward)
        assertTombstoneFullyWiped(mergedReverse)

        // Serialized vault must not contain any of the wiped plaintext strings.
        let serializedText = String(decoding: try vaultA.serialized(), as: UTF8.self)
        for leaked in ["Treasury Portal", "first-secret-password", "second-secret-password", "concurrent-secret-on-b",
                       "JBSWY3DPEHPK3PXP", "998877", "4321"] {
            #expect(!serializedText.contains(leaked))
        }
    }

    private func assertTombstoneFullyWiped(_ record: Credential) {
        #expect(record.deleted.value == true)
        #expect(record.title.value.isEmpty)
        #expect(record.urls.value.isEmpty)
        #expect(record.username.value.isEmpty)
        #expect(record.password.value.isEmpty)
        #expect(record.notes.value.isEmpty)
        #expect(record.totpSecret.value.isEmpty)
        #expect(record.customFields.value.isEmpty)
        #expect(record.tags.value.isEmpty)
        #expect(record.favorite.value == false)
        #expect(record.passwordHistory.isEmpty)
    }

    // MARK: - URL Downgrade, Spoofing, Port & Scheme Boundaries

    @Test func urlMatcherEnforcesDowngradeSpoofingPortAndSchemeBoundaries() throws {
        // HTTPS -> HTTP downgrade must be blocked (both explicit https and schemeless default-https).
        #expect(URLMatcher.match(saved: "https://example.com", requested: "http://example.com") == nil)
        #expect(URLMatcher.match(saved: "example.com", requested: "http://example.com") == nil)
        #expect(URLMatcher.match(saved: "https://example.com", requested: "http://login.example.com") == nil)

        // HTTP -> HTTPS upgrade is safe and allowed.
        #expect(URLMatcher.match(saved: "http://example.com", requested: "https://example.com") == .exact)

        // Spoofing / lookalike domains and parent-from-child escalation must be blocked.
        #expect(URLMatcher.match(saved: "https://example.com", requested: "https://example.com.attacker.invalid") == nil)
        #expect(URLMatcher.match(saved: "https://example.com", requested: "https://notexample.com") == nil)
        #expect(URLMatcher.match(saved: "https://login.example.com", requested: "https://example.com") == nil)
        #expect(URLMatcher.match(saved: "https://example.com", requested: "https://login.example.com") == .subdomain)

        // Port mismatches must be blocked; default ports normalize cleanly.
        #expect(URLMatcher.match(saved: "https://example.com", requested: "https://example.com:8443") == nil)
        #expect(URLMatcher.match(saved: "https://example.com:8443", requested: "https://example.com") == nil)
        #expect(URLMatcher.match(saved: "https://example.com:8443", requested: "https://example.com:9443") == nil)
        #expect(URLMatcher.match(saved: "https://example.com:443", requested: "https://example.com") == .exact)
        #expect(URLMatcher.match(saved: "http://example.com:80", requested: "http://example.com") == .exact)

        // Non-HTTP(S) schemes must be rejected.
        let rejectedInputs = [
            "",
            "   ",
            "javascript:alert(1)",
            "data:text/html,<script>alert(1)</script>",
            "file:///etc/passwd",
            "chrome-extension://jnpmkdcgfenmdidiklfjlnjbaleolopf/popup.html",
            "ftp://example.com",
            "about:blank",
        ]
        for input in rejectedInputs {
            #expect(URLMatcher.site(input) == nil)
            #expect(URLMatcher.match(saved: "https://example.com", requested: input) == nil)
            #expect(URLMatcher.match(saved: input, requested: "https://example.com") == nil)
        }

        // learn(url:for:) must ignore non-HTTP schemes without mutating saved URLs.
        let vault = try UnlockedVault.create(password: "pw", kdf: tinyKDF())
        let c = vault.add(CredentialDraft(title: "Site", urls: ["https://example.com"], username: "u", password: "p"))
        try vault.learn(url: "javascript:alert(1)", for: c.id)
        try vault.learn(url: "file:///tmp/login.html", for: c.id)
        #expect(vault[c.id]?.urls.value == ["https://example.com"])
    }

    // MARK: - Chrome Manifest Pinning & Minimal Permissions

    @Test func chromeManifestPinsExtensionKeyAndMinimalPermissions() throws {
        let manifestURL = repoRootURL().appendingPathComponent("Extensions/Chrome/manifest.json")
        let data = try Data(contentsOf: manifestURL)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect((json["manifest_version"] as? Int) == 3)

        let keyBase64 = try #require(json["key"] as? String)
        #expect(!keyBase64.isEmpty)
        let der = try #require(Data(base64Encoded: keyBase64))
        #expect(!der.isEmpty)

        // Chrome extension ID = first 16 bytes (32 hex nibbles) of SHA-256(DER public key), mapped 0-15 -> a-p.
        let digest = SHA256.hash(data: der)
        let extensionID = digest.prefix(16).flatMap { byte -> [Character] in
            let hi = Character(UnicodeScalar(97 + Int(byte >> 4))!)
            let lo = Character(UnicodeScalar(97 + Int(byte & 0x0F))!)
            return [hi, lo]
        }
        #expect(String(extensionID) == "jnpmkdcgfenmdidiklfjlnjbaleolopf")

        let permissions = try #require(json["permissions"] as? [String])
        #expect(permissions.count == 4)
        #expect(Set(permissions) == Set(["nativeMessaging", "activeTab", "storage", "scripting"]))
        #expect(json["host_permissions"] == nil)
    }

    // MARK: - Shell Script POSIX Syntax & CLI Contracts (macOS)

    #if os(macOS)
    private func runShell(_ arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = arguments
        process.currentDirectoryURL = repoRootURL()

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return (
            process.terminationStatus,
            String(decoding: outData, as: UTF8.self),
            String(decoding: errData, as: UTF8.self)
        )
    }

    @Test func shellScriptsPassPOSIXSyntaxAndHelpContracts() throws {
        let testSyntax = try runShell(["-n", "scripts/test.sh"])
        #expect(testSyntax.status == 0, "scripts/test.sh syntax error: \(testSyntax.stderr)")

        let bundleSyntax = try runShell(["-n", "scripts/dev-bundle.sh"])
        #expect(bundleSyntax.status == 0, "scripts/dev-bundle.sh syntax error: \(bundleSyntax.stderr)")

        let testHelp = try runShell(["scripts/test.sh", "--help"])
        #expect(testHelp.status == 0)
        #expect(testHelp.stdout.contains("--all"))
        #expect(testHelp.stdout.contains("--swift"))
        #expect(testHelp.stdout.contains("--extension"))

        let bundleHelp = try runShell(["scripts/dev-bundle.sh", "--help"])
        #expect(bundleHelp.status == 0)
        #expect(bundleHelp.stdout.contains("--no-register"))
        #expect(bundleHelp.stdout.contains("--register"))
        #expect(bundleHelp.stdout.contains("--firefox-id"))

        let unknownFlag = try runShell(["scripts/dev-bundle.sh", "--unknown-option"])
        #expect(unknownFlag.status == 2)

        let conflictFlags = try runShell(["scripts/dev-bundle.sh", "--register", "--no-register"])
        #expect(conflictFlags.status == 2)

        let missingFirefoxID = try runShell(["scripts/dev-bundle.sh", "--firefox-id"])
        #expect(missingFirefoxID.status == 2)
    }
    #endif
}
