import CryptoKit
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

/// What a new device needs to join an existing vault. Only ever sent over a paired, encrypted channel.
public struct VaultIdentity: Codable, Sendable {
    public var vaultID: UUID
    public var vaultKey: Data
    public var passwordKey: Versioned<PasswordWrappedKey>
}

/// Sendable snapshot of the state needed to verify the current unlock factor(s) and wrap the vault key with
/// updated factor(s) off the main actor.
public struct KeyFileUpdateSnapshot: Sendable {
    public let vaultID: UUID
    public let currentPasswordKey: Versioned<PasswordWrappedKey>
    internal var vaultKeyData: Data
    public let nextStamp: Stamp

    /// Zeroizes this snapshot's copy of the raw vault key bytes.
    public mutating func zeroize() {
        VaultCore.zeroize(&vaultKeyData)
    }
}

/// A decrypted vault held in memory. Mutations stamp each changed field with this device's clock.
public final class UnlockedVault {
    public let vaultID: UUID
    private let key: SymmetricKey
    public private(set) var passwordKey: Versioned<PasswordWrappedKey>
    private var clock: HybridClock
    private var records: [UUID: Credential]
    private var recordSequence: [UUID: UInt64]

    private init(vaultID: UUID, key: SymmetricKey, passwordKey: Versioned<PasswordWrappedKey>,
                 clock: HybridClock, records: [UUID: Credential], recordSequence: [UUID: UInt64], sequence: UInt64) {
        self.vaultID = vaultID; self.key = key; self.passwordKey = passwordKey
        self.clock = clock; self.records = records; self.recordSequence = recordSequence; self.sequence = sequence
    }

    // MARK: Lifecycle

    public static func create(password: String, keyFile: KeyFileSecret? = nil, kdf: KDFParams = .standard()) throws -> UnlockedVault {
        let key = SymmetricKey(size: .bits256)
        let vaultID = UUID()
        var clock = HybridClock()
        let stamp = clock.now()
        let wrapped = Versioned(value: try PasswordWrappedKey.wrap(key, password: password, keyFile: keyFile, kdf: kdf,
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

    public static func open(_ data: Data, password: String, keyFile: KeyFileSecret? = nil) throws -> UnlockedVault {
        let file = try decodeFile(data)
        return try open(file, key: file.passwordKey.value.unwrap(password: password, keyFile: keyFile))
    }

    /// Unlock with the raw vault key, e.g. one released from the Keychain by Face ID / Touch ID.
    public static func open(_ data: Data, vaultKey: Data) throws -> UnlockedVault {
        try open(decodeFile(data), key: SymmetricKey(data: vaultKey))
    }

    /// The vault id is stored in clear in the file header, so it is known while locked.
    public static func vaultID(in data: Data) throws -> UUID {
        try decodeFile(data).vaultID
    }

    /// Whether unlocking with the master password also requires a local key file. Read from the header while locked.
    public static func requiresKeyFile(in data: Data) throws -> Bool {
        let file = try decodeFile(data)
        if file.passwordKey.value.keyFileRequired == false {
            throw VaultError.wrongPasswordOrCorrupted
        }
        return file.passwordKey.value.requiresKeyFile
    }

    public var requiresKeyFile: Bool {
        passwordKey.value.requiresKeyFile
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
        var records: [UUID: Credential] = [:], sequences: [UUID: UInt64] = [:]
        for sealed in file.records {
            records[sealed.id] = try sealed.open(vaultID: file.vaultID, key: key)
            sequences[sealed.id] = sealed.sequence
        }
        return UnlockedVault(vaultID: file.vaultID, key: key, passwordKey: file.passwordKey,
                             clock: HybridClock(continuing: file.clock),
                             records: records, recordSequence: sequences, sequence: file.sequence)
    }

    public func serialized() throws -> Data {
        let sealed = try records.values.sorted { $0.id.uuidString < $1.id.uuidString }
            .map { try SealedRecord.seal($0, sequence: recordSequence[$0.id] ?? 0, vaultID: vaultID, key: key) }
        let file = VaultFile(format: VaultFile.currentFormat, vaultID: vaultID, passwordKey: passwordKey,
                             clock: clock, sequence: sequence, keyCheck: try KeyCheck.make(vaultID: vaultID, key: key),
                             records: sealed)
        return try JSONEncoder.canonical.encode(file)
    }

    /// Raw vault key, for storing in a biometry-protected Keychain item. Never write it to disk yourself.
    public var vaultKeyData: Data { key.rawData }

    /// Re-wraps the vault key; the new wrapping syncs to paired devices like any other edit.
    public func changePassword(to newPassword: String, keyFile: KeyFileSecret? = nil, kdf: KDFParams = .standard()) throws {
        let stamp = clock.now()
        passwordKey = Versioned(value: try .wrap(key, password: newPassword, keyFile: keyFile, kdf: kdf,
                                                 vaultID: vaultID, stamp: stamp),
                                stamp: stamp)
    }

    /// Captures a `Sendable` snapshot and reserves a fresh stamp so password / key-file updates can run Argon2
    /// off the main actor without crossing concurrency domains with `UnlockedVault`.
    public func keyFileUpdateSnapshot() -> KeyFileUpdateSnapshot {
        KeyFileUpdateSnapshot(
            vaultID: vaultID,
            currentPasswordKey: passwordKey,
            vaultKeyData: key.rawData,
            nextStamp: clock.now()
        )
    }

    /// Verifies `currentPassword` (and `currentKeyFile` when required) against `snapshot.currentPasswordKey`,
    /// checks constant-time equality with `snapshot.vaultKeyData`, and returns an authenticated new wrapping at
    /// `snapshot.nextStamp`.
    public static func preparePasswordKeyUpdate(
        snapshot: KeyFileUpdateSnapshot,
        currentPassword: String,
        currentKeyFile: KeyFileSecret? = nil,
        newPassword: String,
        newKeyFile: KeyFileSecret? = nil,
        kdf: KDFParams = .standard()
    ) throws -> Versioned<PasswordWrappedKey> {
        let unwrapped = try snapshot.currentPasswordKey.value.unwrap(password: currentPassword, keyFile: currentKeyFile)
        var unwrappedData = unwrapped.rawData
        defer { zeroize(&unwrappedData) }
        guard constantTimeEquals(unwrappedData, snapshot.vaultKeyData) else {
            throw VaultError.wrongPasswordOrCorrupted
        }
        guard snapshot.currentPasswordKey.value.isAuthentic(
            vaultKey: unwrapped,
            vaultID: snapshot.vaultID,
            stamp: snapshot.currentPasswordKey.stamp
        ) else {
            throw VaultError.wrongPasswordOrCorrupted
        }
        let wrapped = try PasswordWrappedKey.wrap(
            unwrapped,
            password: newPassword,
            keyFile: newKeyFile,
            kdf: kdf,
            vaultID: snapshot.vaultID,
            stamp: snapshot.nextStamp
        )
        return Versioned(value: wrapped, stamp: snapshot.nextStamp)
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
        records.values.filter { !$0.deleted.value }
            .sorted { $0.title.value.localizedStandardCompare($1.title.value) == .orderedAscending }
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
    }

    // MARK: Sync

    /// Local change counter. Every add, edit, delete or merge that changes a record raises it.
    /// Peers remember the last value they pulled and ask only for newer changes, which also relays
    /// changes this device received from a third device.
    public private(set) var sequence: UInt64

    /// Records (including tombstones) changed locally after `sequence`; pass 0 for everything.
    public func changes(since sequence: UInt64) -> [Credential] {
        recordSequence.filter { $0.value > sequence }.compactMap { records[$0.key] }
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
