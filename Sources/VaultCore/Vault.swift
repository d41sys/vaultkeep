import CryptoKit
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// On-disk layout. Only record ids, the record count, change counters and the clock are readable
/// without the key; every credential field is inside an AES-GCM box.
struct VaultFile: Codable {
    static let currentFormat = 1
    var format: Int
    var vaultID: UUID
    var passwordKey: Versioned<PasswordWrappedKey>
    var clock: HybridClock
    var sequence: UInt64
    var keyCheck: Data
    var records: [SealedRecord]
}

/// Lightweight header decoded by `vaultID(in:)` without decoding or base64-parsing `records`.
private struct VaultHeader: Decodable {
    let format: Int
    let vaultID: UUID

    private enum CodingKeys: String, CodingKey {
        case format, vaultID, passwordKey, clock, sequence, keyCheck, records
    }

    private static let requiredV1Keys: [CodingKeys] = [
        .passwordKey, .clock, .sequence, .keyCheck, .records
    ]

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        format = try container.decode(Int.self, forKey: .format)
        vaultID = try container.decode(UUID.self, forKey: .vaultID)
        if format == VaultFile.currentFormat {
            for key in Self.requiredV1Keys {
                guard container.contains(key),
                      !((try? container.decodeNil(forKey: key)) ?? false) else {
                    throw VaultError.wrongPasswordOrCorrupted
                }
            }
        }
    }
}

/// What a new device needs to join an existing vault. Only ever sent over a paired, encrypted channel.
public struct VaultIdentity: Codable, Sendable {
    public var vaultID: UUID
    public var vaultKey: Data
    public var passwordKey: Versioned<PasswordWrappedKey>
}

/// A decrypted vault held in memory. Mutations stamp each changed field with this device's clock.
public final class UnlockedVault {
    public let vaultID: UUID
    private let key: SymmetricKey
    public private(set) var passwordKey: Versioned<PasswordWrappedKey>
    private var clock: HybridClock
    private var records: [UUID: Credential]
    private var recordSequence: [UUID: UInt64]
    private var cachedCredentials: [Credential]?

    private init(vaultID: UUID, key: SymmetricKey, passwordKey: Versioned<PasswordWrappedKey>,
                 clock: HybridClock, records: [UUID: Credential], recordSequence: [UUID: UInt64], sequence: UInt64) {
        self.vaultID = vaultID; self.key = key; self.passwordKey = passwordKey
        self.clock = clock; self.records = records; self.recordSequence = recordSequence; self.sequence = sequence
    }

    // MARK: Lifecycle

    public static func create(password: String, kdf: KDFParams = .standard()) throws -> UnlockedVault {
        let key = SymmetricKey(size: .bits256)
        let vaultID = UUID()
        var clock = HybridClock()
        let stamp = clock.now()
        let wrapped = Versioned(value: try PasswordWrappedKey.wrap(key, password: password, kdf: kdf,
                                                                   vaultID: vaultID, stamp: stamp), stamp: stamp)
        return UnlockedVault(vaultID: vaultID, key: key, passwordKey: wrapped, clock: clock,
                             records: [:], recordSequence: [:], sequence: 0)
    }

    /// An empty replica of a paired device's vault, with this device's own clock node. Records arrive by sync.
    public static func join(_ identity: VaultIdentity) -> UnlockedVault {
        var clock = HybridClock()
        clock.observe(identity.passwordKey.stamp)
        return UnlockedVault(vaultID: identity.vaultID, key: SymmetricKey(data: identity.vaultKey),
                             passwordKey: identity.passwordKey, clock: clock,
                             records: [:], recordSequence: [:], sequence: 0)
    }

    public var identity: VaultIdentity {
        VaultIdentity(vaultID: vaultID, vaultKey: key.rawData, passwordKey: passwordKey)
    }

    public static func open(_ data: Data, password: String) throws -> UnlockedVault {
        let file = try decodeFile(data)
        return try open(file, key: file.passwordKey.value.unwrap(password: password))
    }

    /// Unlock with the raw vault key, e.g. one released from the Keychain by Face ID / Touch ID.
    public static func open(_ data: Data, vaultKey: Data) throws -> UnlockedVault {
        try open(decodeFile(data), key: SymmetricKey(data: vaultKey))
    }

    /// The vault id is stored in clear in the file header, so it is known while locked.
    public static func vaultID(in data: Data) throws -> UUID {
        let header: VaultHeader
        do { header = try JSONDecoder().decode(VaultHeader.self, from: data) } catch {
            throw VaultError.wrongPasswordOrCorrupted
        }
        guard header.format == VaultFile.currentFormat else { throw VaultError.unsupportedFormat(header.format) }
        return header.vaultID
    }

    /// Merges another copy of this vault (the file as another process, e.g. the AutoFill extension, last wrote
    /// it) into memory. Returns ids whose local state changed. Throws if `data` is another vault or does not decrypt.
    ///
    /// Afterwards the change counter continues from the higher of the two copies, and every record whose content
    /// differs from the other copy is renumbered above it, so a peer that already pulled up to the other copy's
    /// counter still receives this process's unsaved changes.
    @discardableResult
    public func absorb(_ data: Data) throws -> Set<UUID> {
        let file = try Self.decodeFile(data)
        guard file.vaultID == vaultID else { throw VaultError.wrongPasswordOrCorrupted }
        let other = try Self.open(file, key: key)
        mergePasswordKey(other.passwordKey)
        let changed = merge(Array(other.records.values))
        sequence = max(sequence, other.sequence)
        for (id, credential) in records {
            if other.records[id] == credential, let s = other.recordSequence[id] {
                recordSequence[id] = s
            } else {
                store(credential)
            }
        }
        return changed
    }

    private static func decodeFile(_ data: Data) throws -> VaultFile {
        let file: VaultFile
        do { file = try JSONDecoder().decode(VaultFile.self, from: data) } catch {
            throw VaultError.wrongPasswordOrCorrupted
        }
        guard file.format == VaultFile.currentFormat else { throw VaultError.unsupportedFormat(file.format) }
        return file
    }

    private static func open(_ file: VaultFile, key: SymmetricKey) throws -> UnlockedVault {
        try KeyCheck.verify(file.keyCheck, vaultID: file.vaultID, key: key)
        guard file.passwordKey.value.isAuthentic(vaultKey: key, vaultID: file.vaultID, stamp: file.passwordKey.stamp)
        else { throw VaultError.wrongPasswordOrCorrupted }
        var records: [UUID: Credential] = [:]
        var sequences: [UUID: UInt64] = [:]
        records.reserveCapacity(file.records.count)
        sequences.reserveCapacity(file.records.count)
        let aadPrefix = SealedRecord.aadPrefix(vaultID: file.vaultID)
        let decoder = JSONDecoder()
        for sealed in file.records {
            records[sealed.id] = try sealed.open(aadPrefix: aadPrefix, key: key, decoder: decoder)
            sequences[sealed.id] = sealed.sequence
        }
        return UnlockedVault(vaultID: file.vaultID, key: key, passwordKey: file.passwordKey,
                             clock: HybridClock(continuing: file.clock),
                             records: records, recordSequence: sequences, sequence: file.sequence)
    }

    public func serialized() throws -> Data {
        let encoder = JSONEncoder.canonical
        let aadPrefix = SealedRecord.aadPrefix(vaultID: vaultID)
        let sorted = records.values.sorted { Self.uuidLessThan($0.id, $1.id) }
        var sealed: [SealedRecord] = []
        sealed.reserveCapacity(sorted.count)
        for credential in sorted {
            sealed.append(try SealedRecord.seal(credential, sequence: recordSequence[credential.id] ?? 0,
                                                aadPrefix: aadPrefix, key: key, encoder: encoder))
        }
        let file = VaultFile(format: VaultFile.currentFormat, vaultID: vaultID, passwordKey: passwordKey,
                             clock: clock, sequence: sequence, keyCheck: try KeyCheck.make(vaultID: vaultID, key: key),
                             records: sealed)
        return try encoder.encode(file)
    }

    static func uuidLessThan(_ a: UUID, _ b: UUID) -> Bool {
        withUnsafeBytes(of: a.uuid) { ap in
            withUnsafeBytes(of: b.uuid) { bp in
                memcmp(ap.baseAddress!, bp.baseAddress!, 16) < 0
            }
        }
    }

    /// Raw vault key, for storing in a biometry-protected Keychain item. Never write it to disk yourself.
    public var vaultKeyData: Data { key.rawData }

    /// Re-wraps the vault key; the new wrapping syncs to paired devices like any other edit.
    public func changePassword(to newPassword: String, kdf: KDFParams = .standard()) throws {
        let stamp = clock.now()
        passwordKey = Versioned(value: try .wrap(key, password: newPassword, kdf: kdf, vaultID: vaultID, stamp: stamp),
                                stamp: stamp)
    }

    /// Adopts a newer master-password wrapping from a peer or another copy of the file. Returns true if it
    /// replaced the local one. A wrapping the holder of the vault key did not make is ignored.
    @discardableResult
    public func mergePasswordKey(_ remote: Versioned<PasswordWrappedKey>) -> Bool {
        guard remote.value.isAuthentic(vaultKey: key, vaultID: vaultID, stamp: remote.stamp) else { return false }
        clock.observe(remote.stamp)
        let merged = passwordKey.merged(with: remote)
        defer { passwordKey = merged }
        return merged != passwordKey
    }

    // MARK: Credentials

    /// Live (not deleted) credentials, sorted by title.
    public var credentials: [Credential] {
        if let cached = cachedCredentials { return cached }
        let sorted = records.values.filter { !$0.deleted.value }
            .sorted { $0.title.value.localizedStandardCompare($1.title.value) == .orderedAscending }
        cachedCredentials = sorted
        return sorted
    }

    public subscript(id: UUID) -> Credential? { records[id].flatMap { $0.deleted.value ? nil : $0 } }

    @discardableResult
    public func add(_ draft: CredentialDraft) -> Credential {
        let c = Credential(id: UUID(), draft: draft, stamp: clock.now())
        store(c)
        return c
    }

    /// Stamps only the fields whose value changed, so concurrent edits to different fields both survive a merge.
    /// A replaced password moves to the record's password history.
    public func update(_ id: UUID, to draft: CredentialDraft) throws {
        guard var c = self[id] else { throw VaultError.unknownRecord(id) }
        c.apply(draft, stamp: clock.now())
        if c != records[id] { store(c) }
    }

    /// Tombstones the record and wipes its secrets; the tombstone syncs to other devices.
    public func delete(_ id: UUID) throws {
        guard var c = self[id] else { throw VaultError.unknownRecord(id) }
        c.markDeleted(stamp: clock.now())
        store(c)
    }

    private func store(_ c: Credential) {
        records[c.id] = c
        sequence += 1
        recordSequence[c.id] = sequence
        cachedCredentials = nil
    }

    // MARK: Sync

    /// Local change counter. Every add, edit, delete or merge that changes a record raises it.
    /// Peers remember the last value they pulled and ask only for newer changes, which also relays
    /// changes this device received from a third device.
    public private(set) var sequence: UInt64

    /// Records (including tombstones) changed locally after `sequence`; pass 0 for everything.
    public func changes(since sequence: UInt64) -> [Credential] {
        var result: [Credential] = []
        if sequence == 0 {
            result.reserveCapacity(recordSequence.count)
        }
        for (id, seq) in recordSequence where seq > sequence {
            if let credential = records[id] {
                result.append(credential)
            }
        }
        return result
    }

    /// Merges records received from a peer. Returns ids whose local state changed.
    @discardableResult
    public func merge(_ remote: [Credential]) -> Set<UUID> {
        var changed = Set<UUID>()
        for r in remote {
            clock.observe(r.lastModified)
            let merged = records[r.id].map { $0.merged(with: r) } ?? r
            if merged != records[r.id] {
                store(merged)
                changed.insert(r.id)
            }
        }
        return changed
    }
}
