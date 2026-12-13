import CryptoKit
import Foundation
import Testing
@testable import VaultCore

private func fastKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

private func makeTempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "vk-travel-duress-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

// MARK: - Travel Mode Tests

@Suite struct TravelModeTests {
    @Test func filtersCredentialsSubscriptMatchingAndDuplicatesCaseInsensitively() throws {
        let vault = try UnlockedVault.create(password: "master-pw", kdf: fastKDF())
        let safe = vault.add(CredentialDraft(
            title: "Airline",
            urls: ["https://airline.example"],
            username: "traveler@example.com",
            password: "flight-password",
            tags: ["Travel-Safe", "trip"]
        ))
        let sensitive = vault.add(CredentialDraft(
            title: "Bank",
            urls: ["https://bank.example"],
            username: "account@example.com",
            password: "bank-password",
            tags: ["finance"]
        ))
        let untagged = vault.add(CredentialDraft(
            title: "Server",
            urls: ["https://ops.example"],
            username: "admin",
            password: "root-password"
        ))

        // Disabled filter exposes every live record.
        vault.travelFilter = TravelModeConfig(isEnabled: false, safeTags: ["travel-safe"])
        #expect(vault.credentials.count == 3)
        #expect(vault[sensitive.id] == sensitive)
        #expect(vault[untagged.id] == untagged)

        // Enabled filter exposes only safe-tagged records (case-insensitively).
        vault.travelFilter = TravelModeConfig(isEnabled: true, safeTags: ["  travel-safe  "])
        #expect(vault.credentials.map(\.id) == [safe.id])
        #expect(vault[safe.id] == safe)
        #expect(vault[sensitive.id] == nil)
        #expect(vault[untagged.id] == nil)

        #expect(vault.credentials(matching: "https://airline.example").map(\.id) == [safe.id])
        #expect(vault.credentials(matching: "https://bank.example").isEmpty)
        #expect(vault.credentials(matching: "https://ops.example").isEmpty)

        let bankDraft = CredentialDraft(title: "Bank", urls: ["https://bank.example"], username: "account@example.com")
        #expect(vault.duplicates(of: bankDraft).isEmpty)
    }

    @Test func emptySafeTagsHidesAllCredentials() throws {
        let vault = try UnlockedVault.create(password: "master-pw", kdf: fastKDF())
        let c = vault.add(CredentialDraft(title: "Email", username: "u", password: "p", tags: ["travel-safe"]))
        vault.travelFilter = TravelModeConfig(isEnabled: true, safeTags: [])
        #expect(vault.credentials.isEmpty)
        #expect(vault[c.id] == nil)
    }

    @Test func mutationsFailClosedOnHiddenRecords() throws {
        let vault = try UnlockedVault.create(password: "master-pw", kdf: fastKDF())
        let safe = vault.add(CredentialDraft(title: "Safe", urls: ["https://safe.example"], username: "u", password: "p", tags: ["travel-safe"]))
        let hidden = vault.add(CredentialDraft(title: "Hidden", urls: ["https://hidden.example"], username: "u2", password: "p2", tags: ["private"]))

        vault.travelFilter = TravelModeConfig(isEnabled: true)

        #expect(throws: VaultError.unknownRecord(hidden.id)) {
            try vault.update(hidden.id, to: CredentialDraft(title: "Tampered", username: "x", password: "y"))
        }
        #expect(throws: VaultError.unknownRecord(hidden.id)) {
            try vault.delete(hidden.id)
        }
        #expect(throws: VaultError.unknownRecord(hidden.id)) {
            try vault.learn(url: "https://another.example", for: hidden.id)
        }

        // Safe record remains editable.
        var updatedSafe = CredentialDraft(safe)
        updatedSafe.notes = "Boarding pass"
        try vault.update(safe.id, to: updatedSafe)
        #expect(vault[safe.id]?.notes.value == "Boarding pass")

        // Turning Travel Mode off shows the hidden record completely intact.
        vault.travelFilter = nil
        #expect(vault[hidden.id] == hidden)
        #expect(vault[hidden.id]?.deleted.value == false)
    }

    @Test func hiddenRecordsPreservedInSerializedChangesMergeAndAbsorb() throws {
        let vault = try UnlockedVault.create(password: "master-pw", kdf: fastKDF())
        let safe = vault.add(CredentialDraft(title: "Safe", urls: ["https://safe.example"], username: "a", password: "pa", tags: ["travel-safe"]))
        let hidden = vault.add(CredentialDraft(title: "Hidden", urls: ["https://hidden.example"], username: "b", password: "pb", tags: ["secret"]))
        let initialData = try vault.serialized()

        // Enable Travel Mode and edit the safe item.
        vault.travelFilter = TravelModeConfig(isEnabled: true)
        var editedSafe = CredentialDraft(safe)
        editedSafe.password = "pa-new"
        try vault.update(safe.id, to: editedSafe)

        // 1. serialized() keeps hidden records intact without creating tombstones.
        let savedWhileTraveling = try vault.serialized()
        let reopened = try UnlockedVault.open(savedWhileTraveling, password: "master-pw")
        #expect(reopened[safe.id]?.password.value == "pa-new")
        #expect(reopened[hidden.id]?.password.value == "pb")
        #expect(reopened[hidden.id]?.deleted.value == false)

        // 2. changes(since: 0) includes both records, neither deleted.
        let allChanges = vault.changes(since: 0)
        #expect(allChanges.count == 2)
        #expect(allChanges.contains { $0.id == hidden.id && !$0.deleted.value && $0.password.value == "pb" })

        // 3. merge(_:) applies remote updates to hidden records while keeping them hidden.
        let remoteReplica = try UnlockedVault.open(initialData, password: "master-pw")
        var remoteHidden = CredentialDraft(try #require(remoteReplica[hidden.id]))
        remoteHidden.password = "pb-from-peer"
        try remoteReplica.update(hidden.id, to: remoteHidden)
        let mergedIDs = vault.merge(remoteReplica.changes(since: 0))
        #expect(mergedIDs.contains(hidden.id))
        #expect(vault[hidden.id] == nil) // Still hidden while Travel Mode is on.

        // 4. absorb(_:) merges another process's edits + new hidden records while Travel Mode is on.
        let otherProcess = try UnlockedVault.open(initialData, password: "master-pw")
        let addedHidden = otherProcess.add(CredentialDraft(title: "OtherHidden", username: "c", password: "pc", tags: ["work"]))
        let absorbedIDs = try vault.absorb(try otherProcess.serialized())
        #expect(absorbedIDs.contains(addedHidden.id))
        #expect(vault[addedHidden.id] == nil)
        #expect(vault.credentials.map(\.id) == [safe.id])

        // Disabling Travel Mode reveals all merged and absorbed hidden records intact.
        vault.travelFilter = TravelModeConfig(isEnabled: false)
        #expect(vault.credentials.count == 3)
        #expect(vault[hidden.id]?.password.value == "pb-from-peer")
        #expect(vault[addedHidden.id]?.password.value == "pc")
    }

    @Test func travelModeStoreAtomic0600RoundTripAndVaultScoping() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TravelModeStore(directory: dir)
        let vaultA = UUID()
        let vaultB = UUID()

        // Default when missing.
        #expect(store.load(for: vaultA) == TravelModeConfig(isEnabled: false))

        let config = TravelModeConfig(isEnabled: true, safeTags: [" Travel-Safe ", "work", "travel-safe", ""])
        try store.save(config, for: vaultA)

        // Verify exact 0600 file permissions.
        var st = stat()
        #expect(lstat(store.fileURL.path(percentEncoded: false), &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // Round-trip for vaultA normalizes tags and preserves enabled flag.
        let loadedA = store.load(for: vaultA)
        #expect(loadedA.isEnabled == true)
        #expect(loadedA.safeTags == ["Travel-Safe", "work"])

        // Different vaultID reads as disabled (vault-scoped).
        let loadedB = store.load(for: vaultB)
        #expect(loadedB.isEnabled == false)

        // Remove is idempotent.
        try store.remove()
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path(percentEncoded: false)))
        try store.remove()
        #expect(store.load(for: vaultA).isEnabled == false)
    }

    @Test func travelModeStoreIgnoresSymlinkAndCorruptFiles() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TravelModeStore(directory: dir)
        let vaultID = UUID()

        // Symlink must fail closed to disabled.
        let target = dir.appending(path: "other.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: store.fileURL, withDestinationURL: target)
        #expect(store.load(for: vaultID).isEnabled == false)

        // Corrupt JSON fails closed to disabled.
        try store.remove()
        try Data("not-json".utf8).write(to: store.fileURL)
        #expect(store.load(for: vaultID).isEnabled == false)
    }
}

// MARK: - Duress Policy Tests

@Suite struct DuressPolicyTests {
    @Test func configureAndVerifyPasscodeWithFreshSaltAndUnicodeNormalization() throws {
        let vaultID = UUID()
        let fixedSaltKDF = KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: Data(repeating: 0xAA, count: 16))
        let nfc = "khẩn cấp".precomposedStringWithCanonicalMapping
        let nfd = "khẩn cấp".decomposedStringWithCanonicalMapping
        #expect(Array(nfc.utf8) != Array(nfd.utf8))

        let config1 = try DuressPolicy.configure(passcode: nfc, action: .fakeError, vaultID: vaultID, kdf: fixedSaltKDF)
        let config2 = try DuressPolicy.configure(passcode: nfc, action: .fakeError, vaultID: vaultID, kdf: fixedSaltKDF)

        #expect(config1.kdf.salt.count == DuressPolicy.saltBytes)
        #expect(config1.kdf.salt != fixedSaltKDF.salt)
        #expect(config1.kdf.salt != config2.kdf.salt)
        #expect(config1.passcodeVerifier.count == DuressConfig.verifierLength)
        #expect(config1.passcodeVerifier != config2.passcodeVerifier)

        #expect(DuressPolicy.verify(passcode: nfc, against: config1) == true)
        #expect(DuressPolicy.verify(passcode: nfd, against: config1) == true)
        #expect(DuressPolicy.verify(passcode: "wrong-passcode", against: config1) == false)
        #expect(DuressPolicy.verify(passcode: "", against: config1) == false)

        // Transplanting the config to another vaultID fails verification.
        var transplanted = config1
        transplanted.vaultID = UUID()
        #expect(DuressPolicy.verify(passcode: nfc, against: transplanted) == false)

        // Flipping a bit in the verifier fails verification.
        var tampered = config1
        tampered.passcodeVerifier[0] ^= 0x01
        #expect(DuressPolicy.verify(passcode: nfc, against: tampered) == false)
    }

    @Test func constantTimeEqualChecksExactContentAndLength() {
        let a = Data([0x01, 0x02, 0x03, 0x04])
        let b = Data([0x01, 0x02, 0x03, 0x04])
        #expect(DuressPolicy.constantTimeEqual(a, b) == true)
        #expect(DuressPolicy.constantTimeEqual(Data(), Data()) == false)
        #expect(DuressPolicy.constantTimeEqual(a, Data([0x01, 0x02, 0x03])) == false)
        #expect(DuressPolicy.constantTimeEqual(a, Data([0x00, 0x02, 0x03, 0x04])) == false)
        #expect(DuressPolicy.constantTimeEqual(a, Data([0x01, 0x03, 0x03, 0x04])) == false)
        #expect(DuressPolicy.constantTimeEqual(a, Data([0x01, 0x02, 0x03, 0x05])) == false)
    }

    @Test func enforcesKDFLowerAndUpperBounds() throws {
        let vaultID = UUID()
        let invalidConfigs: [KDFParams] = [
            KDFParams(memoryKiB: 1024, iterations: 1, parallelism: 1, salt: randomBytes(16)),          // below min memory
            KDFParams(memoryKiB: 128 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16)),    // above max memory
            KDFParams(memoryKiB: 8 * 1024, iterations: 0, parallelism: 1, salt: randomBytes(16)),      // below min iterations
            KDFParams(memoryKiB: 8 * 1024, iterations: 32, parallelism: 1, salt: randomBytes(16)),     // above max iterations
            KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 0, salt: randomBytes(16)),      // below min parallelism
            KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 16, salt: randomBytes(16)),     // above max parallelism
        ]

        for bad in invalidConfigs {
            #expect(throws: DuressError.unsupportedKDF) {
                try DuressPolicy.configure(passcode: "duress-1", action: .fakeError, vaultID: vaultID, kdf: bad)
            }
            let forged = DuressConfig(vaultID: vaultID, action: .fakeError, kdf: bad,
                                      passcodeVerifier: Data(repeating: 0x11, count: 32))
            #expect(DuressPolicy.verify(passcode: "duress-1", against: forged) == false)
        }

        // Short and oversized salts rejected by validateKDF & verify.
        for badSaltLength in [0, 8, 15, 65, 128] {
            let badSaltKDF = KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1,
                                       salt: Data(repeating: 0x22, count: badSaltLength))
            #expect(throws: DuressError.unsupportedKDF) {
                try DuressPolicy.validateKDF(badSaltKDF)
            }
            let forged = DuressConfig(vaultID: vaultID, action: .fakeError, kdf: badSaltKDF,
                                      passcodeVerifier: Data(repeating: 0x11, count: 32))
            #expect(DuressPolicy.verify(passcode: "duress-1", against: forged) == false)
        }

        // Standard production KDF passes bounds check.
        try DuressPolicy.validateKDF(.standard())

        // Empty passcode rejected.
        #expect(throws: DuressError.emptyPasscode) {
            try DuressPolicy.configure(passcode: "", action: .fakeError, vaultID: vaultID, kdf: fastKDF())
        }
    }

    @Test func enforcesDecoyCapFieldBoundsCodableAndRedaction() throws {
        let vaultID = UUID()
        let sixteen = (1...16).map { i in
            DecoyItem(title: "Account \(i)", urls: ["https://site\(i).example"], username: "user\(i)", password: "pw-\(i)")
        }
        let seventeen = sixteen + [DecoyItem(title: "Too Many", username: "u17", password: "p17")]

        // 16 succeeds; 17 fails in both configure and makeDecoyVault.
        let config = try DuressPolicy.configure(passcode: "duress-pw", action: .decoyVault,
                                                decoyItems: sixteen, vaultID: vaultID, kdf: fastKDF())
        #expect(config.decoyItems.count == 16)

        #expect(throws: DuressError.tooManyDecoyItems(limit: 16)) {
            try DuressPolicy.configure(passcode: "duress-pw", action: .decoyVault,
                                       decoyItems: seventeen, vaultID: vaultID, kdf: fastKDF())
        }
        #expect(throws: DuressError.tooManyDecoyItems(limit: 16)) {
            try DuressPolicy.makeDecoyVault(passcode: "duress-pw", items: seventeen, kdf: fastKDF())
        }

        // Oversized fields are bounded on init and on decode.
        let longTitle = String(repeating: "T", count: 800)
        let longUser = String(repeating: "U", count: 800)
        let longPassword = String(repeating: "P", count: 800)
        let longNotes = String(repeating: "N", count: 4000)
        let manyURLs = (1...12).map { "https://host\($0).example" }
        let manyTags = (1...24).map { "tag-\($0)" }

        let bounded = DecoyItem(title: longTitle, urls: manyURLs, username: longUser,
                                password: longPassword, notes: longNotes, tags: manyTags, favorite: true)
        #expect(bounded.title.count == DecoyItem.maxFieldLength)
        #expect(bounded.username.count == DecoyItem.maxFieldLength)
        #expect(bounded.password.count == DecoyItem.maxFieldLength)
        #expect(bounded.notes.count == DecoyItem.maxNotesLength)
        #expect(bounded.urls.count == DecoyItem.maxURLs)
        #expect(bounded.tags.count == DecoyItem.maxTags)

        let rawOversizedJSON = """
        {
          "id": "\(UUID().uuidString)",
          "title": "\(longTitle)",
          "urls": \(String(data: try JSONEncoder().encode(manyURLs), encoding: .utf8)!),
          "username": "\(longUser)",
          "password": "\(longPassword)",
          "notes": "\(longNotes)",
          "tags": \(String(data: try JSONEncoder().encode(manyTags), encoding: .utf8)!),
          "favorite": true
        }
        """
        let decodedBounded = try JSONDecoder().decode(DecoyItem.self, from: Data(rawOversizedJSON.utf8))
        #expect(decodedBounded.title.count == DecoyItem.maxFieldLength)
        #expect(decodedBounded.notes.count == DecoyItem.maxNotesLength)
        #expect(decodedBounded.urls.count == DecoyItem.maxURLs)
        #expect(decodedBounded.tags.count == DecoyItem.maxTags)

        // Codable round-trip across all DuressAction cases + description redaction.
        for action in DuressAction.allCases {
            let cfg = try DuressPolicy.configure(passcode: "secret-duress", action: action,
                                                 decoyItems: [DecoyItem(title: "Mail", username: "me", password: "decoy-secret-xyz")],
                                                 vaultID: vaultID, kdf: fastKDF())
            let encoded = try JSONEncoder().encode(cfg)
            let decoded = try JSONDecoder().decode(DuressConfig.self, from: encoded)
            #expect(decoded == cfg)
            #expect(!String(describing: cfg).contains("decoy-secret-xyz"))
            if let first = cfg.decoyItems.first {
                #expect(!String(describing: first).contains("decoy-secret-xyz"))
            }
        }
    }

    @Test func makeDecoyVaultIsRAMOnlyWithFreshSaltAndZeroDiskFiles() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let beforeEntries = try FileManager.default.contentsOfDirectory(atPath: dir.path(percentEncoded: false))

        let inputSalt = Data(repeating: 0x55, count: 16)
        let inputKDF = KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: inputSalt)
        let items = [
            DecoyItem(title: "Webmail", urls: ["https://mail.example"], username: "alex@example.com", password: "decoy-mail-pw", notes: "Daily inbox", tags: ["personal"]),
            DecoyItem(title: "Forum", urls: ["https://forum.example"], username: "alex99", password: "decoy-forum-pw"),
        ]

        let decoy = try DuressPolicy.makeDecoyVault(passcode: "duress-open", items: items, kdf: inputKDF)

        // Fresh random 16-byte salt was minted (distinct from input salt).
        #expect(decoy.passwordKey.value.kdf.salt.count == DuressPolicy.saltBytes)
        #expect(decoy.passwordKey.value.kdf.salt != inputSalt)

        // Decoy vault holds exact decoy items and validates against the decoy passcode.
        #expect(decoy.credentials.count == 2)
        #expect(decoy.credentials.map(\.title.value) == ["Forum", "Webmail"])
        #expect(decoy.credentials(matching: "https://mail.example").first?.username.value == "alex@example.com")
        _ = try decoy.passwordKey.value.unwrap(password: "duress-open")
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            _ = try decoy.passwordKey.value.unwrap(password: "wrong-passcode")
        }

        // Zero files were created on disk.
        let afterEntries = try FileManager.default.contentsOfDirectory(atPath: dir.path(percentEncoded: false))
        #expect(beforeEntries == afterEntries)
    }
}
