import CryptoKit
import Foundation

/// Owns the vault file and its encrypted backups in one directory (the App Group container in the apps):
///
///     <dir>/vault.vaultkeep
///     <dir>/last-write.json
///     <dir>/Backups/vault-<UTC timestamp>.vaultkeep
///     <dir>/Backups/vault-<UTC timestamp>-before-<version>.vaultkeep
///     <dir>/Kept/damaged-<UTC timestamp>.vaultkeep
///     <dir>/Kept/replaced-<UTC timestamp>.vaultkeep
///
/// Several processes write the same file (the app and its AutoFill extension). `save` therefore takes an
/// exclusive `flock` on `<dir>/vault.lock`, merges whatever is on disk into the in-memory vault (`absorb`, a
/// conflict-free merge), and only then writes, so neither process can overwrite the other's changes.
///
/// Every save writes atomically, so a process that is killed while it saves leaves the previous file or the new one, never
/// a part of one. Before overwriting, the previous file is copied into Backups if the newest backup is older than
/// `backupInterval`, keeping the newest `backupLimit` of this vault; backups of another vault stay. A backup dated in the
/// future was made while the clock was ahead: it does not put off the next one, and is pruned before those that are not.
/// Backups are the same encrypted format and open with the password in force when they were made.
///
/// `last-write.json` holds the version of VaultKeep that last wrote the vault file and a checksum of what it wrote.
/// Before a write over a file that this version did not write last — another version did, or a program that keeps no
/// record, or there is no record — the file is copied into Backups under the version about to write, however new the
/// newest backup is. If that copy fails, nothing is written. These copies are pruned only among themselves, down to
/// `updateBackupLimit`. The record is written after the vault file, so a process that stops between the two leaves a
/// record that does not match, and the next write makes one copy more than needed.
///
/// A record that can never be written makes every write copy. So only the first copy before a version, the one made
/// before it changed anything, counts for `backupInterval`, and the later ones are pruned before any first one.
///
/// What is in Kept is never removed: a vault file that was damaged when it was overwritten, and one that was replaced
/// with a backup. A file that cannot be read is never copied into Backups, and one a newer version wrote is never
/// overwritten.
public struct VaultStore: Sendable {
    /// An earlier copy the user can go back to: one in Backups, or a replaced file in Kept. It is a vault file like any
    /// other.
    public struct Backup: Identifiable, Hashable, Sendable {
        public let url: URL
        /// When the copy was made.
        public let date: Date
        public var id: URL { url }
        /// For a copy made before a version of VaultKeep first changed the vault, that version.
        public var beforeVersion: String? { VaultStore.beforeVersion(of: url) }
    }

    public let directory: URL
    public var backupLimit = 30
    public var backupInterval: TimeInterval = 15 * 60
    public var updateBackupLimit = 3
    /// The version of VaultKeep that writes.
    public var version = VaultKeepVersion.current

    public init(directory: URL) { self.directory = directory }

    public var vaultURL: URL { directory.appending(path: "vault.vaultkeep") }
    public var backupsURL: URL { directory.appending(path: "Backups", directoryHint: .isDirectory) }
    var keptURL: URL { directory.appending(path: "Kept", directoryHint: .isDirectory) }
    var lockURL: URL { directory.appending(path: "vault.lock") }
    var lastWriteURL: URL { directory.appending(path: "last-write.json") }

    public var exists: Bool { FileManager.default.fileExists(atPath: vaultURL.path(percentEncoded: false)) }

    public func load() throws -> Data { try Data(contentsOf: vaultURL) }

    /// Whether the folder of the vault, or before it is made the one it goes into, can be looked into. If not, what it
    /// holds is not known, so it must not be taken for empty.
    public var isReachable: Bool {
        func failure(_ folder: URL) -> Int32? {
            guard let open = opendir(folder.path(percentEncoded: false)) else { return errno }
            closedir(open)
            return nil
        }
        return switch failure(directory) {
        case nil: true
        case ENOENT: failure(directory.deletingLastPathComponent()) == nil
        default: false
        }
    }

    /// Merges the file on disk into `vault`, then writes it. Returns ids that changed in memory because another
    /// process had saved them, so the caller can refresh its UI. `generated` is added to the list of generated
    /// passwords only if the write succeeds. It is dated after the merge, so it is the newest there, whatever the
    /// clocks of other processes say.
    ///
    /// The master password changes with `change` only if the write succeeds. Throws `passwordChanged`, and writes
    /// nothing, if the password it is to replace is no longer the current one.
    ///
    /// A damaged file is copied into Kept first, and `keptDamaged` gets that copy once the vault is written over the
    /// original. If the copy fails, or the file is of another vault or a newer version, this throws and the file
    /// stays.
    @discardableResult
    public func save(_ vault: UnlockedVault, adding generated: (password: String, site: String?)? = nil,
                     changing change: PasswordChange? = nil, now: Date = Date(),
                     keptDamaged: (URL) -> Void = { _ in }) throws -> Set<UUID> {
        // Said before anything can fail, so that a caller knows these changes are at risk.
        if !FileManager.default.isReadableFile(atPath: vaultURL.path(percentEncoded: false)) { vault.markUnsaved() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try withExclusiveLock {
            var absorbed = Set<UUID>()
            var damagedCopy: URL?
            if exists {
                let previous: Data
                do { previous = try load() } catch {
                    // Readable by its permissions, but not in fact.
                    vault.markUnsaved()
                    throw error
                }
                do {
                    absorbed = try vault.absorb(previous)
                    try backUpBeforeUpdate(previous, now: now)
                    let newest = try newestBackup(of: vault.vaultID, until: now)
                    let isDue = newest.map { now.timeIntervalSince($0.date) >= backupInterval } ?? true
                    // A save that keeps failing finds the file it backed up before, and must not fill Backups with it.
                    if isDue, newest.flatMap({ try? Data(contentsOf: $0.url) }) != previous {
                        try addBackup(previous, of: vault.vaultID, now: now)
                    }
                } catch VaultError.damaged {
                    damagedCopy = try keep(previous, as: .damaged, now: now)
                }
            }
            if let change, vault.passwordKey != change.replacing { throw VaultError.passwordChanged }
            let entry = generated.map { vault.newGeneratedPassword($0.password, site: $0.site) }
            try writeVault(try vault.serialized(adding: entry, changing: change))
            vault.markSaved(adding: entry, changing: change)
            if let damagedCopy { keptDamaged(damagedCopy) }
            return absorbed
        }
    }

    /// Replaces the vault file with `vault`, as opened from a backup. Restored logins are numbered above any number a
    /// synced device can know, from the current time or a file's change counter. The current file is first copied
    /// into Kept; if that fails, nothing is replaced. Its generated passwords stay (`UnlockedVault.succeed`). The file
    /// is written atomically.
    ///
    /// `currentIsDamaged` says what only the current file's own master password could show. `checkCurrent` gets the
    /// file that is about to be replaced, or nil if there is none, and can throw to leave everything as it is.
    /// `beforeWriting` runs once the copy is made.
    ///
    /// A current file that this version did not write last is also copied into Backups, unless it is damaged.
    public func replaceVault(with vault: UnlockedVault, currentIsDamaged: Bool = false, now: Date = Date(),
                             beforeWriting: () throws -> Void = {},
                             checkCurrent: (Data?) throws -> Void = { _ in }) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try withExclusiveLock {
            let current = exists ? try load() : nil
            try checkCurrent(current)
            if let current {
                var kind: Kept = currentIsDamaged ? .damaged : .replaced
                do {
                    try vault.succeed(current)
                } catch VaultError.damaged {
                    kind = .damaged
                }
                _ = try keep(current, as: kind, now: now)
                if kind == .replaced { try backUpBeforeUpdate(current, now: now) }
            }
            vault.renumber(above: UInt64(max(now.timeIntervalSince1970, 0) * 1000))
            try beforeWriting()
            try writeVault(try vault.serialized())
            vault.markSaved()
        }
    }

    private struct LastWrite: Codable, Equatable {
        let version: String
        let checksum: Data

        init(version: String, of data: Data) {
            self.version = version
            checksum = Data(SHA256.hash(data: data))
        }
    }

    /// Whether this version wrote `data`, the vault file, as far as the record says.
    private func wroteLast(_ data: Data) -> Bool {
        guard let record = try? Data(contentsOf: lastWriteURL) else { return false }
        return (try? JSONDecoder().decode(LastWrite.self, from: record)) == LastWrite(version: version, of: data)
    }

    /// The one way the vault file is written. Call with the lock held, after `backUpBeforeUpdate` with the file that
    /// `data` takes the place of, unless there is none or it cannot be read as a vault.
    private func writeVault(_ data: Data) throws {
        try write(data, to: vaultURL)
        // The vault is written whether or not this succeeds. Without the record, the next write makes one more backup.
        try? write(JSONEncoder().encode(LastWrite(version: version, of: data)), to: lastWriteURL)
    }

    /// Copies `data`, the vault file, into Backups as the file from before this version, unless this version wrote it
    /// last or the copy is there already: a save that keeps failing tries again and again.
    private func backUpBeforeUpdate(_ data: Data, now: Date) throws {
        if wroteLast(data) { return }
        let isThere = try backups().contains {
            Self.beforeVersion(of: $0) == version && (try? Data(contentsOf: $0)) == data
        }
        if !isThere { try addBackup(data, of: UnlockedVault.vaultID(in: data), beforeVersion: version, now: now) }
    }

    private func withExclusiveLock<T>(_ body: () throws -> T) throws -> T {
        let fd = open(lockURL.path(percentEncoded: false), O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    /// The files in Backups, newest first.
    public func backups() throws -> [URL] { try vaultFiles(in: backupsURL) }

    private func vaultFiles(in folder: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "vaultkeep" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// Every earlier copy the user can go back to, newest first, with their dates: the backups, and the files that
    /// were replaced with one. Damaged files that were kept are not among them. Those dated after `now` were made while
    /// the clock was ahead of where it is now: they are older than they say, and come last.
    public func datedBackups(now: Date = Date()) throws -> [Backup] {
        let replaced = try vaultFiles(in: keptURL).filter { $0.lastPathComponent.hasPrefix("\(Kept.replaced.rawValue)-") }
        let all = try (backups() + replaced).map {
            Backup(url: $0, date: try Self.date(ofBackup: $0)
                ?? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast)
        }
        .sorted { $0.date > $1.date }
        return all.filter { $0.date <= now } + all.filter { $0.date > now }
    }

    /// Copies the vault file into Backups now, however new the newest backup is, for a change the user may want to
    /// undo. Returns nil if there is no vault file. `vault`, the open vault, checks the file first: one it cannot read
    /// throws and is not copied, so that it never pushes out a good backup. Without `pruning`, no backup is deleted
    /// for it, for a caller that does not know yet whether this one will do.
    @discardableResult
    public func makeBackup(of vault: UnlockedVault, pruning: Bool = true, now: Date = Date()) throws -> Backup? {
        guard exists else { return nil }
        return try withExclusiveLock {
            let data = try load()
            guard try vault.openCopy(data) != nil else { throw VaultError.otherVault }
            return try addBackup(data, of: vault.vaultID, pruning: pruning, now: now)
        }
    }

    /// The copies an earlier master password may open: this vault's files in Backups that hold another wrapping of the
    /// vault key than `vault`, which `deleteBackups` deletes, and the files in Kept not seen to hold this one, which
    /// nothing deletes. A backup that cannot be read, e.g. one a newer version wrote, is in neither.
    public func copiesUnderOtherPasswords(than vault: UnlockedVault) throws -> (backups: [URL], kept: [URL]) {
        let current = vault.passwordKey.value
        return (try backups().filter {
                    Self.isVaultFile($0, of: vault.vaultID) && Self.wrapping(in: $0).map { $0 != current } == true
                },
                try vaultFiles(in: keptURL).filter { Self.wrapping(in: $0) != current })
    }

    /// Deletes the backups of `vault` that `copiesUnderOtherPasswords` lists. `proof` is a backup the caller opened
    /// with the current master password; throws `passwordChanged`, and deletes nothing, unless it still has the
    /// wrapping that `vault` and the vault file have. Returns how many were deleted.
    @discardableResult
    public func deleteBackups(of vault: UnlockedVault, provenBy proof: Backup) throws -> Int {
        try withExclusiveLock {
            let current = vault.passwordKey.value
            guard Self.wrapping(in: proof.url) == current, Self.wrapping(in: vaultURL) == current else {
                throw VaultError.passwordChanged
            }
            let old = try copiesUnderOtherPasswords(than: vault).backups
            for url in old {
                try FileManager.default.removeItem(at: url)
            }
            return old.count
        }
    }

    /// The wrapping of the vault key the file at `url` says it holds; nil if it cannot be read.
    private static func wrapping(in url: URL) -> PasswordWrappedKey? {
        (try? UnlockedVault.passwordKey(in: Data(contentsOf: url)))?.value
    }

    /// Writes `data` as a new backup of the vault `vaultID` and prunes that vault's oldest others of the same kind:
    /// ordinary ones, or those from before a version. Call with the lock held, and only with data that was read
    /// successfully.
    @discardableResult
    private func addBackup(_ data: Data, of vaultID: UUID, beforeVersion: String? = nil, pruning: Bool = true,
                           now: Date) throws -> Backup {
        try FileManager.default.createDirectory(at: backupsURL, withIntermediateDirectories: true)
        let url = freeURL(in: backupsURL, prefix: "vault", suffix: beforeVersion.map { "-before-\($0)" } ?? "",
                          date: now)
        try write(data, to: url)
        if pruning { try pruneBackups(keeping: url.lastPathComponent, of: vaultID) }
        return Backup(url: url, date: Self.date(ofBackup: url) ?? now)
    }

    private enum Kept: String { case damaged, replaced }

    /// Copies `data` into Kept, unless the same is there already: a save that keeps failing tries again and again.
    private func keep(_ data: Data, as kind: Kept, now: Date) throws -> URL {
        if let same = try vaultFiles(in: keptURL).first(where: {
            $0.lastPathComponent.hasPrefix("\(kind.rawValue)-") && (try? Data(contentsOf: $0)) == data
        }) { return same }
        try FileManager.default.createDirectory(at: keptURL, withIntermediateDirectories: true)
        let url = freeURL(in: keptURL, prefix: kind.rawValue, date: now)
        try write(data, to: url)
        return url
    }

    private func freeURL(in folder: URL, prefix: String, suffix: String = "", date: Date) -> URL {
        var date = date, url: URL
        repeat {
            url = folder.appending(path: "\(prefix)-\(Self.stampFormatter.string(from: date))\(suffix).vaultkeep")
            // A copy made in the same millisecond is another state of the vault: keep both.
            date += 0.001
        } while FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
        return url
    }

    /// For a file in Backups made before a version of VaultKeep first changed the vault, that version.
    public static func beforeVersion(of url: URL) -> String? { nameParts(of: url).beforeVersion }

    /// The stamp and the version in a name like `vault-<stamp>-before-<version>.vaultkeep`.
    private static func nameParts(of url: URL) -> (stamp: String, beforeVersion: String?) {
        let parts = url.deletingPathExtension().lastPathComponent
            .split(separator: "-", maxSplits: 3, omittingEmptySubsequences: false)
        return (parts.count > 1 ? String(parts[1]) : "",
                parts.count == 4 && parts[2] == "before" ? String(parts[3]) : nil)
    }

    private static func date(ofBackup url: URL) -> Date? { stampFormatter.date(from: nameParts(of: url).stamp) }

    /// `new` stays even if its name sorts last, which happens after the clock was set back. Those that sort after it
    /// were made while the clock was ahead of where it is now: they are older than they say, and go first.
    private func pruneBackups(keeping new: String, of vaultID: UUID) throws {
        let isUpdate = Self.beforeVersion(of: backupsURL.appending(path: new)) != nil
        let limit = isUpdate ? updateBackupLimit : backupLimit
        let others = try backups().filter {
            $0.lastPathComponent != new && (Self.beforeVersion(of: $0) != nil) == isUpdate
        }
        guard others.count >= limit else { return }
        var own = others.filter { Self.isVaultFile($0, of: vaultID) }
        own = own.filter { $0.lastPathComponent < new } + own.filter { $0.lastPathComponent > new }
        if isUpdate {
            // What goes first: later copies of a version, then the first ones of other versions than the new one's.
            let firsts = Self.firstOfEachVersion(own)
            let version = Self.beforeVersion(of: backupsURL.appending(path: new))
            own = own.filter { firsts.contains($0) && Self.beforeVersion(of: $0) == version }
                + own.filter { firsts.contains($0) && Self.beforeVersion(of: $0) != version }
                + own.filter { !firsts.contains($0) }
        }
        for old in own.dropFirst(max(limit - 1, 0)) { try FileManager.default.removeItem(at: old) }
    }

    /// Whether the file says it is of the vault `vaultID`. VaultKeep writes the keys sorted, so the id ends the file
    /// and the rest need not be read. A file that ends differently is taken for another vault's, and stays.
    static func isVaultFile(_ url: URL, of vaultID: UUID) -> Bool {
        let ending = Data(#""vaultID":"\#(vaultID.uuidString)"}"#.utf8)
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd(), size >= ending.count,
              (try? file.seek(toOffset: size - UInt64(ending.count))) != nil else { return false }
        return (try? file.readToEnd()) == ending
    }

    /// Of copies listed newest first, the oldest made before each version.
    private static func firstOfEachVersion(_ urls: [URL]) -> Set<URL> {
        var firsts: [String: URL] = [:]
        for url in urls {
            if let version = beforeVersion(of: url) { firsts[version] = url }
        }
        return Set(firsts.values)
    }

    /// The newest backup of the vault that is not dated after `now`. A later copy before a version does not count.
    private func newestBackup(of vaultID: UUID, until now: Date) throws -> (url: URL, date: Date)? {
        let own = try backups().filter { Self.isVaultFile($0, of: vaultID) }, firsts = Self.firstOfEachVersion(own)
        for url in own where Self.beforeVersion(of: url) == nil || firsts.contains(url) {
            // A name keeps milliseconds only, so the date of a copy made just now can read as a moment later.
            if let date = Self.date(ofBackup: url), date <= now + 0.001 { return (url, date) }
        }
        return nil
    }

    /// Writes `data` to a new file, which then takes the place of the one at `url`. Call with the lock held.
    private func write(_ data: Data, to url: URL) throws {
        #if os(iOS)
        // The contents are already encrypted. Complete protection would make a save fail when the phone locks
        // in the middle of a sync or an AutoFill save, so the file stays readable after the first unlock.
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
        deleteUnfinishedFiles(in: url.deletingLastPathComponent())
    }

    /// A process that is killed while it writes leaves its new file behind, a copy of the vault that nothing lists.
    /// Foundation names it after the file it was for. With the lock held, no process is still writing one. What cannot be
    /// deleted now is tried again at the next write.
    private func deleteUnfinishedFiles(in folder: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.contains(".vaultkeep.sb-")
            || file.lastPathComponent.hasPrefix("\(lastWriteURL.lastPathComponent).sb-") {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Sortable and unique to the millisecond.
    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss.SSS'Z'"
        return f
    }()
}
