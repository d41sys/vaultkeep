#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

public enum VaultStoreError: Error, LocalizedError, Equatable, Sendable {
    case vaultNotFound
    case invalidBackupURL
    case symlinkNotAllowed

    public var errorDescription: String? {
        switch self {
        case .vaultNotFound:
            "There is no vault file to back up yet."
        case .invalidBackupURL:
            "That file is not a valid backup in this vault’s Backups folder."
        case .symlinkNotAllowed:
            "Symbolic links are not allowed for vault or backup files."
        }
    }
}

/// Owns the vault file and its encrypted backups in one directory (the App Group container in the apps):
///
///     <dir>/vault.vaultkeep
///     <dir>/Backups/vault-<UTC timestamp>.vaultkeep
///
/// Several processes write the same file (the app and its AutoFill extension). `save` therefore takes an
/// exclusive `flock` on `<dir>/vault.lock`, merges whatever is on disk into the in-memory vault (`absorb`, a
/// conflict-free merge), and only then writes, so neither process can overwrite the other's changes.
///
/// Every save writes atomically with `0600` permissions inside `0700` directories. Before overwriting, the
/// previous file is copied into Backups if the newest backup is older than `backupInterval`, keeping the newest
/// `backupLimit`. Backups are the same encrypted format, so they open with the same password.
public struct VaultStore: Sendable {
    public let directory: URL
    public var backupLimit = 30
    public var backupInterval: TimeInterval = 15 * 60

    public init(directory: URL) { self.directory = directory }

    public var vaultURL: URL { directory.appending(path: "vault.vaultkeep") }
    public var backupsURL: URL { directory.appending(path: "Backups", directoryHint: .isDirectory) }
    var lockURL: URL { directory.appending(path: "vault.lock") }

    public var exists: Bool { FileManager.default.fileExists(atPath: vaultURL.path(percentEncoded: false)) }

    public func load() throws -> Data {
        try readRegularFile(at: vaultURL)
    }

    /// Merges the file on disk into `vault`, then writes it. Returns ids that changed in memory because another
    /// process had saved them, so the caller can refresh its UI.
    @discardableResult
    public func save(_ vault: UnlockedVault, now: Date = Date()) throws -> Set<UUID> {
        try ensureDirectory(directory)
        return try withExclusiveLock {
            var absorbed = Set<UUID>()
            if exists {
                let previous = try load()
                absorbed = try vault.absorb(previous)
                if try newestBackupDate().map({ now.timeIntervalSince($0) >= backupInterval }) ?? true {
                    _ = try writeBackup(previous, now: now)
                }
            }
            try write(try vault.serialized(), to: vaultURL)
            return absorbed
        }
    }

    /// Writes an encrypted backup snapshot of the current on-disk vault file immediately.
    @discardableResult
    public func createBackup(now: Date = Date()) throws -> URL {
        try ensureDirectory(directory)
        return try withExclusiveLock {
            guard exists else { throw VaultStoreError.vaultNotFound }
            let current = try load()
            return try writeBackup(current, now: now)
        }
    }

    /// Loads an encrypted backup file from `backupsURL`, refusing path traversal and symlinks.
    public func loadBackup(at url: URL) throws -> Data {
        guard url.pathExtension == "vaultkeep" else { throw VaultStoreError.invalidBackupURL }
        let resolvedParent = url.resolvingSymlinksInPath().deletingLastPathComponent()
        let resolvedBackups = backupsURL.resolvingSymlinksInPath()
        guard resolvedParent == resolvedBackups else { throw VaultStoreError.invalidBackupURL }
        return try readRegularFile(at: url)
    }

    private func withExclusiveLock<T>(_ body: () throws -> T) throws -> T {
        let fd = open(lockURL.path(percentEncoded: false), O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            if errno == ELOOP { throw VaultStoreError.symlinkNotAllowed }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = close(fd) }
        guard fchmod(fd, 0o600) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }

    /// Newest first.
    public func backups() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: backupsURL.path(percentEncoded: false)) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: backupsURL, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "vaultkeep" }
            .sorted {
                $0.deletingPathExtension().lastPathComponent > $1.deletingPathExtension().lastPathComponent
            }
    }

    /// Extracts the UTC timestamp from a backup filename, stripping any same-millisecond `-NNN` suffix.
    public static func backupDate(for url: URL) -> Date? {
        let stem = url.deletingPathExtension().lastPathComponent
        guard stem.hasPrefix("vault-") else { return nil }
        var raw = String(stem.dropFirst("vault-".count))
        if let dash = raw.lastIndex(of: "-") {
            let suffix = raw[raw.index(after: dash)...]
            if !suffix.isEmpty, suffix.allSatisfy({ $0.isASCII && $0.isNumber }) {
                raw = String(raw[..<dash])
            }
        }
        return stampFormatter.date(from: raw)
    }

    private func writeBackup(_ data: Data, now: Date) throws -> URL {
        try ensureDirectory(backupsURL)
        let target = try uniqueBackupURL(for: now)
        try write(data, to: target)
        try pruneBackups()
        return target
    }

    private func uniqueBackupURL(for now: Date) throws -> URL {
        let base = "vault-\(Self.stampFormatter.string(from: now))"
        let first = backupsURL.appending(path: "\(base).vaultkeep")
        var st = stat()
        if lstat(first.path(percentEncoded: false), &st) != 0 && errno == ENOENT {
            return first
        }
        for index in 1...999 {
            let candidate = backupsURL.appending(path: String(format: "%@-%03d.vaultkeep", base, index))
            if lstat(candidate.path(percentEncoded: false), &st) != 0 && errno == ENOENT {
                return candidate
            }
        }
        throw POSIXError(.EEXIST)
    }

    private func pruneBackups() throws {
        for old in try backups().dropFirst(backupLimit) { try FileManager.default.removeItem(at: old) }
    }

    func newestBackupDate() throws -> Date? {
        try backups().first.flatMap(Self.backupDate(for:))
    }

    private func ensureDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let path = url.path(percentEncoded: false)
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP { throw VaultStoreError.symlinkNotAllowed }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = close(fd) }
        guard fchmod(fd, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func readRegularFile(at url: URL) throws -> Data {
        let path = url.path(percentEncoded: false)
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP { throw VaultStoreError.symlinkNotAllowed }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw VaultStoreError.invalidBackupURL
        }

        var result = Data()
        if st.st_size > 0, st.st_size <= Int64(Int.max) {
            result.reserveCapacity(Int(st.st_size))
        }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { buf in
                #if canImport(Darwin)
                Darwin.read(fd, buf.baseAddress, buf.count)
                #else
                Glibc.read(fd, buf.baseAddress, buf.count)
                #endif
            }
            if count > 0 {
                result.append(contentsOf: buffer[..<count])
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        return result
    }

    private func write(_ data: Data, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        let tempURL = parent.appending(path: ".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        let tempPath = tempURL.path(percentEncoded: false)
        let destPath = url.path(percentEncoded: false)

        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

        var closed = false
        var committed = false
        defer {
            if !closed { _ = close(fd) }
            if !committed { _ = unlink(tempPath) }
        }

        guard fchmod(fd, 0o600) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        if !data.isEmpty {
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var offset = 0
                let total = rawBuffer.count
                while offset < total {
                    let written: Int
                    #if canImport(Darwin)
                    written = Darwin.write(fd, base.advanced(by: offset), total - offset)
                    #else
                    written = Glibc.write(fd, base.advanced(by: offset), total - offset)
                    #endif
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    if written == 0 {
                        throw POSIXError(.EIO)
                    }
                    offset += written
                }
            }
        }

        while fsync(fd) != 0 {
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        closed = true
        if close(fd) != 0 && errno != EINTR {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        #if os(iOS)
        // The contents are already encrypted. Complete protection would make a save fail when the phone locks
        // in the middle of a sync or an AutoFill save, so the file stays readable after the first unlock.
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: tempPath
        )
        #endif

        guard rename(tempPath, destPath) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        committed = true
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
