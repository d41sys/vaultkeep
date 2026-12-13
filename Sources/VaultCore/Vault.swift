import CryptoKit
#if canImport(Darwin)
import Darwin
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

/// What a new device needs to join an existing vault. Only ever sent over a paired, encrypted channel.
public struct VaultIdentity: Codable, Sendable {
    public var vaultID: UUID
    public var vaultKey: Data
    public var passwordKey: Versioned<PasswordWrappedKey>
}

/// Captures everything needed to verify the current master password and wrap the vault key under a new master
/// password off the main actor, zeroizing raw key material immediately after use and on deallocation.
public final class PasswordChangeContext: @unchecked Sendable {
    public let vaultID: UUID
    private let currentPasswordKey: PasswordWrappedKey
    private let nextStamp: Stamp
    private let lock = NSLock()
    private var keyBytes: [UInt8]

    init(vaultID: UUID, currentPasswordKey: PasswordWrappedKey, nextStamp: Stamp, keyBytes: [UInt8]) {
        self.vaultID = vaultID
        self.currentPasswordKey = currentPasswordKey
        self.nextStamp = nextStamp
        self.keyBytes = keyBytes
    }

    deinit {
        zeroizeKeyBytesLocked()
    }

    /// Verifies `current` against the vault's current wrapped key and constant-time key equality, then wraps
    /// the vault key under `new`. Single-use: key material is zeroized on exit regardless of outcome.
    public func verifyAndWrap(current: String, new: String, kdf: KDFParams = .standard()) throws -> Versioned<PasswordWrappedKey> {
        var localKey = lock.withLock { () -> [UInt8] in
            let copy = keyBytes
            zeroizeKeyBytesLocked()
            return copy
        }
        defer {
            localKey.withUnsafeMutableBytes { buf in
                if let base = buf.baseAddress, buf.count > 0 {
                    _ = memset_s(base, buf.count, 0, buf.count)
                }
            }
            localKey.removeAll(keepingCapacity: false)
        }
        guard !localKey.isEmpty else { throw VaultError.wrongPasswordOrCorrupted }

        let unwrapped = try currentPasswordKey.unwrap(password: current)
        let expected = SymmetricKey(data: localKey)
        guard unwrapped == expected else { throw VaultError.wrongPasswordOrCorrupted }

        let wrapped = try PasswordWrappedKey.wrap(expected, password: new, kdf: kdf, vaultID: vaultID, stamp: nextStamp)
        return Versioned(value: wrapped, stamp: nextStamp)
    }

    private func zeroizeKeyBytesLocked() {
        guard !keyBytes.isEmpty else { return }
        keyBytes.withUnsafeMutableBytes { buf in
            if let base = buf.baseAddress, buf.count > 0 {
                _ = memset_s(base, buf.count, 0, buf.count)
            }
        }
        keyBytes.removeAll(keepingCapacity: false)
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
        try decodeFile(data).vaultID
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
    public func changePassword(to newPassword: String, kdf: KDFParams = .standard()) throws {
        let stamp = clock.now()
        passwordKey = Versioned(value: try .wrap(key, password: newPassword, kdf: kdf, vaultID: vaultID, stamp: stamp),
                                stamp: stamp)
    }

    /// Creates a `Sendable` single-use context so master-password verification and Argon2 re-wrapping can run
    /// off the main actor before adopting the resulting wrapping with `adoptPreparedPasswordKey(_:)`.
    public func preparePasswordChange() -> PasswordChangeContext {
        let stamp = clock.now()
        let bytes = key.withUnsafeBytes { Array($0) }
        return PasswordChangeContext(
            vaultID: vaultID,
            currentPasswordKey: passwordKey.value,
            nextStamp: stamp,
            keyBytes: bytes
        )
    }

    /// Adopts a wrapping prepared via `PasswordChangeContext.verifyAndWrap`. Returns `false` if a newer wrapping
    /// arrived via sync before this one completed.
    @discardableResult
    public func adoptPreparedPasswordKey(_ newKey: Versioned<PasswordWrappedKey>) -> Bool {
        mergePasswordKey(newKey)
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

    // MARK: Backup Inspection & CRDT-Safe Restore

    public enum RestoreMode: String, CaseIterable, Equatable, Hashable, Sendable {
        /// Restores and revives credentials present in the backup without deleting newer local credentials.
        case mergeAndRevert
        /// Matches the backup snapshot by also tombstoning live local credentials absent from the backup.
        case exactSnapshot
    }

    public struct RestorePreview: Equatable, Sendable {
        public let credentialCount: Int
        public let willRestoreCount: Int
        public let willAddCount: Int
        public let willDeleteCount: Int

        public init(credentialCount: Int, willRestoreCount: Int, willAddCount: Int, willDeleteCount: Int) {
            self.credentialCount = credentialCount
            self.willRestoreCount = willRestoreCount
            self.willAddCount = willAddCount
            self.willDeleteCount = willDeleteCount
        }
    }

    public struct RestoreSummary: Equatable, Sendable {
        public let updatedIDs: Set<UUID>
        public let revivedIDs: Set<UUID>
        public let deletedIDs: Set<UUID>

        public init(updatedIDs: Set<UUID>, revivedIDs: Set<UUID>, deletedIDs: Set<UUID>) {
            self.updatedIDs = updatedIDs
            self.revivedIDs = revivedIDs
            self.deletedIDs = deletedIDs
        }
    }

    /// Decrypts `backupData` with this vault's key, verifies it belongs to this vault, and summarizes what
    /// `restore(from:mode:)` would change without mutating `self`.
    public func previewRestore(from backupData: Data, mode: RestoreMode = .mergeAndRevert) throws -> RestorePreview {
        let backup = try openBackup(backupData)
        let backupLive = backup.records.values.filter { !$0.deleted.value }
        let backupLiveIDs = Set(backupLive.map(\.id))

        var willRestoreCount = 0
        var willAddCount = 0
        for backupRec in backupLive {
            if let local = records[backupRec.id], !local.deleted.value {
                if CredentialDraft(local) != CredentialDraft(backupRec) {
                    willRestoreCount += 1
                }
            } else {
                willAddCount += 1
            }
        }

        let willDeleteCount: Int
        switch mode {
        case .mergeAndRevert:
            willDeleteCount = 0
        case .exactSnapshot:
            willDeleteCount = records.values.filter { !$0.deleted.value && !backupLiveIDs.contains($0.id) }.count
        }

        return RestorePreview(
            credentialCount: backupLive.count,
            willRestoreCount: willRestoreCount,
            willAddCount: willAddCount,
            willDeleteCount: willDeleteCount
        )
    }

    /// Restores credentials from an encrypted backup of this vault using fresh HLC stamps so revived and reverted
    /// records cleanly win sync over older edits and tombstones on paired devices. Never reverts `passwordKey`.
    @discardableResult
    public func restore(from backupData: Data, mode: RestoreMode = .mergeAndRevert) throws -> RestoreSummary {
        let backup = try openBackup(backupData)

        // Observe all known stamps before minting fresh timestamps so restored writes strictly dominate.
        if let last = backup.clock.last { clock.observe(last) }
        for rec in backup.records.values { clock.observe(rec.lastModified) }
        for rec in records.values { clock.observe(rec.lastModified) }
        clock.observe(backup.passwordKey.stamp)
        clock.observe(passwordKey.stamp)

        let backupLive = backup.records.values
            .filter { !$0.deleted.value }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        let backupLiveIDs = Set(backupLive.map(\.id))

        var updatedIDs = Set<UUID>()
        var revivedIDs = Set<UUID>()
        var deletedIDs = Set<UUID>()

        for backupRec in backupLive {
            let backupDraft = CredentialDraft(backupRec)
            if var local = records[backupRec.id], !local.deleted.value {
                if CredentialDraft(local) != backupDraft {
                    local.apply(backupDraft, stamp: clock.now())
                    store(local)
                    updatedIDs.insert(backupRec.id)
                }
            } else {
                // Revive tombstoned or missing records with every field and `deleted = false` minted at a fresh
                // dominant stamp. Do not call `merged(with: backupRec)` so the active password is not archived.
                let revived = Credential(id: backupRec.id, draft: backupDraft, stamp: clock.now())
                store(revived)
                revivedIDs.insert(backupRec.id)
            }
        }

        if mode == .exactSnapshot {
            let extraLocalIDs = records.values
                .filter { !$0.deleted.value && !backupLiveIDs.contains($0.id) }
                .map(\.id)
                .sorted { $0.uuidString < $1.uuidString }
            for id in extraLocalIDs {
                try delete(id)
                deletedIDs.insert(id)
            }
        }

        return RestoreSummary(updatedIDs: updatedIDs, revivedIDs: revivedIDs, deletedIDs: deletedIDs)
    }

    private func openBackup(_ backupData: Data) throws -> UnlockedVault {
        let file = try Self.decodeFile(backupData)
        guard file.vaultID == vaultID else { throw VaultError.wrongPasswordOrCorrupted }
        return try Self.open(file, key: key)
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
