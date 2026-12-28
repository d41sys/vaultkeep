import Foundation

/// Owns the vault file and its encrypted backups in one directory (the App Group container in the apps):
///
///     <dir>/vault.vaultkeep
///     <dir>/Backups/vault-<UTC timestamp>.vaultkeep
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
    }

    public let directory: URL
    public var backupLimit = 30
    public var backupInterval: TimeInterval = 15 * 60

    public init(directory: URL) { self.directory = directory }

    public var vaultURL: URL { directory.appending(path: "vault.vaultkeep") }
    public var backupsURL: URL { directory.appending(path: "Backups", directoryHint: .isDirectory) }
    var keptURL: URL { directory.appending(path: "Kept", directoryHint: .isDirectory) }
    var lockURL: URL { directory.appending(path: "vault.lock") }

    public var exists: Bool { FileManager.default.fileExists(atPath: vaultURL.path(percentEncoded: false)) }

    public func load() throws -> Data { try Data(contentsOf: vaultURL) }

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
    public func save(_ vault: UnlockedVault, adding generated: (password: String, site: String)? = nil,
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
                    if try newestBackupDate(of: vault.vaultID, until: now).map({ now.timeIntervalSince($0) >= backupInterval }) ?? true {
                        try addBackup(previous, of: vault.vaultID, now: now)
                    }
                } catch VaultError.damaged {
                    damagedCopy = try keep(previous, as: .damaged, now: now)
                }
            }
            if let change, vault.passwordKey != change.replacing { throw VaultError.passwordChanged }
            let entry = generated.map { vault.newGeneratedPassword($0.password, site: $0.site) }
            try write(try vault.serialized(adding: entry, changing: change), to: vaultURL)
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
            }
            vault.renumber(above: UInt64(max(now.timeIntervalSince1970, 0) * 1000))
            try beforeWriting()
            try write(try vault.serialized(), to: vaultURL)
            vault.markSaved()
        }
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
                    Self.isBackup($0, of: vault.vaultID) && Self.wrapping(in: $0).map { $0 != current } == true
                },
                try vaultFiles(in: keptURL).filter { Self.wrapping(in: $0) != current })
    }

    /// Deletes the backups of `vault` that `copiesUnderOtherPasswords` lists. `proof` is a backup the caller opened
    /// with the current master password; throws `passwordChanged`, and deletes nothing, unless it still has the
    /// wrapping that `vault` and the vault file have.
    public func deleteBackups(of vault: UnlockedVault, provenBy proof: Backup) throws {
        try withExclusiveLock {
            let current = vault.passwordKey.value
            guard Self.wrapping(in: proof.url) == current, Self.wrapping(in: vaultURL) == current else {
                throw VaultError.passwordChanged
            }
            for url in try copiesUnderOtherPasswords(than: vault).backups {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    /// The wrapping of the vault key the file at `url` says it holds; nil if it cannot be read.
    private static func wrapping(in url: URL) -> PasswordWrappedKey? {
        (try? UnlockedVault.passwordKey(in: Data(contentsOf: url)))?.value
    }

    /// Writes `data` as a new backup of the vault `vaultID` and prunes that vault's oldest others. Call with the lock
    /// held, and only with data that was read successfully.
    @discardableResult
    private func addBackup(_ data: Data, of vaultID: UUID, pruning: Bool = true, now: Date) throws -> Backup {
        try FileManager.default.createDirectory(at: backupsURL, withIntermediateDirectories: true)
        let url = freeURL(in: backupsURL, prefix: "vault", date: now)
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

    private func freeURL(in folder: URL, prefix: String, date: Date) -> URL {
        var date = date, url: URL
        repeat {
            url = folder.appending(path: "\(prefix)-\(Self.stampFormatter.string(from: date)).vaultkeep")
            // A copy made in the same millisecond is another state of the vault: keep both.
            date += 0.001
        } while FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
        return url
    }

    private static func date(ofBackup url: URL) -> Date? {
        stampFormatter.date(from: String(url.deletingPathExtension().lastPathComponent.drop { $0 != "-" }.dropFirst()))
    }

    /// `new` stays even if its name sorts last, which happens after the clock was set back. Those that sort after it
    /// were made while the clock was ahead of where it is now: they are older than they say, and go first.
    private func pruneBackups(keeping new: String, of vaultID: UUID) throws {
        let others = try backups().filter { $0.lastPathComponent != new }
        guard others.count >= backupLimit else { return }
        var own = others.filter { Self.isBackup($0, of: vaultID) }
        own = own.filter { $0.lastPathComponent < new } + own.filter { $0.lastPathComponent > new }
        for old in own.dropFirst(max(backupLimit - 1, 0)) { try FileManager.default.removeItem(at: old) }
    }

    /// Whether the file says it is of the vault `vaultID`. VaultKeep writes the keys sorted, so the id ends the file
    /// and the rest need not be read. A file that ends differently is taken for another vault's, and stays.
    private static func isBackup(_ url: URL, of vaultID: UUID) -> Bool {
        let ending = Data(#""vaultID":"\#(vaultID.uuidString)"}"#.utf8)
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd(), size >= ending.count,
              (try? file.seek(toOffset: size - UInt64(ending.count))) != nil else { return false }
        return (try? file.readToEnd()) == ending
    }

    /// The date of the newest backup of the vault that is not dated after `now`.
    private func newestBackupDate(of vaultID: UUID, until now: Date) throws -> Date? {
        for url in try backups() {
            if let date = Self.date(ofBackup: url), date <= now, Self.isBackup(url, of: vaultID) { return date }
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
        for file in files where file.lastPathComponent.contains(".vaultkeep.sb-") {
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
