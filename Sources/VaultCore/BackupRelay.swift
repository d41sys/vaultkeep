import CryptoKit
import Darwin
import Foundation

public struct BackupSnapshotEnvelope: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var vaultID: UUID
    public var createdAtSeconds: Int64
    public var byteCount: Int
    public var sha256Hex: String
    public var vaultPayloadBase64: String

    public init(version: Int = Self.currentVersion, vaultID: UUID, createdAtSeconds: Int64,
                byteCount: Int, sha256Hex: String, vaultPayloadBase64: String) {
        self.version = version
        self.vaultID = vaultID
        self.createdAtSeconds = createdAtSeconds
        self.byteCount = byteCount
        self.sha256Hex = sha256Hex
        self.vaultPayloadBase64 = vaultPayloadBase64
    }
}

public enum BackupRelayError: Error, Equatable, Sendable, LocalizedError {
    case invalidDestination(String)
    case symlinkRejected(String)
    case notRegularFile(String)
    case archiveTooLarge(limitBytes: Int)
    case corruptedArchive(String)
    case unsupportedVersion(Int)
    case checksumMismatch
    case vaultIDMismatch
    case invalidVaultPayload
    case invalidRetentionLimit(Int)
    case invalidUploadArgument(String)
    case ioFailed(errno: Int32, operation: String)

    public var errorDescription: String? {
        switch self {
        case .invalidDestination(let reason):
            reason
        case .symlinkRejected(let path):
            "Refused to follow symbolic link at “\(path)”."
        case .notRegularFile(let path):
            "Expected a regular file at “\(path)”."
        case .archiveTooLarge(let limitBytes):
            "Backup file exceeds the \(limitBytes / (1024 * 1024)) MiB safety limit."
        case .corruptedArchive(let reason):
            reason
        case .unsupportedVersion(let version):
            "This backup was written by a newer version of VaultKeep (format \(version))."
        case .checksumMismatch:
            "Backup SHA-256 verification failed. The file may be corrupted."
        case .vaultIDMismatch:
            "The backup envelope vault ID does not match the encrypted vault payload."
        case .invalidVaultPayload:
            "The vault data is not a valid encrypted VaultKeep file."
        case .invalidRetentionLimit(let limit):
            "Retention limit \(limit) must be between \(BackupRelay.validRetentionRange.lowerBound) and \(BackupRelay.validRetentionRange.upperBound)."
        case .invalidUploadArgument(let reason):
            reason
        case .ioFailed(let code, let operation):
            "Backup \(operation) failed (\(String(cString: strerror(code))))."
        }
    }
}

/// TOCTOU-hardened encrypted backup relay using descriptor-relative POSIX I/O.
public enum BackupRelay {
    public struct SnapshotInfo: Identifiable, Equatable, Sendable {
        public var id: String { fileName }
        public let url: URL
        public let fileName: String
        public let vaultID: UUID
        public let createdAt: Date
        public let byteCount: Int
        public let sha256Hex: String

        public init(url: URL, fileName: String, vaultID: UUID, createdAt: Date,
                    byteCount: Int, sha256Hex: String) {
            self.url = url
            self.fileName = fileName
            self.vaultID = vaultID
            self.createdAt = createdAt
            self.byteCount = byteCount
            self.sha256Hex = sha256Hex
        }
    }

    public struct VerifiedSnapshot: Equatable, Sendable {
        public let info: SnapshotInfo
        public let vaultData: Data

        public init(info: SnapshotInfo, vaultData: Data) {
            self.info = info
            self.vaultData = vaultData
        }
    }

    public struct SnapshotAuditEntry: Identifiable, Equatable, Sendable {
        public var id: String { fileName }
        public let url: URL
        public let fileName: String
        public let isValid: Bool
        public let info: SnapshotInfo?
        public let errorDescription: String?

        public init(url: URL, fileName: String, isValid: Bool, info: SnapshotInfo?, errorDescription: String?) {
            self.url = url
            self.fileName = fileName
            self.isValid = isValid
            self.info = info
            self.errorDescription = errorDescription
        }
    }

    public enum UploadTool: String, CaseIterable, Identifiable, Sendable {
        case rsync
        case sftp

        public var id: String { rawValue }

        public var displayName: String {
            switch self {
            case .rsync: "rsync"
            case .sftp: "sftp"
            }
        }
    }

    public struct ExtractedBackup: Equatable, Sendable {
        public let vaultID: UUID
        public let vaultData: Data
        public let sha256Hex: String
        public let isEnvelope: Bool

        public init(vaultID: UUID, vaultData: Data, sha256Hex: String, isEnvelope: Bool) {
            self.vaultID = vaultID
            self.vaultData = vaultData
            self.sha256Hex = sha256Hex
            self.isEnvelope = isEnvelope
        }
    }

    public static let fileExtension = "vkbackup"
    public static let filePrefix = "vaultkeep-"
    public static let maxArchiveBytes = 64 * 1024 * 1024
    public static let validRetentionRange = 1...100

    // MARK: Relay (Atomic Write + Verify + Prune)

    @discardableResult
    public static func relaySnapshot(vaultData: Data, to directory: URL,
                                     keepLast: Int = 15, now: Date = Date()) throws -> SnapshotInfo {
        guard validRetentionRange.contains(keepLast) else {
            throw BackupRelayError.invalidRetentionLimit(keepLast)
        }
        guard vaultData.count <= maxArchiveBytes else {
            throw BackupRelayError.archiveTooLarge(limitBytes: maxArchiveBytes)
        }

        let vaultID: UUID
        do {
            vaultID = try UnlockedVault.vaultID(in: vaultData)
        } catch {
            throw BackupRelayError.invalidVaultPayload
        }

        let digestHex = sha256Hex(of: vaultData)
        let createdSeconds = Int64(now.timeIntervalSince1970)
        let envelope = BackupSnapshotEnvelope(
            version: BackupSnapshotEnvelope.currentVersion,
            vaultID: vaultID,
            createdAtSeconds: createdSeconds,
            byteCount: vaultData.count,
            sha256Hex: digestHex,
            vaultPayloadBase64: vaultData.base64EncodedString()
        )
        let encoded = try JSONEncoder.canonical.encode(envelope)
        guard encoded.count <= maxArchiveBytes else {
            throw BackupRelayError.archiveTooLarge(limitBytes: maxArchiveBytes)
        }

        // Open destination directory ONCE with O_NOFOLLOW (trailing slashes stripped).
        let dirFD = try openDirectoryDescriptor(at: directory)
        defer { _ = close(dirFD) }

        let tempName = ".vaultkeep-tmp-\(randomHex(byteCount: 8)).tmp"
        let finalName = try uniqueSnapshotFileName(in: dirFD, now: now)

        let tempFD = openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard tempFD >= 0 else {
            let err = errno
            if err == ELOOP { throw BackupRelayError.symlinkRejected(tempName) }
            throw BackupRelayError.ioFailed(errno: err, operation: "create temporary snapshot")
        }

        var tempNeedsCleanup = true
        defer {
            if tempNeedsCleanup {
                _ = unlinkat(dirFD, tempName, 0)
            }
        }

        do {
            try writeAll(encoded, to: tempFD)
            try fsyncDescriptor(tempFD)
            guard close(tempFD) == 0 else {
                throw BackupRelayError.ioFailed(errno: errno, operation: "close temporary snapshot")
            }
        } catch {
            _ = close(tempFD)
            throw error
        }

        guard renameat(dirFD, tempName, dirFD, finalName) == 0 else {
            throw BackupRelayError.ioFailed(errno: errno, operation: "promote snapshot")
        }
        tempNeedsCleanup = false
        _ = fsync(dirFD)

        // Read back & verify the newly promoted snapshot via descriptor-relative openat BEFORE pruning.
        let verified = try verifySnapshot(named: finalName, in: dirFD, directoryURL: directory)
        guard verified.info.vaultID == vaultID,
              verified.info.sha256Hex == digestHex,
              verified.info.byteCount == vaultData.count else {
            throw BackupRelayError.checksumMismatch
        }

        // Prune older snapshots beyond `keepLast` using descriptor-relative unlinkat.
        let existingNames = try listSnapshotFileNames(in: dirFD)
        for oldName in existingNames.dropFirst(keepLast) {
            if oldName == finalName { continue }
            guard unlinkat(dirFD, oldName, 0) == 0 || errno == ENOENT else {
                throw BackupRelayError.ioFailed(errno: errno, operation: "prune old snapshot")
            }
        }
        _ = fsync(dirFD)

        return verified.info
    }

    // MARK: Verification, Listing & Extraction

    public static func verifySnapshot(at url: URL) throws -> VerifiedSnapshot {
        let rawData = try readRegularFileSafely(at: url)
        return try decodeAndVerifyEnvelope(rawData, fileURL: url)
    }

    public static func auditSnapshots(in directory: URL) throws -> [SnapshotAuditEntry] {
        let dirFD = try openDirectoryDescriptor(at: directory)
        defer { _ = close(dirFD) }

        let names = try listSnapshotFileNames(in: dirFD)
        return names.map { name in
            let fileURL = directory.appending(path: name)
            do {
                let verified = try verifySnapshot(named: name, in: dirFD, directoryURL: directory)
                return SnapshotAuditEntry(url: fileURL, fileName: name, isValid: true,
                                          info: verified.info, errorDescription: nil)
            } catch {
                return SnapshotAuditEntry(url: fileURL, fileName: name, isValid: false,
                                          info: nil, errorDescription: error.localizedDescription)
            }
        }
    }

    public static func listSnapshots(in directory: URL) throws -> [SnapshotInfo] {
        try auditSnapshots(in: directory).compactMap { $0.isValid ? $0.info : nil }
    }

    /// Reads either a `.vkbackup` envelope (verifying SHA-256 and vault ID) or a raw `.vaultkeep` file.
    /// Always enforces `O_NOFOLLOW`, `S_IFREG`, and `maxArchiveBytes`.
    public static func extractVaultData(from url: URL) throws -> ExtractedBackup {
        let rawData = try readRegularFileSafely(at: url)
        if url.pathExtension.lowercased() == fileExtension {
            let verified = try decodeAndVerifyEnvelope(rawData, fileURL: url)
            return ExtractedBackup(
                vaultID: verified.info.vaultID,
                vaultData: verified.vaultData,
                sha256Hex: verified.info.sha256Hex,
                isEnvelope: true
            )
        }

        if let envelope = try? JSONDecoder().decode(BackupSnapshotEnvelope.self, from: rawData) {
            let verified = try verifyEnvelope(envelope, fileURL: url)
            return ExtractedBackup(
                vaultID: verified.info.vaultID,
                vaultData: verified.vaultData,
                sha256Hex: verified.info.sha256Hex,
                isEnvelope: true
            )
        }

        do {
            let vaultID = try UnlockedVault.vaultID(in: rawData)
            return ExtractedBackup(
                vaultID: vaultID,
                vaultData: rawData,
                sha256Hex: sha256Hex(of: rawData),
                isEnvelope: false
            )
        } catch {
            throw BackupRelayError.corruptedArchive("The selected file is not a valid VaultKeep backup or vault.")
        }
    }

    // MARK: Copy-Only Remote Upload Command Builder (Never Executes Shell)

    public static func remoteUploadCommand(kind: UploadTool, localFile: URL, remoteTarget: String) throws -> String {
        let localPath = localFile.path(percentEncoded: false)
        guard !localPath.isEmpty else {
            throw BackupRelayError.invalidUploadArgument("Local backup file path is empty.")
        }
        guard !containsControlCharacters(localPath) else {
            throw BackupRelayError.invalidUploadArgument("Local file path cannot contain control characters.")
        }
        guard !containsControlCharacters(remoteTarget) else {
            throw BackupRelayError.invalidUploadArgument("Remote destination cannot contain control characters.")
        }

        let trimmedTarget = remoteTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTarget.isEmpty else {
            throw BackupRelayError.invalidUploadArgument("Enter a remote destination (for example, user@host:/backups/).")
        }
        guard !trimmedTarget.hasPrefix("-") else {
            throw BackupRelayError.invalidUploadArgument("Remote destination cannot start with '-'.")
        }

        switch kind {
        case .rsync:
            return "rsync -avz -- \(posixSingleQuote(localPath)) \(posixSingleQuote(trimmedTarget))"
        case .sftp:
            let escapedPutPath = localPath
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let putCommand = "put \"\(escapedPutPath)\""
            return "sftp -- \(posixSingleQuote(trimmedTarget)) <<< \(posixSingleQuote(putCommand))"
        }
    }

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Descriptor-Relative POSIX Helpers

    private static func normalizedPathWithoutTrailingSlashes(for url: URL) throws -> String {
        var path = url.path(percentEncoded: false)
        guard !path.isEmpty else {
            throw BackupRelayError.invalidDestination("Destination path is empty.")
        }
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    private static func openDirectoryDescriptor(at url: URL) throws -> Int32 {
        let path = try normalizedPathWithoutTrailingSlashes(for: url)
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP { throw BackupRelayError.symlinkRejected(path) }
            if err == ENOTDIR {
                var lst = stat()
                if lstat(path, &lst) == 0, (lst.st_mode & S_IFMT) == S_IFLNK {
                    throw BackupRelayError.symlinkRejected(path)
                }
                throw BackupRelayError.invalidDestination("Destination “\(path)” is not a directory.")
            }
            throw BackupRelayError.ioFailed(errno: err, operation: "open destination directory")
        }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let err = errno
            _ = close(fd)
            throw BackupRelayError.ioFailed(errno: err, operation: "stat destination directory")
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            _ = close(fd)
            throw BackupRelayError.invalidDestination("Destination “\(path)” is not a directory.")
        }
        return fd
    }

    private static func readRegularFileSafely(at url: URL) throws -> Data {
        let path = try normalizedPathWithoutTrailingSlashes(for: url)
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP { throw BackupRelayError.symlinkRejected(path) }
            throw BackupRelayError.ioFailed(errno: err, operation: "open snapshot")
        }
        defer { _ = close(fd) }
        return try readRegularFileDescriptor(fd, displayPath: path)
    }

    private static func verifySnapshot(named fileName: String, in dirFD: Int32,
                                       directoryURL: URL) throws -> VerifiedSnapshot {
        let fd = openat(dirFD, fileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP { throw BackupRelayError.symlinkRejected(fileName) }
            throw BackupRelayError.ioFailed(errno: err, operation: "open snapshot for verification")
        }
        defer { _ = close(fd) }
        let rawData = try readRegularFileDescriptor(fd, displayPath: fileName)
        return try decodeAndVerifyEnvelope(rawData, fileURL: directoryURL.appending(path: fileName))
    }

    private static func readRegularFileDescriptor(_ fd: Int32, displayPath: String) throws -> Data {
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw BackupRelayError.ioFailed(errno: errno, operation: "stat snapshot")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw BackupRelayError.notRegularFile(displayPath)
        }
        guard st.st_size >= 0 && st.st_size <= Int64(maxArchiveBytes) else {
            throw BackupRelayError.archiveTooLarge(limitBytes: maxArchiveBytes)
        }

        let expectedSize = Int(st.st_size)
        var result = Data()
        result.reserveCapacity(min(expectedSize, 1024 * 1024))

        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = buffer.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return 0 }
                return read(fd, base, ptr.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw BackupRelayError.ioFailed(errno: errno, operation: "read snapshot")
            }
            if n == 0 {
                break
            }
            if result.count + n > maxArchiveBytes {
                throw BackupRelayError.archiveTooLarge(limitBytes: maxArchiveBytes)
            }
            result.append(contentsOf: buffer[0..<n])
        }
        return result
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let remaining = rawBuffer.count - totalWritten
                let n = write(fd, base.advanced(by: totalWritten), remaining)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw BackupRelayError.ioFailed(errno: errno, operation: "write snapshot")
                }
                if n == 0 {
                    throw BackupRelayError.ioFailed(errno: EIO, operation: "write snapshot")
                }
                totalWritten += n
            }
        }
    }

    private static func fsyncDescriptor(_ fd: Int32) throws {
        while fsync(fd) != 0 {
            if errno == EINTR { continue }
            throw BackupRelayError.ioFailed(errno: errno, operation: "sync snapshot to disk")
        }
    }

    private static func listSnapshotFileNames(in dirFD: Int32) throws -> [String] {
        let dupFD = dup(dirFD)
        guard dupFD >= 0 else {
            throw BackupRelayError.ioFailed(errno: errno, operation: "duplicate directory descriptor")
        }
        guard let dir = fdopendir(dupFD) else {
            let err = errno
            _ = close(dupFD)
            throw BackupRelayError.ioFailed(errno: err, operation: "list backup directory")
        }
        defer { _ = closedir(dir) }

        var names: [String] = []
        let suffix = ".\(fileExtension)"
        while let entry = readdir(dir) {
            var ent = entry.pointee
            let nameLength = Int(ent.d_namlen)
            let name = withUnsafePointer(to: &ent.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: nameLength + 1) { cStr in
                    String(cString: cStr)
                }
            }
            if name == "." || name == ".." || name.hasPrefix(".") { continue }
            if name.hasSuffix(suffix) {
                names.append(name)
            }
        }
        return names.sorted(by: >)
    }

    private static func decodeAndVerifyEnvelope(_ rawData: Data, fileURL: URL) throws -> VerifiedSnapshot {
        let envelope: BackupSnapshotEnvelope
        do {
            envelope = try JSONDecoder().decode(BackupSnapshotEnvelope.self, from: rawData)
        } catch {
            throw BackupRelayError.corruptedArchive("The backup envelope JSON is malformed.")
        }
        return try verifyEnvelope(envelope, fileURL: fileURL)
    }

    private static func verifyEnvelope(_ envelope: BackupSnapshotEnvelope, fileURL: URL) throws -> VerifiedSnapshot {
        guard envelope.version == BackupSnapshotEnvelope.currentVersion else {
            throw BackupRelayError.unsupportedVersion(envelope.version)
        }
        guard envelope.byteCount >= 0 && envelope.byteCount <= maxArchiveBytes else {
            throw BackupRelayError.corruptedArchive("The backup envelope byte count is out of range.")
        }
        guard let payload = Data(base64Encoded: envelope.vaultPayloadBase64) else {
            throw BackupRelayError.corruptedArchive("The backup envelope payload is not valid Base64.")
        }
        guard payload.count == envelope.byteCount else {
            throw BackupRelayError.checksumMismatch
        }
        let actualHex = sha256Hex(of: payload)
        guard actualHex == envelope.sha256Hex.lowercased() else {
            throw BackupRelayError.checksumMismatch
        }
        let payloadVaultID: UUID
        do {
            payloadVaultID = try UnlockedVault.vaultID(in: payload)
        } catch {
            throw BackupRelayError.invalidVaultPayload
        }
        guard payloadVaultID == envelope.vaultID else {
            throw BackupRelayError.vaultIDMismatch
        }

        let info = SnapshotInfo(
            url: fileURL,
            fileName: fileURL.lastPathComponent,
            vaultID: envelope.vaultID,
            createdAt: Date(timeIntervalSince1970: TimeInterval(envelope.createdAtSeconds)),
            byteCount: envelope.byteCount,
            sha256Hex: actualHex
        )
        return VerifiedSnapshot(info: info, vaultData: payload)
    }

    private static func uniqueSnapshotFileName(in dirFD: Int32, now: Date) throws -> String {
        let stamp = utcTimestamp(now)
        for _ in 0..<16 {
            let candidate = "\(filePrefix)\(stamp)-\(randomHex(byteCount: 2)).\(fileExtension)"
            if faccessat(dirFD, candidate, F_OK, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT {
                return candidate
            }
        }
        // Extremely unlikely fallback with 8-hex entropy.
        return "\(filePrefix)\(stamp)-\(randomHex(byteCount: 4)).\(fileExtension)"
    }

    private static func utcTimestamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: date)
        let ms = max(0, min(999, (c.nanosecond ?? 0) / 1_000_000))
        return String(format: "%04d%02d%02d-%02d%02d%02d-%03d",
                      c.year ?? 1970, c.month ?? 1, c.day ?? 1,
                      c.hour ?? 0, c.minute ?? 0, c.second ?? 0, ms)
    }

    private static func randomHex(byteCount: Int) -> String {
        randomBytes(byteCount).map { String(format: "%02x", $0) }.joined()
    }

    private static func containsControlCharacters(_ string: String) -> Bool {
        string.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    private static func posixSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
