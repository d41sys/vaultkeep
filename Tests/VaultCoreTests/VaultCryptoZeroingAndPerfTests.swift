import CryptoKit
import Foundation
import Testing
@testable import VaultCore

private func minimalKDF(saltByte: UInt8 = 0x42) -> KDFParams {
    KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: saltByte, count: 16))
}

private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { self.state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextUUID() -> UUID {
        var hi = next().bigEndian
        var lo = next().bigEndian
        var bytes: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &bytes) { dst in
            withUnsafeBytes(of: &hi) { src in
                dst.baseAddress!.copyMemory(from: src.baseAddress!, byteCount: 8)
            }
            withUnsafeBytes(of: &lo) { src in
                dst.baseAddress!.advanced(by: 8).copyMemory(from: src.baseAddress!, byteCount: 8)
            }
        }
        return UUID(uuid: bytes)
    }
}

@Suite struct SecureMemoryAndCryptoZeroingTests {
    @Test func secureMemoryWipesByteArraysAndDataSafely() {
        var emptyBytes: [UInt8] = []
        SecureMemory.wipe(&emptyBytes)
        #expect(emptyBytes.isEmpty)

        var emptyData = Data()
        SecureMemory.wipe(&emptyData)
        #expect(emptyData.isEmpty)

        var bytes: [UInt8] = (1...64).map { UInt8($0) }
        SecureMemory.wipe(&bytes)
        #expect(bytes.count == 64)
        #expect(bytes.allSatisfy { $0 == 0 })

        var data = Data((1...128).map { UInt8($0) })
        SecureMemory.wipe(&data)
        #expect(data.count == 128)
        #expect(data.allSatisfy { $0 == 0 })
    }

    @Test func kdfDeriveKeyHandlesErrorPathsAndEmptyPassword() throws {
        let tooMuchMemory = KDFParams(memoryKiB: KDFParams.maxMemoryKiB + 1, iterations: 1, parallelism: 1,
                                      salt: Data(repeating: 1, count: 16))
        #expect(throws: VaultError.unsupportedKDF) { try tooMuchMemory.deriveKey(password: "pw") }

        let tooManyPasses = KDFParams(memoryKiB: 8, iterations: KDFParams.maxIterations + 1, parallelism: 1,
                                      salt: Data(repeating: 1, count: 16))
        #expect(throws: VaultError.unsupportedKDF) { try tooManyPasses.deriveKey(password: "pw") }

        let tooManyLanes = KDFParams(memoryKiB: 8, iterations: 1, parallelism: KDFParams.maxParallelism + 1,
                                     salt: Data(repeating: 1, count: 16))
        #expect(throws: VaultError.unsupportedKDF) { try tooManyLanes.deriveKey(password: "pw") }

        let tooLongSalt = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1,
                                    salt: Data(repeating: 1, count: KDFParams.maxSaltBytes + 1))
        #expect(throws: VaultError.unsupportedKDF) { try tooLongSalt.deriveKey(password: "pw") }

        // Argon2id rejects zero iterations; defer zeroing of output buffer must run cleanly on error path.
        let invalidArgon2 = KDFParams(memoryKiB: 8, iterations: 0, parallelism: 1,
                                      salt: Data(repeating: 1, count: 16))
        do {
            _ = try invalidArgon2.deriveKey(password: "pw")
            Issue.record("Expected VaultError.kdfFailed for zero iterations")
        } catch let error as VaultError {
            if case .kdfFailed(let code) = error {
                #expect(code != 0)
            } else {
                Issue.record("Expected VaultError.kdfFailed, got \(error)")
            }
        }

        // Empty password must not trigger undefined behavior in wipe() and derives a valid deterministic key.
        let kdf = minimalKDF()
        let emptyKey1 = try kdf.deriveKey(password: "")
        let emptyKey2 = try kdf.deriveKey(password: "")
        let nonEmptyKey = try kdf.deriveKey(password: "a")
        #expect(emptyKey1.rawData.count == 32)
        #expect(emptyKey1 == emptyKey2)
        #expect(emptyKey1 != nonEmptyKey)
    }

    @Test func passwordWrappedKeyRoundTripAndEmptyPassword() throws {
        let vaultKey = SymmetricKey(size: .bits256)
        let vaultID = UUID()
        var clock = HybridClock()
        let stamp = clock.now()
        let kdf = minimalKDF()

        let wrapped = try PasswordWrappedKey.wrap(vaultKey, password: "correct-horse", kdf: kdf,
                                                  vaultID: vaultID, stamp: stamp)
        #expect(wrapped.isAuthentic(vaultKey: vaultKey, vaultID: vaultID, stamp: stamp))
        #expect(!wrapped.isAuthentic(vaultKey: vaultKey, vaultID: UUID(), stamp: stamp))
        #expect(try wrapped.unwrap(password: "correct-horse") == vaultKey)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try wrapped.unwrap(password: "wrong-password")
        }

        let emptyWrapped = try PasswordWrappedKey.wrap(vaultKey, password: "", kdf: kdf,
                                                       vaultID: vaultID, stamp: stamp)
        #expect(emptyWrapped.isAuthentic(vaultKey: vaultKey, vaultID: vaultID, stamp: stamp))
        #expect(try emptyWrapped.unwrap(password: "") == vaultKey)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try emptyWrapped.unwrap(password: "non-empty")
        }
    }

    @Test func sealedRecordPrefixAADMatchesLegacyAndInteroperates() throws {
        var rng = SplitMix64(seed: 0xC0DE_2026)
        let vaultID = rng.nextUUID()
        let prefix = SealedRecord.aadPrefix(vaultID: vaultID)

        let sampleIDs = [
            UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
            UUID(uuid: (0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
                        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF)),
        ] + (0..<32).map { _ in rng.nextUUID() }

        for recordID in sampleIDs {
            let expected = Data("vaultkeep.record.v1|\(vaultID.uuidString)|\(recordID.uuidString)".utf8)
            #expect(SealedRecord.aad(prefix: prefix, recordID: recordID) == expected)
            #expect(SealedRecord.aad(vaultID: vaultID, recordID: recordID) == expected)
        }

        let key = SymmetricKey(size: .bits256)
        var clock = HybridClock()
        let credential = Credential(id: rng.nextUUID(),
                                    draft: CredentialDraft(title: "Example", username: "user", password: "secret"),
                                    stamp: clock.now())
        let sealed = try SealedRecord.seal(credential, sequence: 7, aadPrefix: prefix, key: key, encoder: .canonical)
        #expect(try sealed.open(vaultID: vaultID, key: key) == credential)
        #expect(try sealed.open(aadPrefix: prefix, key: key, decoder: JSONDecoder()) == credential)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try sealed.open(vaultID: UUID(), key: key)
        }
    }
}

@Suite struct VaultHeaderAndPerfTests {
    @Test func vaultHeaderValidatesRequiredV1KeysAndRejectsMalformedHeaders() throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: minimalKDF())
        vault.add(CredentialDraft(title: "Item", username: "u", password: "p"))
        let validData = try vault.serialized()

        #expect(try UnlockedVault.vaultID(in: validData) == vault.vaultID)

        // 2-field bogus JSON with only format and vaultID must be rejected.
        let twoFieldJSON = Data("""
        {"format":1,"vaultID":"\(vault.vaultID.uuidString)"}
        """.utf8)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.vaultID(in: twoFieldJSON)
        }

        // Unsupported format must report VaultError.unsupportedFormat.
        let futureFormatJSON = Data("""
        {"format":2,"vaultID":"\(vault.vaultID.uuidString)"}
        """.utf8)
        #expect(throws: VaultError.unsupportedFormat(2)) {
            try UnlockedVault.vaultID(in: futureFormatJSON)
        }

        // Removing or nulling any of the 5 required v1 keys must be rejected.
        let baseObject = try #require(try JSONSerialization.jsonObject(with: validData) as? [String: Any])
        let requiredKeys = ["passwordKey", "clock", "sequence", "keyCheck", "records"]
        for key in requiredKeys {
            var missing = baseObject
            missing.removeValue(forKey: key)
            let missingData = try JSONSerialization.data(withJSONObject: missing)
            #expect(throws: VaultError.wrongPasswordOrCorrupted, "Missing key '\(key)' must be rejected") {
                try UnlockedVault.vaultID(in: missingData)
            }

            var nulled = baseObject
            nulled[key] = NSNull()
            let nulledData = try JSONSerialization.data(withJSONObject: nulled)
            #expect(throws: VaultError.wrongPasswordOrCorrupted, "Null key '\(key)' must be rejected") {
                try UnlockedVault.vaultID(in: nulledData)
            }
        }

        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.vaultID(in: Data("not-json".utf8))
        }
    }

    @Test func uuidLessThanMatchesUUIDStringLexicographicalOrder() {
        var rng = SplitMix64(seed: 0x5EED_1402)
        let zeroUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        let maxUUID = UUID(uuid: (0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
                                  0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF))

        #expect(UnlockedVault.uuidLessThan(zeroUUID, maxUUID))
        #expect(!UnlockedVault.uuidLessThan(maxUUID, zeroUUID))
        #expect(!UnlockedVault.uuidLessThan(zeroUUID, zeroUUID))
        #expect(!UnlockedVault.uuidLessThan(maxUUID, maxUUID))

        // Verify single-byte differences at every byte position 0..<16 (including high bytes >= 0x80).
        for pos in 0..<16 {
            var aBytes: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            var bBytes = aBytes
            withUnsafeMutableBytes(of: &aBytes) { $0[pos] = 0x7F }
            withUnsafeMutableBytes(of: &bBytes) { $0[pos] = 0x80 }
            let a = UUID(uuid: aBytes)
            let b = UUID(uuid: bBytes)
            #expect(UnlockedVault.uuidLessThan(a, b) == (a.uuidString < b.uuidString))
            #expect(UnlockedVault.uuidLessThan(b, a) == (b.uuidString < a.uuidString))
            #expect(UnlockedVault.uuidLessThan(a, b))
        }

        // Verify 200 deterministic seeded UUID pairs.
        var list: [UUID] = [maxUUID, zeroUUID]
        for _ in 0..<200 {
            let a = rng.nextUUID()
            let b = rng.nextUUID()
            #expect(UnlockedVault.uuidLessThan(a, b) == (a.uuidString < b.uuidString))
            #expect(UnlockedVault.uuidLessThan(b, a) == (b.uuidString < a.uuidString))
            #expect(!UnlockedVault.uuidLessThan(a, a))
            list.append(a)
        }

        let sortedFast = list.sorted { UnlockedVault.uuidLessThan($0, $1) }
        let sortedString = list.sorted { $0.uuidString < $1.uuidString }
        #expect(sortedFast == sortedString)
    }

    @Test func cachedCredentialsInvalidatesAcrossAllSixMutationPaths() throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: minimalKDF())
        #expect(vault.credentials.isEmpty)

        // 1. add
        let beta = vault.add(CredentialDraft(title: "Beta", urls: ["https://beta.example.com"], username: "b"))
        #expect(vault.credentials.map(\.title.value) == ["Beta"])

        let alpha = vault.add(CredentialDraft(title: "Alpha", urls: ["https://alpha.example.com"], username: "a"))
        #expect(vault.credentials.map(\.title.value) == ["Alpha", "Beta"])

        // 2. update (rename triggers re-sort)
        var renamed = CredentialDraft(beta)
        renamed.title = "00-First"
        try vault.update(beta.id, to: renamed)
        #expect(vault.credentials.map(\.title.value) == ["00-First", "Alpha"])

        // 3. learn(url:for:)
        _ = vault.credentials // prime cache
        try vault.learn(url: "https://extra.example.com/login", for: alpha.id)
        let alphaAfterLearn = try #require(vault.credentials.first { $0.id == alpha.id })
        #expect(alphaAfterLearn.urls.value.contains("https://extra.example.com"))

        // 4. delete
        _ = vault.credentials // prime cache
        try vault.delete(beta.id)
        #expect(vault.credentials.map(\.id) == [alpha.id])

        // 5. merge
        let peer = UnlockedVault.join(vault.identity)
        _ = peer.credentials // prime cache on peer
        peer.merge(vault.changes(since: 0))
        #expect(peer.credentials.map(\.id) == [alpha.id])
        let fromPeer = peer.add(CredentialDraft(title: "Gamma", username: "g"))
        _ = vault.credentials // prime cache before merge
        vault.merge(peer.changes(since: 0))
        #expect(vault.credentials.map(\.title.value) == ["Alpha", "Gamma"])
        #expect(vault.credentials.map(\.id).contains(fromPeer.id))

        // 6. absorb
        let otherProcess = try UnlockedVault.open(vault.serialized(), vaultKey: vault.vaultKeyData)
        let absorbedRecord = otherProcess.add(CredentialDraft(title: "00-Absorbed", username: "z"))
        let otherData = try otherProcess.serialized()
        _ = vault.credentials // prime cache before absorb
        let changed = try vault.absorb(otherData)
        #expect(changed.contains(absorbedRecord.id))
        #expect(vault.credentials.map(\.title.value) == ["00-Absorbed", "Alpha", "Gamma"])
    }

    @Test func thousandRecordVaultPerfAndCorrectness() throws {
        let count = 1_000
        let clock = ContinuousClock()
        let start = clock.now

        let vault = try UnlockedVault.create(password: "bench-pw", kdf: minimalKDF())
        for i in 0..<count {
            let padded = String(format: "%04d", i)
            vault.add(CredentialDraft(
                title: "Service \(padded)",
                urls: ["https://service-\(i).example.com"],
                username: "user\(i)@example.com",
                password: "pw-\(padded)-secret",
                notes: "Record \(i)",
                tags: ["batch-\(i % 10)"],
                favorite: i % 50 == 0
            ))
        }

        let serialized = try vault.serialized()
        #expect(!String(decoding: serialized, as: UTF8.self).contains("pw-0042-secret"))

        let headerID = try UnlockedVault.vaultID(in: serialized)
        #expect(headerID == vault.vaultID)

        // Open using raw vaultKey so zero Argon2 runs after initial vault creation.
        let reopened = try UnlockedVault.open(serialized, vaultKey: vault.vaultKeyData)
        #expect(reopened.vaultID == vault.vaultID)
        #expect(reopened.sequence == vault.sequence)

        // Repeated credentials reads exercise the O(1) cache.
        var cachedCount = 0
        for _ in 0..<20 {
            cachedCount = reopened.credentials.count
        }
        #expect(cachedCount == count)
        #expect(reopened.credentials.first?.title.value == "Service 0000")
        #expect(reopened.credentials.last?.title.value == "Service 0999")

        let matched = reopened.credentials(matching: "https://service-42.example.com/login")
        #expect(matched.count == 1)
        #expect(matched.first?.username.value == "user42@example.com")

        let allChanges = reopened.changes(since: 0)
        #expect(allChanges.count == count)
        let watermark = reopened.sequence
        let extra = reopened.add(CredentialDraft(title: "Service 1000", urls: ["https://service-1000.example.com"],
                                                 username: "extra@example.com", password: "extra-secret"))
        let incremental = reopened.changes(since: watermark)
        #expect(incremental.map(\.id) == [extra.id])

        let replica = UnlockedVault.join(vault.identity)
        let merged = replica.merge(reopened.changes(since: 0))
        #expect(merged.count == count + 1)
        #expect(replica.credentials.count == count + 1)
        #expect(replica.merge(reopened.changes(since: 0)).isEmpty)

        let elapsed = start.duration(to: clock.now)
        let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        #expect(elapsedSeconds < 2.0, "1,000-record round-trip exceeded 2.0s budget: \(elapsedSeconds)s")
    }
}
