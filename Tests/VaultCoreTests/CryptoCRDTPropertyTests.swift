import CryptoKit
import Foundation
import Testing
@testable import VaultCore

// MARK: - Deterministic PRNG

/// Deterministic 64-bit PRNG (SplitMix64) so every property and fuzz trial is reproducible.
private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { self.state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(_ upperBound: Int) -> Int {
        Int(next() % UInt64(upperBound))
    }

    mutating func nextBool() -> Bool {
        (next() & 1) == 1
    }

    mutating func nextBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            bytes[i] = UInt8(truncatingIfNeeded: next())
        }
        return Data(bytes)
    }

    mutating func nextUUID() -> UUID {
        let a = next(), b = next()
        let raw: uuid_t = (
            UInt8(truncatingIfNeeded: a >> 56), UInt8(truncatingIfNeeded: a >> 48),
            UInt8(truncatingIfNeeded: a >> 40), UInt8(truncatingIfNeeded: a >> 32),
            UInt8(truncatingIfNeeded: a >> 24), UInt8(truncatingIfNeeded: a >> 16),
            UInt8(truncatingIfNeeded: a >> 8), UInt8(truncatingIfNeeded: a),
            UInt8(truncatingIfNeeded: b >> 56), UInt8(truncatingIfNeeded: b >> 48),
            UInt8(truncatingIfNeeded: b >> 40), UInt8(truncatingIfNeeded: b >> 32),
            UInt8(truncatingIfNeeded: b >> 24), UInt8(truncatingIfNeeded: b >> 16),
            UInt8(truncatingIfNeeded: b >> 8), UInt8(truncatingIfNeeded: b)
        )
        return UUID(uuid: raw)
    }
}

/// Codable mirror of `Credential` for crafting arbitrary remote payloads (including dirty tombstones
/// and oversized/tied-stamp password histories) without loosening production access control.
private struct RawCredential: Encodable {
    var id: UUID
    var title: Versioned<String>
    var urls: Versioned<[String]>
    var username: Versioned<String>
    var password: Versioned<String>
    var notes: Versioned<String>
    var totpSecret: Versioned<String>
    var customFields: Versioned<[CustomField]>
    var tags: Versioned<[String]>
    var favorite: Versioned<Bool>
    var passwordHistory: [PasswordHistoryEntry]
    var deleted: Versioned<Bool>

    func decode(using encoder: JSONEncoder, decoder: JSONDecoder) throws -> Credential {
        let data = try encoder.encode(self)
        return try decoder.decode(Credential.self, from: data)
    }
}

/// Minimal legal KDF for fixture creation (never called inside fuzz loops).
private func minimalTestKDF() -> KDFParams {
    KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16))
}

// MARK: - CRDT & HybridClock Property Suite

@Suite struct CRDTPropertyTests {
    /// Generates a valid CRDT state for a shared record `id` from a shared pool of stamped edits so
    /// distinct devices never mint conflicting values at the exact same `(millis, counter, node)` stamp,
    /// while optionally injecting colliding-stamp `passwordHistory` entries (> 50) to exercise tie-breaking.
    private static func randomCredential(
        id: UUID,
        creationStamp: Stamp,
        nodes: [UUID],
        rng: inout SplitMix64,
        includeLargeHistory: Bool,
        allowDeleted: Bool,
        encoder: JSONEncoder,
        decoder: JSONDecoder
    ) throws -> Credential {
        func pickStamp(base: UInt64, maxOffset: UInt64 = 12) -> Stamp {
            let millis = base + UInt64(rng.nextInt(Int(maxOffset)))
            let counter = UInt32(rng.nextInt(4))
            let node = nodes[rng.nextInt(nodes.count)]
            return Stamp(millis: millis, counter: counter, node: node)
        }

        // Bind each field value deterministically to its stamp so equal stamps carry equal values.
        func stampedString(prefix: String) -> Versioned<String> {
            let s = pickStamp(base: creationStamp.millis + 1)
            return Versioned(value: "\(prefix)-\(s.millis)-\(s.counter)-\(s.node.uuidString.prefix(4))", stamp: s)
        }

        let title = stampedString(prefix: "t")
        let urlStamp = pickStamp(base: creationStamp.millis + 1)
        let urls = Versioned(value: ["https://site-\(urlStamp.millis % 7).example.com"], stamp: urlStamp)
        let username = stampedString(prefix: "u")
        let password = stampedString(prefix: "p")
        let notes = stampedString(prefix: "n")
        let totpStamp = pickStamp(base: creationStamp.millis + 1)
        let totp = Versioned(
            value: (totpStamp.millis + UInt64(totpStamp.counter)) % 2 == 0 ? "JBSWY3DPEHPK3PXP" : "",
            stamp: totpStamp
        )
        let cfStamp = pickStamp(base: creationStamp.millis + 1)
        let customFields = Versioned(
            value: [CustomField(name: "k\(cfStamp.counter)", value: "v\(cfStamp.millis)", isSecret: cfStamp.counter % 2 == 0)],
            stamp: cfStamp
        )
        let tagStamp = pickStamp(base: creationStamp.millis + 1)
        let tags = Versioned(value: ["tag-\(tagStamp.millis % 5)"], stamp: tagStamp)
        let favStamp = pickStamp(base: creationStamp.millis + 1)
        let favorite = Versioned(value: (favStamp.millis + UInt64(favStamp.counter)) % 2 == 0, stamp: favStamp)

        let deleted: Versioned<Bool>
        if allowDeleted && rng.nextInt(5) == 0 {
            // Tombstone stamp is always strictly newer than creation stamp (monotone deletion).
            deleted = Versioned(value: true, stamp: pickStamp(base: creationStamp.millis + 50))
        } else {
            deleted = Versioned(value: false, stamp: creationStamp)
        }

        var history: [PasswordHistoryEntry] = []
        if includeLargeHistory {
            let historyCount = 35 + rng.nextInt(35)
            // Deliberately use a narrow stamp window so many entries collide on the exact same `Stamp`
            // with distinct passwords, exercising the deterministic `$0.password < $1.password` tie-breaker.
            let sharedTieStamp = Stamp(millis: creationStamp.millis + 25, counter: 0, node: nodes[0])
            history.reserveCapacity(historyCount)
            for i in 0..<historyCount {
                let stamp: Stamp = (i % 3 == 0)
                    ? sharedTieStamp
                    : Stamp(millis: creationStamp.millis + UInt64(1 + rng.nextInt(40)),
                            counter: UInt32(rng.nextInt(2)),
                            node: nodes[rng.nextInt(nodes.count)])
                let pw = "hist-\(rng.nextInt(120))-\(i)"
                history.append(PasswordHistoryEntry(password: pw, stamp: stamp))
            }
            return try RawCredential(
                id: id,
                title: title,
                urls: urls,
                username: username,
                password: password,
                notes: notes,
                totpSecret: totp,
                customFields: customFields,
                tags: tags,
                favorite: favorite,
                passwordHistory: history,
                deleted: deleted
            ).decode(using: encoder, decoder: decoder)
        }

        // Fast path without JSON serialization for standard trials (still exercises concurrent password archiving).
        var cred = Credential(id: id, draft: CredentialDraft(), stamp: creationStamp)
        let priorPasswordCount = rng.nextInt(4)
        for i in 0..<priorPasswordCount {
            let s = Stamp(millis: creationStamp.millis + UInt64(1 + i), counter: UInt32(i), node: nodes[rng.nextInt(nodes.count)])
            cred.apply(CredentialDraft(password: "prev-\(rng.nextInt(50))-\(i)"), stamp: s)
        }
        cred.title = title
        cred.urls = urls
        cred.username = username
        cred.password = password
        cred.notes = notes
        cred.totpSecret = totp
        cred.customFields = customFields
        cred.tags = tags
        cred.favorite = favorite
        cred.deleted = deleted
        return cred
    }

    @Test func crdtAlgebraicLawsAcross500RandomizedTrials() throws {
        var rng = SplitMix64(seed: 0xC0DE_5101_2026_0001)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let nodes = (0..<5).map { _ in rng.nextUUID() }
        let recordID = rng.nextUUID()
        let creation = Stamp(millis: 1_700_000_000_000, counter: 0, node: nodes[0])

        for trial in 0..<520 {
            // Every 5th trial generates oversized (>50) histories with colliding stamps.
            let largeHistory = (trial % 5 == 0)
            let a = try Self.randomCredential(id: recordID, creationStamp: creation, nodes: nodes, rng: &rng,
                                              includeLargeHistory: largeHistory, allowDeleted: true,
                                              encoder: encoder, decoder: decoder)
            let b = try Self.randomCredential(id: recordID, creationStamp: creation, nodes: nodes, rng: &rng,
                                              includeLargeHistory: largeHistory, allowDeleted: true,
                                              encoder: encoder, decoder: decoder)
            let c = try Self.randomCredential(id: recordID, creationStamp: creation, nodes: nodes, rng: &rng,
                                              includeLargeHistory: largeHistory, allowDeleted: true,
                                              encoder: encoder, decoder: decoder)

            // Commutativity: a ⊔ b == b ⊔ a
            let ab = a.merged(with: b)
            let ba = b.merged(with: a)
            #expect(ab == ba, "Commutativity failed on trial \(trial)")

            // Associativity: (a ⊔ b) ⊔ c == a ⊔ (b ⊔ c)
            let ab_c = ab.merged(with: c)
            let a_bc = a.merged(with: b.merged(with: c))
            #expect(ab_c == a_bc, "Associativity failed on trial \(trial)")

            // Idempotence: norm(a) ⊔ norm(a) == norm(a)
            let na = a.merged(with: a)
            #expect(na.merged(with: na) == na, "Idempotence failed on trial \(trial)")
            #expect(ab_c.merged(with: ab_c) == ab_c, "Post-merge idempotence failed on trial \(trial)")

            // Bounded history invariant and tombstone wipe invariant
            #expect(ab_c.passwordHistory.count <= Credential.historyLimit)
            if ab_c.deleted.value {
                #expect(ab_c.title.value.isEmpty)
                #expect(ab_c.urls.value.isEmpty)
                #expect(ab_c.username.value.isEmpty)
                #expect(ab_c.password.value.isEmpty)
                #expect(ab_c.notes.value.isEmpty)
                #expect(ab_c.totpSecret.value.isEmpty)
                #expect(ab_c.customFields.value.isEmpty)
                #expect(ab_c.tags.value.isEmpty)
                #expect(ab_c.favorite.value == false)
                #expect(ab_c.passwordHistory.isEmpty)
            }
        }
    }

    @Test func historyTieBreakingIsDeterministicAt50EntryCap() throws {
        var rng = SplitMix64(seed: 0x71E0_B4EA_1234_5678)
        let id = rng.nextUUID()
        let node = rng.nextUUID()
        let s0 = Stamp(millis: 1000, counter: 0, node: node)
        let tied = Stamp(millis: 2000, counter: 0, node: node)

        // 80 distinct passwords sharing the exact same stamp -> lexicographically smallest 50 must win.
        let entriesA = (0..<45).map { PasswordHistoryEntry(password: String(format: "pw-%03d", $0), stamp: tied) }
        let entriesB = (35..<80).map { PasswordHistoryEntry(password: String(format: "pw-%03d", $0), stamp: tied) }
        let expected = (0..<Credential.historyLimit).map { PasswordHistoryEntry(password: String(format: "pw-%03d", $0), stamp: tied) }

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        func make(_ hist: [PasswordHistoryEntry]) throws -> Credential {
            try RawCredential(
                id: id,
                title: Versioned(value: "Site", stamp: s0),
                urls: Versioned(value: [], stamp: s0),
                username: Versioned(value: "alice", stamp: s0),
                password: Versioned(value: "current", stamp: s0),
                notes: Versioned(value: "", stamp: s0),
                totpSecret: Versioned(value: "", stamp: s0),
                customFields: Versioned(value: [], stamp: s0),
                tags: Versioned(value: [], stamp: s0),
                favorite: Versioned(value: false, stamp: s0),
                passwordHistory: hist,
                deleted: Versioned(value: false, stamp: s0)
            ).decode(using: encoder, decoder: decoder)
        }

        let a = try make(entriesA)
        let b = try make(entriesB)
        let ab = a.merged(with: b)
        let ba = b.merged(with: a)
        #expect(ab == ba)
        #expect(ab.passwordHistory == expected)
    }

    @Test func firstSeenRemoteDirtyTombstoneIsWipedAndOversizedHistoryIsCapped() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let vault = try UnlockedVault.create(password: "pw", kdf: minimalTestKDF())
        let node = UUID()
        let s1 = Stamp(millis: 5_000, counter: 0, node: node)
        let s2 = Stamp(millis: 6_000, counter: 0, node: node)

        // 1) First-seen remote tombstone that still carries secret values.
        let dirtyTombstoneID = UUID()
        let dirtyTombstone = try RawCredential(
            id: dirtyTombstoneID,
            title: Versioned(value: "Secret Bank", stamp: s1),
            urls: Versioned(value: ["https://bank.example"], stamp: s1),
            username: Versioned(value: "alice", stamp: s1),
            password: Versioned(value: "top-secret-password", stamp: s1),
            notes: Versioned(value: "recovery phrase", stamp: s1),
            totpSecret: Versioned(value: "JBSWY3DPEHPK3PXP", stamp: s1),
            customFields: Versioned(value: [CustomField(name: "PIN", value: "9999", isSecret: true)], stamp: s1),
            tags: Versioned(value: ["finance"], stamp: s1),
            favorite: Versioned(value: true, stamp: s1),
            passwordHistory: [PasswordHistoryEntry(password: "older-secret", stamp: s1)],
            deleted: Versioned(value: true, stamp: s2)
        ).decode(using: encoder, decoder: decoder)

        let changedTombstone = vault.merge([dirtyTombstone])
        #expect(changedTombstone == [dirtyTombstoneID])
        #expect(vault[dirtyTombstoneID] == nil)
        let storedTombstone = try #require(vault.changes(since: 0).first(where: { $0.id == dirtyTombstoneID }))
        #expect(storedTombstone.deleted.value == true)
        #expect(storedTombstone.title.value.isEmpty)
        #expect(storedTombstone.urls.value.isEmpty)
        #expect(storedTombstone.username.value.isEmpty)
        #expect(storedTombstone.password.value.isEmpty)
        #expect(storedTombstone.notes.value.isEmpty)
        #expect(storedTombstone.totpSecret.value.isEmpty)
        #expect(storedTombstone.customFields.value.isEmpty)
        #expect(storedTombstone.tags.value.isEmpty)
        #expect(storedTombstone.favorite.value == false)
        #expect(storedTombstone.passwordHistory.isEmpty)

        // Re-merging the same dirty tombstone must be a no-op.
        #expect(vault.merge([dirtyTombstone]).isEmpty)

        // 2) First-seen live remote record with 75 unsorted/duplicate history entries (including ties).
        let bloatedID = UUID()
        var bloatedHistory: [PasswordHistoryEntry] = []
        for i in 0..<75 {
            let stamp = Stamp(millis: UInt64(10_000 + (i / 2)), counter: 0, node: node)
            bloatedHistory.append(PasswordHistoryEntry(password: String(format: "old-%03d", i), stamp: stamp))
        }
        bloatedHistory.append(bloatedHistory[0]) // duplicate

        let bloated = try RawCredential(
            id: bloatedID,
            title: Versioned(value: "App", stamp: s1),
            urls: Versioned(value: ["https://app.example"], stamp: s1),
            username: Versioned(value: "bob", stamp: s1),
            password: Versioned(value: "current", stamp: s2),
            notes: Versioned(value: "", stamp: s1),
            totpSecret: Versioned(value: "", stamp: s1),
            customFields: Versioned(value: [], stamp: s1),
            tags: Versioned(value: [], stamp: s1),
            favorite: Versioned(value: false, stamp: s1),
            passwordHistory: bloatedHistory,
            deleted: Versioned(value: false, stamp: s1)
        ).decode(using: encoder, decoder: decoder)

        let changedBloated = vault.merge([bloated])
        #expect(changedBloated == [bloatedID])
        let storedBloated = try #require(vault[bloatedID])
        #expect(storedBloated.passwordHistory.count == Credential.historyLimit)
        #expect(Set(storedBloated.passwordHistory).count == Credential.historyLimit)
        // Verify newest-first + deterministic password tie-breaker ordering.
        for pair in zip(storedBloated.passwordHistory, storedBloated.passwordHistory.dropFirst()) {
            let ordered = pair.0.stamp != pair.1.stamp ? pair.0.stamp > pair.1.stamp : pair.0.password < pair.1.password
            #expect(ordered)
        }
    }

    @Test func fiveReplicaRandomTopologyGossipConverges() throws {
        var rng = SplitMix64(seed: 0x5EED_6055_1005)
        let root = try UnlockedVault.create(password: "mesh-pass", kdf: minimalTestKDF())
        let replicas = [root] + (0..<4).map { _ in UnlockedVault.join(root.identity) }

        var knownIDs: [UUID] = []
        // Seed initial credentials on different replicas.
        for i in 0..<10 {
            let r = replicas[i % replicas.count]
            let c = r.add(CredentialDraft(title: "Init-\(i)", urls: ["https://s\(i).example"],
                                          username: "user\(i)", password: "p0-\(i)"))
            knownIDs.append(c.id)
        }

        // Perform 120 interleaved local mutations and random-topology pairwise gossip rounds.
        for step in 0..<120 {
            let r = replicas[rng.nextInt(replicas.count)]
            switch rng.nextInt(4) {
            case 0:
                let c = r.add(CredentialDraft(title: "Added-\(step)", username: "u\(step)", password: "pw-\(step)"))
                knownIDs.append(c.id)
            case 1:
                if let id = knownIDs.isEmpty ? nil : knownIDs[rng.nextInt(knownIDs.count)],
                   let existing = r[id] {
                    var draft = CredentialDraft(existing)
                    switch rng.nextInt(4) {
                    case 0: draft.password = "rot-\(step)-\(rng.nextInt(999))"
                    case 1: draft.notes = "note-\(step)"
                    case 2: draft.favorite.toggle()
                    default: draft.title = "Title-\(step)"
                    }
                    try r.update(id, to: draft)
                }
            case 2:
                if let id = knownIDs.isEmpty ? nil : knownIDs[rng.nextInt(knownIDs.count)],
                   r[id] != nil, rng.nextInt(4) == 0 {
                    try r.delete(id)
                }
            default:
                let a = replicas[rng.nextInt(replicas.count)]
                let b = replicas[rng.nextInt(replicas.count)]
                if a !== b {
                    let fromA = a.changes(since: 0)
                    let fromB = b.changes(since: 0)
                    b.merge(fromA)
                    a.merge(fromB)
                }
            }
        }

        // Final ring gossip (two passes ensure full transitive dissemination across all 5 replicas).
        for _ in 0..<2 {
            for i in 0..<replicas.count {
                let next = (i + 1) % replicas.count
                let fromI = replicas[i].changes(since: 0)
                let fromNext = replicas[next].changes(since: 0)
                replicas[next].merge(fromI)
                replicas[i].merge(fromNext)
            }
        }

        let baselineRecords = replicas[0].changes(since: 0).sorted { $0.id.uuidString < $1.id.uuidString }
        let baselineLive = replicas[0].credentials
        #expect(!baselineRecords.isEmpty)

        for idx in 1..<replicas.count {
            let replicaRecords = replicas[idx].changes(since: 0).sorted { $0.id.uuidString < $1.id.uuidString }
            #expect(replicaRecords == baselineRecords, "Replica \(idx) diverged on full record set")
            #expect(replicas[idx].credentials == baselineLive, "Replica \(idx) diverged on live credentials")
            // Repeat sync must be idempotent.
            #expect(replicas[idx].merge(baselineRecords).isEmpty)
        }
    }

    @Test func hybridClockRolloverSaturationAndMonotonicity() {
        let localNode = UUID()
        let peerNode = UUID()

        // 1) Counter rollover at UInt32.max advances millis by 1 and resets counter to 0.
        var rolloverClock = HybridClock(node: localNode)
        rolloverClock.observe(Stamp(millis: 50_000, counter: UInt32.max, node: peerNode))
        let s1 = rolloverClock.now(wallMillis: 50_000)
        #expect(s1.millis == 50_001 && s1.counter == 0 && s1.node == localNode)
        let s2 = rolloverClock.now(wallMillis: 49_999)
        #expect(s2.millis == 50_001 && s2.counter == 1)

        // 2) Saturation at (UInt64.max, UInt32.max) never overflows or traps.
        var satClock = HybridClock(node: localNode)
        satClock.observe(Stamp(millis: UInt64.max, counter: UInt32.max, node: peerNode))
        let sat1 = satClock.now(wallMillis: 0)
        let sat2 = satClock.now(wallMillis: UInt64.max)
        #expect(sat1.millis == UInt64.max && sat1.counter == UInt32.max)
        #expect(sat2.millis == UInt64.max && sat2.counter == UInt32.max)

        // 3) Default wall-clock call works without trapping.
        var wallClock = HybridClock(node: localNode)
        let w1 = wallClock.now()
        let w2 = wallClock.now()
        #expect(w2 > w1)

        // 4) 10,000-step strict monotonicity under erratic wall clock jumps and peer observations.
        var rng = SplitMix64(seed: 0xC10C_1000_0001)
        var monoClock = HybridClock(node: localNode)
        var previous = monoClock.now(wallMillis: 1_000)
        for _ in 0..<10_000 {
            if rng.nextInt(10) == 0 {
                // Inject peer observation (sometimes near UInt32.max to force rollovers).
                let peerMillis = previous.millis &+ UInt64(rng.nextInt(5))
                let peerCounter: UInt32 = (rng.nextInt(20) == 0) ? (UInt32.max - 1) : UInt32(rng.nextInt(8))
                monoClock.observe(Stamp(millis: peerMillis, counter: peerCounter, node: peerNode))
            }
            let wall: UInt64 = switch rng.nextInt(4) {
            case 0: 0 // clock reset to epoch
            case 1: previous.millis > 10 ? previous.millis - UInt64(rng.nextInt(10)) : 0 // backward jump
            case 2: previous.millis // frozen wall clock
            default: previous.millis + UInt64(rng.nextInt(25)) // forward jump
            }
            let current = monoClock.now(wallMillis: wall)
            #expect(current > previous, "Clock failed strict monotonicity")
            previous = current
        }
    }
}

// MARK: - Crypto Envelope Fuzzing & KDF Bounds Suite

@Suite struct CryptoEnvelopeFuzzTests {
    @Test func envelopeFuzzing200PlusMutationsZeroArgon2InLoop() throws {
        // Single Argon2id invocation for the entire fuzz test via minimal 8 KiB / t=1 / p=1 KDF.
        let fixture = try UnlockedVault.create(password: "fuzz-master", kdf: minimalTestKDF())
        let c1 = fixture.add(CredentialDraft(title: "Alpha", urls: ["https://alpha.example"], username: "a", password: "p1"))
        let c2 = fixture.add(CredentialDraft(title: "Beta", urls: ["https://beta.example"], username: "b", password: "p2"))
        _ = fixture.add(CredentialDraft(title: "Gamma", urls: ["https://gamma.example"], username: "c", password: "p3"))
        let baseData = try fixture.serialized()
        let vaultKey = fixture.vaultKeyData
        let baseFile = try JSONDecoder().decode(VaultFile.self, from: baseData)

        // Baseline sanity check.
        let opened = try UnlockedVault.open(baseData, vaultKey: vaultKey)
        #expect(opened[c1.id] == c1 && opened[c2.id] == c2)

        var rng = SplitMix64(seed: 0xF022_C410_2026)
        var mutationCount = 0

        // 1) 40 byte truncations & garbage envelopes.
        for i in 0..<40 {
            let truncated: Data
            if i == 0 {
                truncated = Data()
            } else if i == 1 {
                truncated = Data("{}".utf8)
            } else if i == 2 {
                truncated = rng.nextBytes(128)
            } else {
                let cut = max(1, rng.nextInt(baseData.count))
                truncated = baseData.prefix(cut)
            }
            #expect(throws: VaultError.wrongPasswordOrCorrupted) {
                try UnlockedVault.open(truncated, vaultKey: vaultKey)
            }
            mutationCount += 1
        }

        // 2) 60 bit-flips in sealed record ciphertexts, keyCheck, and passwordKey fields.
        for i in 0..<60 {
            var file = baseFile
            switch i % 4 {
            case 0:
                let idx = rng.nextInt(file.keyCheck.count)
                file.keyCheck[idx] ^= UInt8(1 << rng.nextInt(8))
            case 1:
                let idx = rng.nextInt(file.passwordKey.value.sealed.count)
                file.passwordKey.value.sealed[idx] ^= UInt8(1 << rng.nextInt(8))
            case 2:
                let idx = rng.nextInt(file.passwordKey.value.tag.count)
                file.passwordKey.value.tag[idx] ^= UInt8(1 << rng.nextInt(8))
            default:
                let rIdx = rng.nextInt(file.records.count)
                let bIdx = rng.nextInt(file.records[rIdx].box.count)
                file.records[rIdx].box[bIdx] ^= UInt8(1 << rng.nextInt(8))
            }
            let encoded = try JSONEncoder().encode(file)
            #expect(throws: VaultError.wrongPasswordOrCorrupted) {
                try UnlockedVault.open(encoded, vaultKey: vaultKey)
            }
            mutationCount += 1
        }

        // 3) 40 AAD swaps, record-ID tampering, vaultID tampering, and cross-vault record injection.
        let otherKey = SymmetricKey(data: vaultKey)
        for i in 0..<40 {
            var file = baseFile
            switch i % 5 {
            case 0:
                // Swap ciphertext boxes between two records.
                let a = i % file.records.count
                let b = (a + 1) % file.records.count
                (file.records[a].box, file.records[b].box) = (file.records[b].box, file.records[a].box)
            case 1:
                // Mutate a record's outer id without re-sealing.
                file.records[i % file.records.count].id = rng.nextUUID()
            case 2:
                // Mutate vaultID (breaks keyCheck, passwordKey HMAC, and record AAD).
                file.vaultID = rng.nextUUID()
            case 3:
                // Tamper with passwordKey KDF params (must fail HMAC authenticity check!).
                file.passwordKey.value.kdf.iterations &+= 1
            default:
                // Seal a record with a mismatched inner credential.id vs outer SealedRecord.id.
                let fakeID = rng.nextUUID()
                let plain = try JSONEncoder.canonical.encode(c1) // inner id == c1.id != fakeID
                let badBox = try AES.GCM.seal(plain, using: otherKey,
                                              authenticating: SealedRecord.aad(vaultID: file.vaultID, recordID: fakeID)).combined!
                file.records.append(SealedRecord(id: fakeID, sequence: 99, box: badBox))
            }
            let encoded = try JSONEncoder().encode(file)
            #expect(throws: VaultError.wrongPasswordOrCorrupted) {
                try UnlockedVault.open(encoded, vaultKey: vaultKey)
            }
            mutationCount += 1
        }

        // 4) 30 duplicate SealedRecord.id rejections (both identical duplicates and re-sealed duplicates).
        for i in 0..<30 {
            var file = baseFile
            let target = file.records[i % file.records.count]
            if i % 2 == 0 {
                file.records.append(target)
            } else {
                // Distinct valid AES-GCM ciphertext for the exact same record ID.
                let cred = (i % 3 == 0) ? c1 : c2
                let resealed = try SealedRecord.seal(cred, sequence: 999, vaultID: file.vaultID, key: otherKey)
                file.records.append(resealed)
            }
            let encoded = try JSONEncoder().encode(file)
            #expect(throws: VaultError.wrongPasswordOrCorrupted) {
                try UnlockedVault.open(encoded, vaultKey: vaultKey)
            }
            mutationCount += 1
        }

        // 5) 20 unsupported format version rejections.
        let badFormats = [-100, -1, 0, 2, 3, 7, 42, 99, 255, 1024, Int.max, Int.min, 10, 11, 12, 13, 14, 15, 16, 17]
        for format in badFormats {
            var file = baseFile
            file.format = format
            let encoded = try JSONEncoder().encode(file)
            #expect(throws: VaultError.unsupportedFormat(format)) {
                try UnlockedVault.open(encoded, vaultKey: vaultKey)
            }
            mutationCount += 1
        }

        // 6) 30 bad vault key lengths and wrong 32-byte keys.
        let keyLengths = [0, 1, 7, 8, 15, 16, 24, 31, 33, 48, 64, 128]
        for len in keyLengths {
            let badKey = rng.nextBytes(len)
            #expect(throws: VaultError.wrongPasswordOrCorrupted) {
                try UnlockedVault.open(baseData, vaultKey: badKey)
            }
            mutationCount += 1
        }
        for _ in 0..<18 {
            let wrongKey = rng.nextBytes(32)
            if wrongKey != vaultKey {
                #expect(throws: VaultError.wrongPasswordOrCorrupted) {
                    try UnlockedVault.open(baseData, vaultKey: wrongKey)
                }
                mutationCount += 1
            }
        }

        #expect(mutationCount >= 220)
    }

    @Test func kdfParamsLowerAndUpperBoundsAreEnforcedSafely() throws {
        let validSalt = Data(repeating: 0x42, count: 16)
        let minSalt = Data(repeating: 0x42, count: 8)

        // All invalid lower/upper/overflow bounds must throw `.unsupportedKDF` before calling Argon2id.
        let rejected: [KDFParams] = [
            // Lower bounds
            KDFParams(memoryKiB: 0, iterations: 1, parallelism: 1, salt: validSalt),
            KDFParams(memoryKiB: 7, iterations: 1, parallelism: 1, salt: validSalt),
            KDFParams(memoryKiB: 8, iterations: 0, parallelism: 1, salt: validSalt),
            KDFParams(memoryKiB: 8, iterations: 1, parallelism: 0, salt: validSalt),
            KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data()),
            KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 7)),
            // memoryKiB < 8 * parallelism
            KDFParams(memoryKiB: 8, iterations: 1, parallelism: 2, salt: validSalt),
            KDFParams(memoryKiB: 15, iterations: 1, parallelism: 2, salt: validSalt),
            KDFParams(memoryKiB: 31, iterations: 1, parallelism: 4, salt: validSalt),
            KDFParams(memoryKiB: 127, iterations: 1, parallelism: 16, salt: validSalt),
            // Upper bounds & UInt32 multiplication overflow traps on `8 * parallelism`
            KDFParams(memoryKiB: KDFParams.maxMemoryKiB + 1, iterations: 1, parallelism: 1, salt: validSalt),
            KDFParams(memoryKiB: UInt32.max, iterations: 1, parallelism: 1, salt: validSalt),
            KDFParams(memoryKiB: 64, iterations: KDFParams.maxIterations + 1, parallelism: 1, salt: validSalt),
            KDFParams(memoryKiB: 64, iterations: UInt32.max, parallelism: 1, salt: validSalt),
            KDFParams(memoryKiB: 1024, iterations: 1, parallelism: KDFParams.maxParallelism + 1, salt: validSalt),
            KDFParams(memoryKiB: 1024, iterations: 1, parallelism: UInt32.max, salt: validSalt),
            KDFParams(memoryKiB: 1024, iterations: 1, parallelism: (UInt32.max / 8) + 1, salt: validSalt),
            KDFParams(memoryKiB: 64, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: KDFParams.maxSaltBytes + 1)),
        ]

        for params in rejected {
            #expect(throws: VaultError.unsupportedKDF) {
                try params.deriveKey(password: "pw")
            }
        }

        // Exact legal minimums succeed cleanly.
        let minP1 = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: minSalt)
        #expect(try minP1.deriveKey(password: "pw").rawData.count == 32)
        let minP2 = KDFParams(memoryKiB: 16, iterations: 1, parallelism: 2, salt: minSalt)
        #expect(try minP2.deriveKey(password: "pw").rawData.count == 32)
    }
}

// MARK: - RFC 6238 Full Matrix & TOTP Boundary Suite

@Suite struct TOTPBoundaryTests {
    @Test func fullRFC6238AppendixBVectorTable() {
        let secretSHA1 = Data("12345678901234567890".utf8)
        let secretSHA256 = Data("12345678901234567890123456789012".utf8)
        let secretSHA512 = Data("1234567890123456789012345678901234567890123456789012345678901234".utf8)

        let vectors: [(time: TimeInterval, sha1: String, sha256: String, sha512: String)] = [
            (59, "94287082", "46119246", "90693936"),
            (1_111_111_109, "07081804", "68084774", "25091201"),
            (1_111_111_111, "14050471", "67062674", "99943326"),
            (1_234_567_890, "89005924", "91819424", "93441116"),
            (2_000_000_000, "69279037", "90698825", "38618901"),
            (20_000_000_000, "65353130", "77737706", "47863826"),
        ]

        let t1 = TOTP(secret: secretSHA1, algorithm: .sha1, digits: 8, period: 30)
        let t256 = TOTP(secret: secretSHA256, algorithm: .sha256, digits: 8, period: 30)
        let t512 = TOTP(secret: secretSHA512, algorithm: .sha512, digits: 8, period: 30)

        for v in vectors {
            let date = Date(timeIntervalSince1970: v.time)
            #expect(t1.code(at: date) == v.sha1)
            #expect(t256.code(at: date) == v.sha256)
            #expect(t512.code(at: date) == v.sha512)
        }
    }

    @Test func emptySecretsAndMalformedURIsAreRejected() {
        let invalid = [
            "",
            "   ",
            "====",
            "---",
            "otpauth://totp/Example:alice?secret=",
            "otpauth://totp/Example:alice?secret====",
            "otpauth://totp/Example:alice?secret=%20%20",
            "otpauth://totp/Example:alice",
            "otpauth://hotp/Example:alice?secret=JBSWY3DPEHPK3PXP",
            "otpauth://totp/Example:alice?secret=JBSWY3DPEHPK3PXP&period=0",
            "otpauth://totp/Example:alice?secret=JBSWY3DPEHPK3PXP&period=-30",
            "otpauth://totp/Example:alice?secret=JBSWY3DPEHPK3PXP&digits=5",
            "otpauth://totp/Example:alice?secret=JBSWY3DPEHPK3PXP&digits=11",
            "steam://",
            "steam://====",
            "steam://---",
            "steam://INVALID!CHARS",
        ]
        for input in invalid {
            #expect(TOTP(input) == nil, "Expected nil for: \(input)")
        }
    }

    @Test func extremeDatesNonFiniteTimestampsZeroPeriodAndDigitsBoundsNeverTrap() {
        let secret = Data("12345678901234567890".utf8)
        let extremeDates: [Date] = [
            Date(timeIntervalSince1970: .nan),
            Date(timeIntervalSince1970: .infinity),
            Date(timeIntervalSince1970: -.infinity),
            Date(timeIntervalSince1970: -1),
            Date(timeIntervalSince1970: -1e12),
            Date(timeIntervalSince1970: 0),
            Date(timeIntervalSince1970: 29.999),
            Date(timeIntervalSince1970: 1e20),
            .distantPast,
            .distantFuture,
        ]

        // Standard TOTP with out-of-range periods and digits.
        let configs: [(digits: Int, period: Int, expectedLen: Int, expectedMaxRem: Int)] = [
            (0, 30, 1, 30),
            (-5, 30, 1, 30),
            (Int.min, 30, 1, 30),
            (1, 30, 1, 30),
            (6, 0, 6, 1),
            (6, -30, 6, 1),
            (6, Int.min, 6, 1),
            (10, 30, 10, 30),
            (11, 30, 10, 30),
            (999, 60, 10, 60),
            (Int.max, 15, 10, 15),
        ]

        for cfg in configs {
            let totp = TOTP(secret: secret, algorithm: .sha1, digits: cfg.digits, period: cfg.period)
            for date in extremeDates {
                let code = totp.code(at: date)
                #expect(code.count == cfg.expectedLen)
                #expect(code.allSatisfy(\.isASCII) && code.allSatisfy(\.isNumber))
                let rem = totp.remaining(at: date)
                #expect((1...cfg.expectedMaxRem).contains(rem))
            }
        }

        // Steam variant under extreme dates & zero period.
        let steamAlphabet = Set("23456789BCDFGHJKMNPQRTVWXY")
        let steam = TOTP(secret: secret, digits: 5, period: 0, isSteam: true)
        for date in extremeDates {
            let code = steam.code(at: date)
            #expect(code.count == 5 && code.allSatisfy { steamAlphabet.contains($0) })
            #expect(steam.remaining(at: date) == 1)
        }
    }
}

// MARK: - Adversarial Parser & Rule Fuzzing Suite

@Suite struct AdversarialParserFuzzTests {
    @Test func base32RFC4648AndAdversarialInputs() {
        let vectors: [(String, String)] = [
            ("", ""),
            ("MY======", "f"),
            ("MZXQ====", "fo"),
            ("MZXW6===", "foo"),
            ("MZXW6YQ=", "foob"),
            ("MZXW6YTB", "fooba"),
            ("MZXW6YTBOI======", "foobar"),
            ("mzxw-6ytb oi====", "foobar"),
        ]
        for (encoded, expected) in vectors {
            #expect(Base32.decode(encoded) == Data(expected.utf8))
        }

        let invalid = [
            "0", "1", "8", "9", "JBSW03DP", "JBSW13DP", "JBSW83DP", "JBSW93DP",
            "hello\u{0000}world", "🔑🔐", "MZXW6\nYTB", String(repeating: "!", count: 2048),
        ]
        for bad in invalid {
            #expect(Base32.decode(bad) == nil)
        }

        // Deterministic random byte-alphabet fuzz (100 trials).
        var rng = SplitMix64(seed: 0xBA5E_3200_1111)
        let validAlphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz234567 -=")
        for _ in 0..<100 {
            let len = rng.nextInt(128)
            let s = String((0..<len).map { _ in validAlphabet[rng.nextInt(validAlphabet.count)] })
            #expect(Base32.decode(s) != nil)
        }
    }

    @Test func pasteParserAdversarialCorpusNeverCrashes() {
        let adversarial: [String] = [
            "",
            "   \n\t\r\n   ",
            String(repeating: ":", count: 1024),
            String(repeating: "user: a pass: b ", count: 100),
            String(repeating: "x", count: 8192),
            "otpauth://totp/Example:user?secret=\nuser: alice\npass: s3cret",
            "steam://\nuser: alice",
            "user: \u{0000}\u{202E}rtl-text\npassword: 🔑🔐\u{0301}",
            ":::::\n=====\n\t\t\t\n| | | |",
            "a:b:c:d\ne:f:g:h\ni:j:k:l",
            "https://[::1]:8443/login\r\nuser\talice\r\npass\tsecret\r\n",
            "Note: line1\nNote: line2\nTitle: " + String(repeating: "A", count: 500),
        ]

        for input in adversarial {
            let drafts = PasteParser.parse(input)
            for draft in drafts {
                #expect(!draft.isEmpty)
            }
        }

        // 100 deterministic fuzz strings combining labels, delimiters, URLs, and Unicode.
        var rng = SplitMix64(seed: 0xAA57_E9A4_0001)
        let tokens = ["user:", "pass=", "url:", "2fa:", "title:", "otpauth://totp/x?secret=",
                      "https://a.example", "a@b.co", " | ", " / ", "\n", "\r\n", "\t", " ", "🔑", ""]
        for _ in 0..<100 {
            let parts = (0..<(1 + rng.nextInt(15))).map { _ in tokens[rng.nextInt(tokens.count)] }
            let drafts = PasteParser.parse(parts.joined())
            for draft in drafts {
                #expect(!draft.isEmpty)
            }
        }
    }

    @Test func urlMatcherPhishingAndAdversarialCorpus() {
        // Phishing, downgrade, port-mismatch, and non-HTTP schemes must NEVER match.
        let rejectedPairs: [(saved: String, requested: String)] = [
            ("https://example.com", "https://example.com.evil.io"),
            ("https://example.com", "https://notexample.com"),
            ("https://example.com", "http://example.com"),
            ("https://example.com", "https://example.com:8443"),
            ("https://example.com:8443", "https://example.com"),
            ("https://example.com", "https://example.com@evil.io"),
            ("https://example.com", "https://evil.io/https://example.com"),
            ("https://example.com", "javascript://example.com/%0aalert(1)"),
            ("https://example.com", "ftp://example.com"),
            ("https://example.com", "data:text/html,https://example.com"),
            ("https://example.com", ""),
            ("https://example.com", "   "),
            ("https://example.com", "https://"),
            ("https://example.com", "https://example.com\u{0000}.evil.io"),
            ("https://sub.example.com", "https://example.com"),
            ("https://a.example.com", "https://b.example.com"),
        ]
        for pair in rejectedPairs {
            #expect(URLMatcher.match(saved: pair.saved, requested: pair.requested) == nil,
                    "Unexpected match for saved=\(pair.saved) requested=\(pair.requested)")
        }

        // Canonical valid matches.
        #expect(URLMatcher.match(saved: "https://www.Example.com:443/login", requested: "https://example.com.") == .exact)
        #expect(URLMatcher.match(saved: "http://example.com:80", requested: "https://example.com") == .exact)
        #expect(URLMatcher.match(saved: "https://example.com", requested: "https://app.sub.example.com") == .subdomain)

        // Adversarial garbage strings never crash `URLMatcher.site`.
        let garbage = ["", "://", "http://:80", "https://[bad", String(repeating: "a.", count: 1000), "\u{0000}\u{FFFF}"]
        for g in garbage {
            _ = URLMatcher.site(g)
        }
    }

    @Test func passwordRulesAdversarialCorpusAndGenerationInvariants() throws {
        let adversarialRules: [String] = [
            "",
            ";;;:::;;;",
            "required: [abc",
            "required: [[[abc]]]; allowed: []",
            "minlength: 99999999999999999999999999999; maxlength: -10; max-consecutive: 0",
            "minlength: 30; maxlength: 10; required: lower; required: upper",
            "required: unknown-class; allowed: [a\u{0000}b🔑c]",
            "required: lower, upper, digit, special; minlength: 12; maxlength: 24; max-consecutive: 2;",
            "REQUIRED: UPPER; ALLOWED: [0123456789]]; MAXLENGTH: 16; MAX-CONSECUTIVE: 1;",
            String(repeating: "required: lower; ", count: 200),
        ]

        var rng = SplitMix64(seed: 0x9A55_401E_2026)
        for ruleText in adversarialRules {
            let parsed = PasswordRules(parsing: ruleText)
            let opts = parsed.options(preferredLength: 16)
            // Either generates a valid password matching options or throws a clean typed Failure.
            if let pw = try? PasswordGenerator.password(opts, using: &rng) {
                #expect(pw.count == opts.length)
                let present = Set(pw)
                for req in opts.required {
                    #expect(!Set(req).isDisjoint(with: present))
                }
                if let maxRun = opts.maxConsecutive {
                    var run = 0
                    var prev: Character?
                    for ch in pw {
                        run = (ch == prev) ? run + 1 : 1
                        prev = ch
                        #expect(run <= maxRun)
                    }
                }
            }
        }
    }
}
