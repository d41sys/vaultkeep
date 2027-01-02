import CryptoKit
import Foundation

/// On-disk layout. Only record ids, the record count, change counters, the clock and roughly how many generated
/// passwords there are (from the length of their box) are readable without the key; every credential field and
/// generated password is inside an AES-GCM box.
struct VaultFile: Codable {
    /// 2 added the kind, the archive, Recently Deleted and cards. A version that knows only 1 would drop them, so it must
    /// not open such a file.
    static let currentFormat = 2
    static let readableFormats = 1...currentFormat
    var format: Int
    var vaultID: UUID
    var passwordKey: Versioned<PasswordWrappedKey>
    var clock: HybridClock
    var sequence: UInt64
    var keyCheck: Data
    var records: [SealedRecord]
    /// Sealed `[GeneratedPassword]`. Absent while there is none, and in files from before the list existed.
    var generated: Data?
}

/// A new wrapping of the vault key that takes the place of `replacing`, once `VaultStore` has written it.
public struct PasswordChange: Sendable {
    let replacing: Versioned<PasswordWrappedKey>
    let new: Versioned<PasswordWrappedKey>
}

/// Changes that are saved together or not at all: an import, "Save all" on the paste screen, or one change to several
/// items.
public struct LoginBatch: Sendable {
    public struct New: Sendable {
        public var draft: CredentialDraft
        public var oldPasswords: [PasswordHistoryEntry] = []
    }

    public struct Update: Sendable {
        public var id: UUID
        /// All the values of the login from now on.
        public var draft: CredentialDraft
        /// The old passwords to add.
        public var oldPasswords: [PasswordHistoryEntry]

        public init(id: UUID, draft: CredentialDraft, oldPasswords: [PasswordHistoryEntry] = []) {
            self.id = id
            self.draft = draft
            self.oldPasswords = oldPasswords
        }
    }

    public var added: [New]
    public var updated: [Update] = []
    public var edits: ItemEdits?

    public var isEmpty: Bool { added.isEmpty && updated.isEmpty && edits?.ids.isEmpty != false }

    public init(added: [CredentialDraft] = []) { self.added = added.map { New(draft: $0) } }

    public init(edits: ItemEdits) {
        added = []
        self.edits = edits
    }
}

/// A login as `VaultStore` wrote it from a copy of the vault.
public struct SavedLogin: Sendable {
    let login: Credential
    let sequence: UInt64
}

/// What a new device needs to join an existing vault. Only ever sent over a paired, encrypted channel.
public struct VaultIdentity: Codable, Sendable {
    public var vaultID: UUID
    public var vaultKey: Data
    public var passwordKey: Versioned<PasswordWrappedKey>

    /// Throws `wrongPasswordOrCorrupted` if `password` is not the master password. Slow: it derives the key.
    public func check(password: String) throws {
        guard try passwordKey.value.unwrap(password: password).rawData == vaultKey else { throw VaultError.wrongPasswordOrCorrupted }
    }
}

/// What a user can check a vault file by: the last change, by its own time stamps, and the number of items outside
/// Recently Deleted.
public struct VaultSummary: Equatable, Sendable {
    public let lastChange: Date
    public let itemCount: Int
}

/// A decrypted vault held in memory. Mutations stamp each changed field with this device's clock.
public final class UnlockedVault {
    public let vaultID: UUID
    private let key: SymmetricKey
    public private(set) var passwordKey: Versioned<PasswordWrappedKey>
    private var clock: HybridClock
    private var records: [UUID: Credential]
    private var recordSequence: [UUID: UInt64]
    /// Newest first, at most `GeneratedPassword.limit`. An entry gets here only once it is in the file.
    public private(set) var generatedPasswords: [GeneratedPassword] = []
    /// Whether the vault file is behind this copy: a record, its change number, the password wrapping or the generated
    /// passwords changed since this vault was opened, last saved by `VaultStore` or last merged with the file, and the
    /// file does not have that. Also true once the file turned out not to hold this vault, or could not be read.
    public private(set) var hasUnsavedChanges: Bool

    private init(vaultID: UUID, key: SymmetricKey, passwordKey: Versioned<PasswordWrappedKey>,
                 clock: HybridClock, records: [UUID: Credential], recordSequence: [UUID: UInt64], sequence: UInt64,
                 hasUnsavedChanges: Bool) {
        self.vaultID = vaultID; self.key = key; self.passwordKey = passwordKey
        self.clock = clock; self.records = records; self.recordSequence = recordSequence; self.sequence = sequence
        self.hasUnsavedChanges = hasUnsavedChanges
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
                             records: [:], recordSequence: [:], sequence: 0, hasUnsavedChanges: true)
    }

    /// An empty replica of a paired device's vault, with this device's own clock node. Records arrive by sync. They are
    /// numbered from the current time: this device may have held the vault before, and its other peers know the numbers
    /// it had then.
    public static func join(_ identity: VaultIdentity, now: Date = Date()) -> UnlockedVault {
        var clock = HybridClock()
        clock.observe(identity.passwordKey.stamp)
        return UnlockedVault(vaultID: identity.vaultID, key: SymmetricKey(data: identity.vaultKey),
                             passwordKey: identity.passwordKey, clock: clock, records: [:], recordSequence: [:],
                             sequence: UInt64(max(now.timeIntervalSince1970, 0) * 1000), hasUnsavedChanges: true)
    }

    public var identity: VaultIdentity {
        VaultIdentity(vaultID: vaultID, vaultKey: key.rawData, passwordKey: passwordKey)
    }

    /// Throws `wrongPasswordOrCorrupted` if the password does not open the vault key, `damaged` if the file does not
    /// decode or the password opens the key but the contents do not verify, and `unsupportedFormat` for a file a
    /// newer version wrote.
    public static func open(_ data: Data, password: String) throws -> UnlockedVault {
        let file = try decodeFile(data)
        return try open(file, key: file.passwordKey.value.unwrap(password: password))
    }

    /// Unlock with the raw vault key, e.g. one released from the Keychain by Face ID / Touch ID. A key that does not
    /// fit the file throws `wrongPasswordOrCorrupted`: unlike a password, it proves nothing about the file.
    public static func open(_ data: Data, vaultKey: Data) throws -> UnlockedVault {
        let file = try decodeFile(data), key = SymmetricKey(data: vaultKey)
        try KeyCheck.verify(file.keyCheck, vaultID: file.vaultID, key: key)
        return try open(file, key: key)
    }

    /// The first of `backups` that `password` opens, in the order given. Those that are damaged, from a newer version
    /// or under another password are passed over. If none opens, throws `wrongPasswordOrCorrupted` if the password
    /// failed for any of them, and otherwise what was wrong with the first.
    public static func openFirst(of backups: [VaultStore.Backup],
                                 password: String) throws -> (VaultStore.Backup, UnlockedVault) {
        // Most backups share one wrapping of the key, and deriving a key from the password takes long on purpose.
        var rejected: [PasswordWrappedKey] = []
        var failure: (any Error)?
        for backup in backups {
            do {
                let file = try decodeFile(Data(contentsOf: backup.url))
                guard !rejected.contains(file.passwordKey.value) else { continue }
                let key: SymmetricKey
                do {
                    key = try file.passwordKey.value.unwrap(password: password)
                } catch {
                    rejected.append(file.passwordKey.value)
                    throw error
                }
                return (backup, try open(file, key: key))
            } catch {
                if failure == nil || error as? VaultError == .wrongPasswordOrCorrupted { failure = error }
            }
        }
        throw failure ?? VaultError.wrongPasswordOrCorrupted
    }

    /// Opens another copy of this vault, e.g. a backup, with this vault's key, which a change of the master password
    /// keeps. Returns nil for a file of a different vault, which needs its own password. Throws if the file is not a
    /// readable vault file.
    public func openCopy(_ data: Data) throws -> UnlockedVault? {
        let file = try Self.decodeFile(data)
        return try isOwn(file) ? try Self.open(file, key: key) : nil
    }

    /// Whether `file` is of this vault. Throws `damaged` if it is, but under a changed id.
    private func isOwn(_ file: VaultFile) throws -> Bool {
        if file.vaultID == vaultID { return true }
        // Only this vault's key makes a check that fits this vault's id.
        if (try? KeyCheck.verify(file.keyCheck, vaultID: vaultID, key: key)) != nil { throw VaultError.damaged }
        return false
    }

    /// The wrapping of the vault key in a file, which is stored in clear, without reading the records. Throws for a
    /// file of an unknown format, which may mean something else by it.
    static func passwordKey(in data: Data) throws -> Versioned<PasswordWrappedKey> {
        struct Header: Decodable {
            var format: Int
            var passwordKey: Versioned<PasswordWrappedKey>
        }
        let header = try JSONDecoder().decode(Header.self, from: data)
        guard VaultFile.readableFormats.contains(header.format) else { throw VaultError.unsupportedFormat(header.format) }
        return header.passwordKey
    }

    /// The vault id is stored in clear in the file header, so it is known while locked.
    public static func vaultID(in data: Data) throws -> UUID {
        try decodeFile(data).vaultID
    }

    /// Merges another copy of this vault (the file as another process, e.g. the AutoFill extension, last wrote
    /// it) into memory. Returns ids whose local state changed. Throws `otherVault` if `data` is another vault,
    /// `damaged` if it does not decode or decrypt, and `unsupportedFormat` if a newer version wrote it; nothing is
    /// merged then. After `damaged` and `otherVault`, `hasUnsavedChanges` is true.
    ///
    /// Afterwards the change counter continues from the higher of the two copies, and every record whose content
    /// differs from the other copy is numbered above the other copy's counter, so a peer that already pulled up to
    /// that counter still receives this process's unsaved changes. One that is above it already keeps its number:
    /// it may have come from a peer that was told that number, and would otherwise go back to it. A record that is
    /// the same in both keeps the higher of its two numbers, so a peer that already pulled up to this copy's counter
    /// still receives the other process's changes.
    @discardableResult
    public func absorb(_ data: Data) throws -> Set<UUID> {
        let file: VaultFile, other: UnlockedVault
        do {
            file = try Self.decodeFile(data)
            guard try isOwn(file) else { throw VaultError.otherVault }
            other = try Self.open(file, key: key)
        } catch let error as VaultError where error == .damaged || error == .otherVault {
            // Such a file holds nothing of this vault.
            hasUnsavedChanges = true
            throw error
        }
        mergePasswordKey(other.passwordKey)
        // In the order the other copy numbered them: taking over only its changes then gives none a higher number.
        let changed = merge(other.records.values.sorted {
            other.recordSequence[$0.id, default: 0] < other.recordSequence[$1.id, default: 0]
        })
        // Everything in the other copy is merged by now, so any difference, also in a number, means that this copy is
        // ahead.
        hasUnsavedChanges = passwordKey != other.passwordKey || sequence > other.sequence
        sequence = max(sequence, other.sequence)
        generatedPasswords = GeneratedPassword.newest(generatedPasswords + other.generatedPasswords)
        if generatedPasswords != other.generatedPasswords { hasUnsavedChanges = true }
        for entry in other.generatedPasswords { clock.observe(entry.stamp) }
        for (id, credential) in records {
            let own = recordSequence[id] ?? 0
            if other.records[id] == credential, let s = other.recordSequence[id] {
                if own > s { hasUnsavedChanges = true } else { recordSequence[id] = s }
            } else {
                hasUnsavedChanges = true
                if own <= other.sequence { store(credential) }
            }
        }
        return changed
    }

    /// A newer version may lay the file out differently, so the format number is looked at before the file is
    /// called damaged: a newer file is never replaced.
    private static func decodeFile(_ data: Data) throws -> VaultFile {
        struct Header: Decodable { var format: Int }
        let file: VaultFile
        do { file = try JSONDecoder().decode(VaultFile.self, from: data) } catch {
            if let format = try? JSONDecoder().decode(Header.self, from: data).format,
               format > VaultFile.currentFormat {
                throw VaultError.unsupportedFormat(format)
            }
            throw VaultError.damaged
        }
        guard file.format <= VaultFile.currentFormat else { throw VaultError.unsupportedFormat(file.format) }
        guard VaultFile.readableFormats.contains(file.format) else { throw VaultError.damaged }
        return file
    }

    /// The change counters and the clock are in clear and nothing vouches for them. No vault gets this far, and counting
    /// on from the highest number there is would stop the app. Higher ones are not taken over, but are no reason to
    /// refuse the logins.
    private static let highestCount = UInt64.max / 2

    /// `key` is known to be right, or the caller has checked it, so anything that does not verify is damage.
    private static func open(_ file: VaultFile, key: SymmetricKey) throws -> UnlockedVault {
        var records: [UUID: Credential] = [:], sequences: [UUID: UInt64] = [:]
        var generated: [GeneratedPassword] = []
        do {
            try KeyCheck.verify(file.keyCheck, vaultID: file.vaultID, key: key)
            guard file.passwordKey.value.isAuthentic(vaultKey: key, vaultID: file.vaultID,
                                                     stamp: file.passwordKey.stamp)
            else { throw VaultError.damaged }
            for sealed in file.records {
                records[sealed.id] = try sealed.open(vaultID: file.vaultID, key: key)
                sequences[sealed.id] = sealed.sequence
            }
            if let box = file.generated { generated = try GeneratedBox.open(box, vaultID: file.vaultID, key: key) }
        } catch VaultError.unsupportedFormat(let format) {
            throw VaultError.unsupportedFormat(format)
        } catch {
            throw VaultError.damaged
        }
        // No login may be numbered above the counter: a change to it would then get a lower number.
        let sequence = max(file.sequence, sequences.values.max() ?? 0)
        let isClockUsable = (file.clock.last?.millis ?? 0) <= highestCount
        let vault = UnlockedVault(vaultID: file.vaultID, key: key, passwordKey: file.passwordKey,
                                  clock: isClockUsable ? HybridClock(continuing: file.clock) : HybridClock(),
                                  records: records, recordSequence: sequences, sequence: sequence,
                                  hasUnsavedChanges: false)
        vault.generatedPasswords = generated
        if !isClockUsable {
            vault.clock.observe(file.passwordKey.stamp)
            for record in records.values { vault.clock.observe(record.lastModified) }
            for entry in generated { vault.clock.observe(entry.stamp) }
        }
        if sequence > highestCount {
            vault.sequence = 0
            // The same numbers each time the file is opened, so that reading it again does not look like a change.
            vault.renumber(above: vault.newestStamp.millis)
        }
        return vault
    }

    /// Called by `VaultStore` once `serialized(adding:changing:)` is on disk.
    func markSaved(adding entry: GeneratedPassword? = nil, changing change: PasswordChange? = nil) {
        if let entry { generatedPasswords = GeneratedPassword.newest(generatedPasswords + [entry]) }
        if let change {
            passwordKey = change.new
            clock.observe(change.new.stamp)
        }
        hasUnsavedChanges = false
    }

    /// There is no vault file, or none that can be read: what this vault holds may be nowhere on disk.
    func markUnsaved() { hasUnsavedChanges = true }

    /// For a vault opened from a backup that is about to replace the vault file `current`: goes on from its change
    /// counter and its clock, so that later edits count as later on every device, and keeps its generated passwords,
    /// which are nowhere else. The last two only if it is the same vault. Throws `damaged` if `current` is, after
    /// taking over what can still be read, and `unsupportedFormat` if a newer version wrote it.
    func succeed(_ current: Data) throws {
        let file = try Self.decodeFile(current)
        if file.sequence <= Self.highestCount { sequence = max(sequence, file.sequence) }
        // Opens only if it is this vault's.
        if let box = file.generated, let kept = try? GeneratedBox.open(box, vaultID: vaultID, key: key) {
            generatedPasswords = GeneratedPassword.newest(generatedPasswords + kept)
            for entry in kept { clock.observe(entry.stamp) }
        }
        guard try isOwn(file) else { return }
        // Nothing vouches for the clock in a damaged file, and one far ahead would never come back.
        _ = try Self.open(file, key: key)
        if let last = file.clock.last, last.millis <= Self.highestCount { clock.observe(last) }
    }

    /// Numbers every record anew, above `floor` and above this vault's own counter, so that every device that pulled
    /// changes up to a number at or below those receives all of them again.
    func renumber(above floor: UInt64) {
        var next = max(floor, sequence)
        for (id, _) in recordSequence.sorted(by: { ($0.value, $0.key.uuidString) < ($1.value, $1.key.uuidString) }) {
            next += 1
            recordSequence[id] = next
        }
        sequence = next
        hasUnsavedChanges = true
    }

    /// A new entry for the list of generated passwords, for `VaultStore.save(_:adding:)`. It is not in the list until
    /// it is written, so one that cannot be stored leaves no trace.
    /// `site` is nil for one made in the app.
    func newGeneratedPassword(_ password: String, site: String?) -> GeneratedPassword {
        GeneratedPassword(id: UUID(), password: password, site: site ?? "", stamp: clock.now(),
                          madeInApp: site == nil ? true : nil)
    }

    public func serialized() throws -> Data { try serialized(adding: nil) }

    func serialized(adding entry: GeneratedPassword?, changing change: PasswordChange? = nil) throws -> Data {
        let sealed = try records.values.sorted { $0.id.uuidString < $1.id.uuidString }
            .map { try SealedRecord.seal($0, sequence: recordSequence[$0.id] ?? 0, vaultID: vaultID, key: key) }
        let generated = entry.map { GeneratedPassword.newest(generatedPasswords + [$0]) } ?? generatedPasswords
        let file = VaultFile(format: VaultFile.currentFormat, vaultID: vaultID, passwordKey: change?.new ?? passwordKey,
                             clock: clock, sequence: sequence, keyCheck: try KeyCheck.make(vaultID: vaultID, key: key),
                             records: sealed,
                             generated: generated.isEmpty
                                 ? nil : try GeneratedBox.seal(generated, vaultID: vaultID, key: key))
        return try JSONEncoder.canonical.encode(file)
    }

    /// Raw vault key, for storing in a biometry-protected Keychain item. Never write it to disk yourself.
    public var vaultKeyData: Data { key.rawData }

    /// Re-wraps the vault key; the new wrapping syncs to paired devices like any other edit.
    public func changePassword(to newPassword: String, kdf: KDFParams = .standard()) throws {
        let stamp = clock.now()
        passwordKey = Versioned(value: try .wrap(key, password: newPassword, kdf: kdf, vaultID: vaultID, stamp: stamp),
                                stamp: stamp)
        hasUnsavedChanges = true
    }

    /// A change of the master password that is not made yet: `VaultStore.save(_:changing:)` makes it, so that one that
    /// cannot be written leaves the old password in place. Throws `wrongPasswordOrCorrupted` if `current` is not the
    /// master password. Takes a `VaultIdentity`, not the open vault, so that the two slow key derivations can run off
    /// the main actor.
    public static func passwordChange(of identity: VaultIdentity, from current: String, to new: String,
                                      kdf: KDFParams = .standard()) throws -> PasswordChange {
        try identity.check(password: current)
        let replica = join(identity)
        try replica.changePassword(to: new, kdf: kdf)
        return PasswordChange(replacing: identity.passwordKey, new: replica.passwordKey)
    }

    /// Adopts a newer master-password wrapping from a peer or another copy of the file. Returns true if it
    /// replaced the local one. A wrapping the holder of the vault key did not make is ignored.
    @discardableResult
    public func mergePasswordKey(_ remote: Versioned<PasswordWrappedKey>) -> Bool {
        guard remote.value.isAuthentic(vaultKey: key, vaultID: vaultID, stamp: remote.stamp) else { return false }
        clock.observe(remote.stamp)
        let merged = passwordKey.merged(with: remote)
        guard merged != passwordKey else { return false }
        passwordKey = merged
        hasUnsavedChanges = true
        return true
    }

    // MARK: Local data

    /// `data` for a place outside the vault file that stays on this device, readable only with the vault open. `purpose`
    /// says what it is, so that one kind cannot be passed off as another.
    public func seal(_ data: Data, for purpose: String) throws -> Data {
        try AES.GCM.seal(data, using: key, authenticating: localData(purpose)).combined!
    }

    /// What `seal` was given, or nil if it was another vault or another purpose, or the data is damaged.
    public func open(_ sealed: Data, for purpose: String) -> Data? {
        try? AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key, authenticating: localData(purpose))
    }

    private func localData(_ purpose: String) -> Data { Data("vaultkeep.local.v1|\(vaultID.uuidString)|\(purpose)".utf8) }

    // MARK: Credentials

    /// The logins in use, sorted by title and username: every process gives the same order. Secure notes, cards, the
    /// archive and Recently Deleted are left out, so that whatever fills in or suggests logins cannot offer them.
    public var credentials: [Credential] {
        records.values.filter(\.isLoginInUse).sorted { $0.precedes($1) }
    }

    /// Everything outside Recently Deleted, of every kind and with the archive, in the order of `credentials`.
    public var items: [Credential] {
        records.values.filter { !$0.isRemoved && !$0.isInTrash }.sorted { $0.precedes($1) }
    }

    /// The newest first.
    public var recentlyDeleted: [Credential] {
        records.values.filter(\.isInTrash).sorted {
            $0.trashed.stamp == $1.trashed.stamp ? $0.precedes($1) : $0.trashed.stamp > $1.trashed.stamp
        }
    }

    /// One of `items`.
    public subscript(id: UUID) -> Credential? { records[id].flatMap { $0.isRemoved || $0.isInTrash ? nil : $0 } }

    /// One of `recentlyDeleted`.
    func deletedItem(_ id: UUID) -> Credential? { records[id].flatMap { $0.isInTrash ? $0 : nil } }

    @discardableResult
    public func add(_ draft: CredentialDraft) -> Credential {
        add(draft, stamp: clock.now())
    }

    private func add(_ draft: CredentialDraft, stamp: Stamp) -> Credential {
        let c = Credential(id: UUID(), draft: draft, stamp: stamp)
        store(c)
        return c
    }

    /// Adds logins taken from another copy of a vault, e.g. a backup, as new ones with their password histories. All
    /// count as added at the same time.
    @discardableResult
    public func add(copying sources: [Credential]) -> [Credential] {
        // A password keeps the time it was set, which the history shows once it is replaced.
        for source in sources { clock.observe(source.password.stamp) }
        let stamp = clock.now()
        return sources.map { source in
            let c = Credential(id: UUID(), copying: source, stamp: stamp)
            store(c)
            return c
        }
    }

    /// Stamps only the fields whose value changed, so concurrent edits to different fields both survive a merge.
    /// A replaced password moves to the record's password history.
    public func update(_ id: UUID, to draft: CredentialDraft) throws {
        guard var c = self[id] else { throw VaultError.unknownRecord(id) }
        if c.apply(draft, stamp: clock.now()) { store(c) }
    }

    /// Moves an item to Recently Deleted.
    public func delete(_ id: UUID) throws {
        guard var c = self[id] else { throw VaultError.unknownRecord(id) }
        c.setInTrash(true, stamp: clock.now())
        store(c)
    }

    /// Puts an item in Recently Deleted back.
    public func restore(_ id: UUID) throws {
        guard var c = records[id], c.isInTrash else { throw VaultError.unknownRecord(id) }
        c.setInTrash(false, stamp: clock.now())
        store(c)
    }

    /// Removes items in Recently Deleted for good; those that are not in there are left alone. What stays of them has no
    /// values, and brings the removal to other devices. Returns how many were removed.
    @discardableResult
    public func remove(_ ids: some Sequence<UUID>) -> Int {
        let stamp = clock.now()
        var count = 0
        for id in ids {
            guard var c = records[id], c.isInTrash else { continue }
            c.markRemoved(stamp: stamp)
            store(c)
            count += 1
        }
        return count
    }

    /// Removes what has been in Recently Deleted for `Credential.daysInTrash`. Returns whether there was any.
    public func removeExpired(at now: Date = .now) -> Bool {
        let expired = records.values.filter { $0.isInTrash && $0.removalDate <= now }
        for var c in expired {
            c.expire()
            store(c)
        }
        return !expired.isEmpty
    }

    private func store(_ c: Credential) {
        records[c.id] = c
        sequence += 1
        recordSequence[c.id] = sequence
        hasUnsavedChanges = true
    }

    // MARK: Batches

    /// Makes all the changes in `batch`, and returns the logins that were added. An update of a login that is gone
    /// adds it as a new one, so that no value is lost. `VaultSession`
    /// runs it on a copy of the vault, which it throws away if the copy cannot be saved. All its changes have the same
    /// date, so that the logins of one import are listed by title.
    @discardableResult
    public func apply(_ batch: LoginBatch) -> [Credential] {
        var others: [Credential] = []
        let stamp = clock.now()
        for update in batch.updated {
            if var login = self[update.id] {
                var changed = login.apply(update.draft, stamp: stamp)
                if login.remember(update.oldPasswords) { changed = true }
                if changed { store(login) }
            } else {
                others.append(add(.init(draft: update.draft, oldPasswords: update.oldPasswords), stamp: stamp))
            }
        }
        if let edits = batch.edits {
            for id in edits.ids {
                if let item = edited(id, by: edits, stamp: stamp) {
                    clock.observe(item.lastModified)
                    store(item)
                }
            }
        }
        return batch.added.map { add($0, stamp: stamp) } + others
    }

    private func add(_ new: LoginBatch.New, stamp: Stamp) -> Credential {
        var login = add(new.draft, stamp: stamp)
        if login.remember(new.oldPasswords) { records[login.id] = login }
        return login
    }

    /// The logins changed after `sequence`, with their change numbers, for `adopt`.
    public func saved(since sequence: UInt64) -> [SavedLogin] {
        changes(since: sequence).map { SavedLogin(login: $0, sequence: recordSequence[$0.id] ?? 0) }
    }

    /// Takes in what a copy of this vault wrote to the vault file. It is on disk, so it is no unsaved change.
    public func adopt(_ saved: [SavedLogin]) {
        var unsaved = hasUnsavedChanges
        let told = sequence
        for entry in saved {
            let id = entry.login.id
            clock.observe(entry.login.lastModified)
            if let own = records[id] {
                let merged = own.merged(with: entry.login)
                if merged != own, entry.sequence <= told {
                    store(merged)
                    unsaved = true
                    continue
                }
                records[id] = merged
            } else if entry.sequence <= told {
                // A peer may have been told a number as high already: it gets a new one, which has to be saved.
                store(entry.login)
                unsaved = true
                continue
            } else {
                records[id] = entry.login
            }
            recordSequence[id] = max(entry.sequence, recordSequence[id] ?? 0)
            sequence = max(sequence, entry.sequence)
        }
        hasUnsavedChanges = unsaved
    }

    // MARK: Sync

    /// Local change counter. Every add, edit, delete or merge that changes a record raises it.
    /// Peers remember the last value they pulled and ask only for newer changes, which also relays
    /// changes this device received from a third device.
    public private(set) var sequence: UInt64

    /// When the newest change to a login or the master password was made, on whichever device, or the newest password
    /// was generated.
    public var lastChange: Date { generatedPasswords.reduce(newestStamp) { max($0, $1.stamp) }.date }

    /// Opening a file decodes every login in it, so this is what there is in one that opened.
    public var summary: VaultSummary { VaultSummary(lastChange: lastChange, itemCount: items.count) }

    private var newestStamp: Stamp { records.values.reduce(passwordKey.stamp) { max($0, $1.lastModified) } }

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
