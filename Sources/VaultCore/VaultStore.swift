import Foundation

/// Owns the vault file and its encrypted backups in one directory (the App Group container in the apps):
///
///     <dir>/vault.vaultkeep
///     <dir>/Backups/vault-<UTC timestamp>.vaultkeep
///
/// Several processes write the same file (the app and its AutoFill extension). `save` therefore takes an
/// exclusive `flock` on `<dir>/vault.lock`, merges whatever is on disk into the in-memory vault (`absorb`, a
/// conflict-free merge), and only then writes, so neither process can overwrite the other's changes.
///
/// Every save writes atomically. Before overwriting, the previous file is copied into Backups if the newest
/// backup is older than `backupInterval`, keeping the newest `backupLimit`. Backups are the same encrypted
/// format, so they open with the same password.
public struct VaultStore: Sendable {
    public let directory: URL
    public var backupLimit = 30
    public var backupInterval: TimeInterval = 15 * 60

    public init(directory: URL) { self.directory = directory }

    public var vaultURL: URL { directory.appending(path: "vault.vaultkeep") }
    public var backupsURL: URL { directory.appending(path: "Backups", directoryHint: .isDirectory) }
    var lockURL: URL { directory.appending(path: "vault.lock") }

    public var exists: Bool { FileManager.default.fileExists(atPath: vaultURL.path(percentEncoded: false)) }

    public func load() throws -> Data { try Data(contentsOf: vaultURL) }

    /// Merges the file on disk into `vault`, then writes it. Returns ids that changed in memory because another
    /// process had saved them, so the caller can refresh its UI.
    @discardableResult
    public func save(_ vault: UnlockedVault, now: Date = Date()) throws -> Set<UUID> {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        return try withExclusiveLock {
            var absorbed = Set<UUID>()
            if exists {
                let previous = try load()
                absorbed = try vault.absorb(previous)
                if try newestBackupDate().map({ now.timeIntervalSince($0) >= backupInterval }) ?? true {
                    try fm.createDirectory(at: backupsURL, withIntermediateDirectories: true)
                    try write(previous, to: backupsURL.appending(path: "vault-\(Self.stampFormatter.string(from: now)).vaultkeep"))
                    try pruneBackups()
                }
            }
            try write(try vault.serialized(), to: vaultURL)
            vault.markSaved()
            return absorbed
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

    /// Newest first.
    public func backups() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: backupsURL.path(percentEncoded: false)) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: backupsURL, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "vaultkeep" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private func pruneBackups() throws {
        for old in try backups().dropFirst(backupLimit) { try FileManager.default.removeItem(at: old) }
    }

    func newestBackupDate() throws -> Date? {
        try backups().first.flatMap {
            Self.stampFormatter.date(from: String($0.deletingPathExtension().lastPathComponent.dropFirst("vault-".count)))
        }
    }

    private func write(_ data: Data, to url: URL) throws {
        #if os(iOS)
        // The contents are already encrypted. Complete protection would make a save fail when the phone locks
        // in the middle of a sync or an AutoFill save, so the file stays readable after the first unlock.
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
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
