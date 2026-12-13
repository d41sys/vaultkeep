import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Errors raised by `VaultStore` when enforcing file-system safety, backup confinement, or integrity checks.
public enum VaultStoreError: Error, Equatable, Sendable, LocalizedError {
    case symlinkNotAllowed(path: String)
    case notRegularFile(path: String)
    case invalidBackupLocation
    case corruptedBackup
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .symlinkNotAllowed(let path):
            return "Refused to access symbolic link at \(path)."
        case .notRegularFile(let path):
            return "Expected a regular file at \(path)."
        case .invalidBackupLocation:
            return "Backup file must reside directly inside the store's Backups directory."
        case .corruptedBackup:
            return "Backup file could not be verified or decrypted."
        case .ioFailure(let message):
            return message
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
/// Every save writes atomically with private POSIX permissions (`0700` directories, `0600` files) and refuses
/// symbolic links on store paths via `O_NOFOLLOW`. Before overwriting, the previous file is copied into
/// `Backups` if the newest backup is older than `backupInterval`, keeping the newest `backupLimit`. Backups
/// are the same encrypted format, so they open with the same password or vault key.
public struct VaultStore: Sendable {
    public let directory: URL
    public var backupLimit = 30
    public var backupInterval: TimeInterval = 15 * 60

    private static let backupPrefix = "vault-"
    private static let quarantinePrefix = "vault.corrupted-"
    private static let vaultExtension = "vaultkeep"

    private static let millisPerDay: Int64 = 86_400_000
    private static let minSupportedMillis: Int64 = -62_167_219_200_000 // 0000-01-01T00:00:00.000Z
    private static let maxSupportedMillis: Int64 = 253_402_300_799_999 // 9999-12-31T23:59:59.999Z

    public init(directory: URL) { self.directory = directory }

    public var vaultURL: URL { directory.appending(path: "vault.vaultkeep") }
    public var backupsURL: URL { directory.appending(path: "Backups", directoryHint: .isDirectory) }
    var lockURL: URL { directory.appending(path: "vault.lock") }

    /// Returns `true` only when `directory` is a real directory and `vaultURL` is a regular file (never following symlinks).
    public var exists: Bool {
        var dirStat = stat()
        guard lstat(Self.normalizedPath(directory), &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR else {
            return false
        }
        var fileStat = stat()
        guard lstat(Self.normalizedPath(vaultURL), &fileStat) == 0,
              (fileStat.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        return true
    }

    public func load() throws -> Data {
        try rejectSymlink(at: directory)
        try rejectSymlink(at: vaultURL)
        return try readRegularFile(at: vaultURL)
    }

    /// Merges the file on disk into `vault`, then writes it. Returns ids that changed in memory because another
    /// process had saved them, so the caller can refresh its UI.
    @discardableResult
    public func save(_ vault: UnlockedVault, now: Date = Date()) throws -> Set<UUID> {
        try rejectSymlink(at: directory)
        try ensurePrivateDirectory(at: directory)
        return try withExclusiveLock {
            try rejectSymlink(at: vaultURL)
            var absorbed = Set<UUID>()
            if try regularFileExistsOrThrow(at: vaultURL) {
                let previous = try readRegularFile(at: vaultURL)
                absorbed = try vault.absorb(previous)
                let effectiveLimit = max(0, backupLimit)
                if effectiveLimit > 0 {
                    try rejectSymlink(at: backupsURL)
                    let shouldBackup = try newestBackupDate().map { now.timeIntervalSince($0) >= backupInterval } ?? true
                    if shouldBackup {
                        try ensurePrivateDirectory(at: backupsURL)
                        let stamp = Self.formatTimestamp(now)
                        let destination = try nextUniqueFilename(
                            in: backupsURL,
                            prefix: Self.backupPrefix,
                            stamp: stamp,
                            ext: Self.vaultExtension
                        )
                        try writeAtomicPrivate(previous, to: destination)
                        try pruneBackups()
                    }
                }
            }
            try writeAtomicPrivate(try vault.serialized(), to: vaultURL)
            return absorbed
        }
    }

    /// Newest first, ordered chronologically by parsed UTC timestamp and collision sequence number.
    public func backups() throws -> [URL] {
        try rejectSymlink(at: directory)
        try rejectSymlink(at: backupsURL)

        let backupsPath = Self.normalizedPath(backupsURL)
        var st = stat()
        if lstat(backupsPath, &st) != 0 {
            if errno == ENOENT { return [] }
            throw VaultStoreError.ioFailure("lstat(\(backupsPath)) failed: \(Self.errnoMessage(errno))")
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw VaultStoreError.ioFailure("Backups path is not a directory: \(backupsPath)")
        }

        let items = try FileManager.default.contentsOfDirectory(at: backupsURL, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == Self.vaultExtension }
        return items.sorted { lhs, rhs in
            let lhsName = lhs.lastPathComponent
            let rhsName = rhs.lastPathComponent
            let lhsParsed = Self.parseBackupFilename(lhsName)
            let rhsParsed = Self.parseBackupFilename(rhsName)
            switch (lhsParsed, rhsParsed) {
            case let (l?, r?):
                if l.date != r.date { return l.date > r.date }
                if l.sequence != r.sequence { return l.sequence > r.sequence }
                return lhsName > rhsName
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                return lhsName > rhsName
            }
        }
    }

    /// Verifies that `backupURL` is confined to `backupsURL`, is not a symlink, and decrypts cleanly with `vaultKey`.
    /// Returns the number of credentials contained in the backup.
    public func verifyBackup(at backupURL: URL, vaultKey: Data) throws -> Int {
        let (_, count) = try readAndVerifyBackup(at: backupURL, vaultKey: vaultKey)
        return count
    }

    /// Returns the newest backup in `backupsURL` that passes `verifyBackup(at:vaultKey:)`, or `nil` if none do.
    public func latestValidBackup(vaultKey: Data) throws -> URL? {
        for candidate in try backups() {
            do {
                _ = try verifyBackup(at: candidate, vaultKey: vaultKey)
                return candidate
            } catch VaultStoreError.corruptedBackup {
                continue
            }
        }
        return nil
    }

    /// Moves an existing live vault file to `vault.corrupted-<UTC stamp>.vaultkeep` with `0600` permissions.
    /// Returns `nil` when no vault file exists.
    @discardableResult
    public func quarantineCorruptedVault(now: Date = Date()) throws -> URL? {
        try rejectSymlink(at: directory)
        let dirPath = Self.normalizedPath(directory)
        var st = stat()
        if lstat(dirPath, &st) != 0 {
            if errno == ENOENT { return nil }
            throw VaultStoreError.ioFailure("lstat(\(dirPath)) failed: \(Self.errnoMessage(errno))")
        }
        return try withExclusiveLock {
            try quarantineCorruptedVaultUnlocked(now: now)
        }
    }

    /// Verifies `backupURL` under the store lock, quarantines any existing vault file, and atomically restores
    /// the backup to `vaultURL` with `0600` permissions. Returns the quarantined file URL if a vault existed.
    @discardableResult
    public func restoreBackup(at backupURL: URL, vaultKey: Data, now: Date = Date()) throws -> URL? {
        try validateBackupLocation(backupURL)
        return try withExclusiveLock {
            let (backupData, _) = try readAndVerifyBackup(at: backupURL, vaultKey: vaultKey)
            try rejectSymlink(at: vaultURL)
            let quarantined = try quarantineCorruptedVaultUnlocked(now: now)
            do {
                try writeAtomicPrivate(backupData, to: vaultURL)
            } catch {
                if let quarantined {
                    _ = rename(Self.normalizedPath(quarantined), Self.normalizedPath(vaultURL))
                }
                throw error
            }
            return quarantined
        }
    }

    func newestBackupDate() throws -> Date? {
        for url in try backups() {
            if let parsed = Self.parseBackupFilename(url.lastPathComponent) {
                return parsed.date
            }
        }
        return nil
    }

    // MARK: Locking & Recovery Internals

    private func withExclusiveLock<T>(_ body: () throws -> T) throws -> T {
        try rejectSymlink(at: directory)
        try ensurePrivateDirectory(at: directory)
        try rejectSymlink(at: lockURL)

        let path = Self.normalizedPath(lockURL)
        let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            throw Self.classifyOpenError(errno, path: path)
        }
        defer { _ = close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw VaultStoreError.ioFailure("fstat(\(path)) failed: \(Self.errnoMessage(errno))")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw VaultStoreError.notRegularFile(path: path)
        }
        if fchmod(fd, 0o600) != 0 {
            throw VaultStoreError.ioFailure("fchmod(\(path), 0600) failed: \(Self.errnoMessage(errno))")
        }

        while flock(fd, LOCK_EX) != 0 {
            let err = errno
            if err == EINTR { continue }
            throw VaultStoreError.ioFailure("flock(\(path)) failed: \(Self.errnoMessage(err))")
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }

    /// Must only be called while holding `withExclusiveLock`.
    private func quarantineCorruptedVaultUnlocked(now: Date) throws -> URL? {
        try rejectSymlink(at: directory)
        try rejectSymlink(at: vaultURL)

        let sourcePath = Self.normalizedPath(vaultURL)
        var st = stat()
        if lstat(sourcePath, &st) != 0 {
            if errno == ENOENT { return nil }
            throw VaultStoreError.ioFailure("lstat(\(sourcePath)) failed: \(Self.errnoMessage(errno))")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw VaultStoreError.notRegularFile(path: sourcePath)
        }

        let stamp = Self.formatTimestamp(now)
        let destination = try nextUniqueFilename(
            in: directory,
            prefix: Self.quarantinePrefix,
            stamp: stamp,
            ext: Self.vaultExtension
        )
        try rejectSymlink(at: destination)
        let destPath = Self.normalizedPath(destination)

        let fd = open(sourcePath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            throw Self.classifyOpenError(errno, path: sourcePath)
        }
        defer { _ = close(fd) }

        var fdStat = stat()
        guard fstat(fd, &fdStat) == 0 else {
            throw VaultStoreError.ioFailure("fstat(\(sourcePath)) failed: \(Self.errnoMessage(errno))")
        }
        guard (fdStat.st_mode & S_IFMT) == S_IFREG else {
            throw VaultStoreError.notRegularFile(path: sourcePath)
        }
        if fchmod(fd, 0o600) != 0 {
            throw VaultStoreError.ioFailure("fchmod(\(sourcePath), 0600) failed: \(Self.errnoMessage(errno))")
        }

        if rename(sourcePath, destPath) != 0 {
            throw VaultStoreError.ioFailure("rename(\(sourcePath), \(destPath)) failed: \(Self.errnoMessage(errno))")
        }
        return destination
    }

    private func pruneBackups() throws {
        let effectiveLimit = max(0, backupLimit)
        guard effectiveLimit > 0 else { return }
        for old in try backups().dropFirst(effectiveLimit) {
            let oldPath = Self.normalizedPath(old)
            if unlink(oldPath) != 0 && errno != ENOENT {
                throw VaultStoreError.ioFailure("unlink(\(oldPath)) failed: \(Self.errnoMessage(errno))")
            }
        }
    }

    private func validateBackupLocation(_ backupURL: URL) throws {
        guard backupURL.isFileURL else { throw VaultStoreError.invalidBackupLocation }
        try rejectSymlink(at: directory)
        try rejectSymlink(at: backupsURL)
        try rejectSymlink(at: backupURL)

        let rawPath = Self.normalizedPath(backupURL)
        guard !rawPath.isEmpty, rawPath != "/" else {
            throw VaultStoreError.invalidBackupLocation
        }
        guard !backupURL.pathComponents.contains(".."), !backupURL.pathComponents.contains(".") else {
            throw VaultStoreError.invalidBackupLocation
        }
        let rawName = URL(fileURLWithPath: rawPath).lastPathComponent
        guard !rawName.isEmpty, rawName != ".", rawName != "..", !rawName.contains("/") else {
            throw VaultStoreError.invalidBackupLocation
        }

        let standardizedBackup = backupURL.standardizedFileURL
        guard standardizedBackup.lastPathComponent == rawName else {
            throw VaultStoreError.invalidBackupLocation
        }
        let backupParent = Self.normalizedPath(standardizedBackup.deletingLastPathComponent().resolvingSymlinksInPath())
        let expectedParent = Self.normalizedPath(backupsURL.standardizedFileURL.resolvingSymlinksInPath())
        guard backupParent == expectedParent else {
            throw VaultStoreError.invalidBackupLocation
        }
    }

    private func readAndVerifyBackup(at backupURL: URL, vaultKey: Data) throws -> (data: Data, credentialCount: Int) {
        try validateBackupLocation(backupURL)
        let data = try readRegularFile(at: backupURL)
        guard vaultKey.count == 32 else {
            throw VaultStoreError.corruptedBackup
        }
        do {
            let unlocked = try UnlockedVault.open(data, vaultKey: vaultKey)
            return (data, unlocked.credentials.count)
        } catch {
            throw VaultStoreError.corruptedBackup
        }
    }

    private func nextUniqueFilename(in parent: URL, prefix: String, stamp: String, ext: String) throws -> URL {
        let base = parent.appending(path: "\(prefix)\(stamp).\(ext)")
        if !(try pathExistsNoFollow(at: base)) {
            return base
        }
        for seq in 1...999 {
            let suffix = seq < 100 ? Self.zeroPadded(seq, width: 2) : String(seq)
            let candidate = parent.appending(path: "\(prefix)\(stamp)-\(suffix).\(ext)")
            if !(try pathExistsNoFollow(at: candidate)) {
                return candidate
            }
        }
        throw VaultStoreError.ioFailure("Exhausted collision suffixes for timestamp \(stamp).")
    }

    // MARK: POSIX I/O & Symlink Hardening

    static func normalizedPath(_ url: URL) -> String {
        var path = url.path(percentEncoded: false)
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    private func rejectSymlink(at url: URL) throws {
        let path = Self.normalizedPath(url)
        var st = stat()
        if lstat(path, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw VaultStoreError.symlinkNotAllowed(path: path)
            }
            return
        }
        let err = errno
        if err == ENOENT {
            return
        }
        if err == ELOOP {
            throw VaultStoreError.symlinkNotAllowed(path: path)
        }
        throw VaultStoreError.ioFailure("lstat(\(path)) failed: \(Self.errnoMessage(err))")
    }

    private func pathExistsNoFollow(at url: URL) throws -> Bool {
        let path = Self.normalizedPath(url)
        var st = stat()
        if lstat(path, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw VaultStoreError.symlinkNotAllowed(path: path)
            }
            return true
        }
        let err = errno
        if err == ENOENT { return false }
        if err == ELOOP { throw VaultStoreError.symlinkNotAllowed(path: path) }
        throw VaultStoreError.ioFailure("lstat(\(path)) failed: \(Self.errnoMessage(err))")
    }

    private func regularFileExistsOrThrow(at url: URL) throws -> Bool {
        let path = Self.normalizedPath(url)
        var st = stat()
        if lstat(path, &st) == 0 {
            let fileType = st.st_mode & S_IFMT
            if fileType == S_IFLNK {
                throw VaultStoreError.symlinkNotAllowed(path: path)
            }
            guard fileType == S_IFREG else {
                throw VaultStoreError.notRegularFile(path: path)
            }
            return true
        }
        let err = errno
        if err == ENOENT { return false }
        if err == ELOOP { throw VaultStoreError.symlinkNotAllowed(path: path) }
        throw VaultStoreError.ioFailure("lstat(\(path)) failed: \(Self.errnoMessage(err))")
    }

    private func ensurePrivateDirectory(at url: URL) throws {
        try rejectSymlink(at: url)
        let path = Self.normalizedPath(url)

        var st = stat()
        if lstat(path, &st) != 0 {
            let err = errno
            if err == ENOENT {
                try FileManager.default.createDirectory(
                    atPath: path,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } else if err == ELOOP {
                throw VaultStoreError.symlinkNotAllowed(path: path)
            } else {
                throw VaultStoreError.ioFailure("lstat(\(path)) failed: \(Self.errnoMessage(err))")
            }
        }

        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw Self.classifyOpenError(errno, path: path)
        }
        defer { _ = close(fd) }
        if fchmod(fd, 0o700) != 0 {
            throw VaultStoreError.ioFailure("fchmod(\(path), 0700) failed: \(Self.errnoMessage(errno))")
        }
    }

    private func readRegularFile(at url: URL) throws -> Data {
        try rejectSymlink(at: url)
        let path = Self.normalizedPath(url)
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            throw Self.classifyOpenError(errno, path: path)
        }
        defer { _ = close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw VaultStoreError.ioFailure("fstat(\(path)) failed: \(Self.errnoMessage(errno))")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw VaultStoreError.notRegularFile(path: path)
        }

        var data = Data()
        if st.st_size > 0, st.st_size <= Int64(Int.max) {
            data.reserveCapacity(Int(st.st_size))
        }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return read(fd, base, raw.count)
            }
            if count > 0 {
                data.append(contentsOf: buffer[0..<count])
            } else if count == 0 {
                break
            } else {
                let err = errno
                if err == EINTR { continue }
                throw VaultStoreError.ioFailure("read(\(path)) failed: \(Self.errnoMessage(err))")
            }
        }
        return data
    }

    private func writeAtomicPrivate(_ data: Data, to targetURL: URL) throws {
        let parentURL = targetURL.deletingLastPathComponent()
        try rejectSymlink(at: parentURL)
        try rejectSymlink(at: targetURL)

        let targetPath = Self.normalizedPath(targetURL)
        let tmpURL = parentURL.appending(path: ".\(targetURL.lastPathComponent).tmp-\(UUID().uuidString)")
        let tmpPath = Self.normalizedPath(tmpURL)

        let fd = open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            throw Self.classifyOpenError(errno, path: tmpPath)
        }

        var fdClosed = false
        var renamed = false
        defer {
            if !fdClosed { _ = close(fd) }
            if !renamed { _ = unlink(tmpPath) }
        }

        if fchmod(fd, 0o600) != 0 {
            throw VaultStoreError.ioFailure("fchmod(\(tmpPath), 0600) failed: \(Self.errnoMessage(errno))")
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    throw VaultStoreError.ioFailure("write(\(tmpPath)) failed: \(Self.errnoMessage(err))")
                } else {
                    throw VaultStoreError.ioFailure("write(\(tmpPath)) returned 0 bytes.")
                }
            }
        }

        while fsync(fd) != 0 {
            let err = errno
            if err == EINTR { continue }
            throw VaultStoreError.ioFailure("fsync(\(tmpPath)) failed: \(Self.errnoMessage(err))")
        }

        fdClosed = true
        if close(fd) != 0 {
            throw VaultStoreError.ioFailure("close(\(tmpPath)) failed: \(Self.errnoMessage(errno))")
        }

        #if os(iOS)
        // The contents are already encrypted. Complete protection would make a save fail when the phone locks
        // in the middle of a sync or an AutoFill save, so the file stays readable after the first unlock.
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: tmpPath
        )
        #endif

        try rejectSymlink(at: targetURL)
        if rename(tmpPath, targetPath) != 0 {
            throw VaultStoreError.ioFailure("rename(\(tmpPath), \(targetPath)) failed: \(Self.errnoMessage(errno))")
        }
        renamed = true
    }

    private static func classifyOpenError(_ err: Int32, path: String) -> VaultStoreError {
        if isPotentialSymlinkOpenError(err) {
            var st = stat()
            if lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                return .symlinkNotAllowed(path: path)
            }
            if err == ELOOP {
                return .symlinkNotAllowed(path: path)
            }
        }
        return .ioFailure("open(\(path)) failed: \(errnoMessage(err))")
    }

    private static func isPotentialSymlinkOpenError(_ err: Int32) -> Bool {
        #if canImport(Darwin)
        return err == ELOOP || err == ENOTDIR || err == EFTYPE
        #else
        return err == ELOOP || err == ENOTDIR
        #endif
    }

    private static func errnoMessage(_ err: Int32) -> String {
        guard let cString = strerror(err) else { return "errno \(err)" }
        return String(cString: cString)
    }

    // MARK: Stateless UTC Gregorian Timestamp Formatting & Parsing

    /// Formats `date` in UTC ISO-8601 basic format `yyyyMMddTHHmmss.SSSZ` using pure integer calendar math.
    static func formatTimestamp(_ date: Date) -> String {
        let rawInterval = date.timeIntervalSince1970
        let totalMillis: Int64
        if rawInterval.isNaN {
            totalMillis = 0
        } else {
            let scaled = (rawInterval * 1000.0).rounded()
            if scaled <= Double(minSupportedMillis) {
                totalMillis = minSupportedMillis
            } else if scaled >= Double(maxSupportedMillis) {
                totalMillis = maxSupportedMillis
            } else {
                totalMillis = Int64(scaled)
            }
        }

        let (daysSinceEpoch, msOfDay) = floorDivMod(totalMillis, millisPerDay)
        let (year, month, day) = civilFromDays(daysSinceEpoch)
        let secOfDay = Int(msOfDay / 1000)
        let millisecond = Int(msOfDay % 1000)
        let hour = secOfDay / 3600
        let minute = (secOfDay % 3600) / 60
        let second = secOfDay % 60

        return "\(zeroPadded(year, width: 4))\(zeroPadded(month, width: 2))\(zeroPadded(day, width: 2))T"
            + "\(zeroPadded(hour, width: 2))\(zeroPadded(minute, width: 2))\(zeroPadded(second, width: 2))."
            + "\(zeroPadded(millisecond, width: 3))Z"
    }

    /// Parses a strict UTC ISO-8601 basic timestamp `yyyyMMddTHHmmss.SSSZ` into a `Date`.
    static func parseTimestamp(_ stamp: String) -> Date? {
        let bytes = Array(stamp.utf8)
        guard bytes.count == 20 else { return nil }
        guard bytes[8] == UInt8(ascii: "T"),
              bytes[15] == UInt8(ascii: "."),
              bytes[19] == UInt8(ascii: "Z") else {
            return nil
        }
        guard let year = parseASCIIInt(bytes[0..<4]),
              let month = parseASCIIInt(bytes[4..<6]),
              let day = parseASCIIInt(bytes[6..<8]),
              let hour = parseASCIIInt(bytes[9..<11]),
              let minute = parseASCIIInt(bytes[11..<13]),
              let second = parseASCIIInt(bytes[13..<15]),
              let millisecond = parseASCIIInt(bytes[16..<19]) else {
            return nil
        }

        guard (1...12).contains(month),
              (1...daysInMonth(year: year, month: month)).contains(day),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...59).contains(second),
              (0...999).contains(millisecond) else {
            return nil
        }

        let days = daysFromCivil(year: year, month: month, day: day)
        let msOfDay = Int64(hour) * 3_600_000
            + Int64(minute) * 60_000
            + Int64(second) * 1_000
            + Int64(millisecond)
        let totalMillis = days * millisPerDay + msOfDay
        return Date(timeIntervalSince1970: Double(totalMillis) / 1000.0)
    }

    /// Parses `vault-yyyyMMddTHHmmss.SSSZ.vaultkeep` or `vault-yyyyMMddTHHmmss.SSSZ-NN.vaultkeep` (`1...999`).
    static func parseBackupFilename(_ filename: String) -> (date: Date, sequence: Int)? {
        let suffix = ".\(vaultExtension)"
        guard filename.hasPrefix(backupPrefix), filename.hasSuffix(suffix) else {
            return nil
        }
        let bodyStart = filename.index(filename.startIndex, offsetBy: backupPrefix.count)
        let bodyEnd = filename.index(filename.endIndex, offsetBy: -suffix.count)
        guard bodyStart <= bodyEnd else { return nil }

        let bodyBytes = Array(filename[bodyStart..<bodyEnd].utf8)
        guard bodyBytes.count >= 20 else { return nil }

        guard let stampString = String(bytes: bodyBytes[0..<20], encoding: .utf8),
              let date = parseTimestamp(stampString) else {
            return nil
        }

        if bodyBytes.count == 20 {
            return (date, 0)
        }

        guard bodyBytes[20] == UInt8(ascii: "-") else { return nil }
        let seqSlice = bodyBytes[21...]
        guard (1...3).contains(seqSlice.count),
              let seq = parseASCIIInt(seqSlice),
              (1...999).contains(seq) else {
            return nil
        }
        return (date, seq)
    }

    private static func floorDivMod(_ a: Int64, _ b: Int64) -> (quotient: Int64, remainder: Int64) {
        var q = a / b
        var r = a % b
        if r < 0 {
            r += b
            q -= 1
        }
        return (q, r)
    }

    private static func civilFromDays(_ daysSinceEpoch: Int64) -> (year: Int, month: Int, day: Int) {
        let z = daysSinceEpoch + 719_468
        let era = floorDivMod(z, 146_097).quotient
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = Int(doy - (153 * mp + 2) / 5 + 1)
        let month = Int(mp < 10 ? mp + 3 : mp - 9)
        let year = Int(y + (month <= 2 ? 1 : 0))
        return (year, month, day)
    }

    private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
        let y = Int64(year) - (month <= 2 ? 1 : 0)
        let era = floorDivMod(y, 400).quotient
        let yoe = y - era * 400
        let mAdj = Int64(month > 2 ? month - 3 : month + 9)
        let doy = (153 * mAdj + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func isLeapYear(_ year: Int) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return isLeapYear(year) ? 29 : 28
        default: return 0
        }
    }

    private static func parseASCIIInt(_ bytes: ArraySlice<UInt8>) -> Int? {
        guard !bytes.isEmpty else { return nil }
        var result = 0
        for b in bytes {
            guard b >= UInt8(ascii: "0"), b <= UInt8(ascii: "9") else { return nil }
            result = result * 10 + Int(b - UInt8(ascii: "0"))
        }
        return result
    }

    private static func zeroPadded(_ value: Int, width: Int) -> String {
        let s = String(value)
        if s.count >= width { return s }
        return String(repeating: "0", count: width - s.count) + s
    }
}
