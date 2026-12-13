import CryptoKit
import Darwin
import Foundation

/// Errors thrown while generating, parsing, loading, or requiring a local key file.
public enum KeyFileError: Error, LocalizedError, Equatable, Sendable {
    case keyFileRequired
    case invalidStructuredKeyFile
    case fileTooSmall
    case fileTooLarge
    case unreadableFile

    public var errorDescription: String? {
        switch self {
        case .keyFileRequired:
            "This vault requires a key file in addition to the master password."
        case .invalidStructuredKeyFile:
            "The selected key file is damaged or not a valid VaultKeep key file."
        case .fileTooSmall:
            "The selected file is too small to use as a key file (minimum 32 bytes)."
        case .fileTooLarge:
            "The selected file is too large to use as a key file (maximum 1 MB)."
        case .unreadableFile:
            "The selected key file could not be read."
        }
    }
}

/// 256-bit secret derived from a local key file used as an optional second unlock factor.
///
/// Supports two formats:
/// 1. Structured VaultKeep key files (`.vkkey`):
///    ```
///    VAULTKEEP-KEYFILE-V1
///    <64 hex characters>
///    ```
/// 2. Arbitrary local files between 32 bytes and 1 MiB, hashed with SHA-256 to 32 bytes.
public struct KeyFileSecret: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let magicHeader = "VAULTKEEP-KEYFILE-V1"
    public static let fileExtension = "vkkey"
    public static let minBytes = 32
    public static let maxBytes = 1024 * 1024
    public static let secretByteCount = 32

    private static let magicHeaderBytes = Array(magicHeader.utf8)
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private var bytes: Data

    internal init(rawBytes: Data) {
        precondition(rawBytes.count == Self.secretByteCount, "KeyFileSecret must be 32 bytes")
        self.bytes = rawBytes
    }

    public static func == (lhs: KeyFileSecret, rhs: KeyFileSecret) -> Bool {
        constantTimeEquals(lhs.bytes, rhs.bytes)
    }

    public var description: String { "KeyFileSecret(<redacted>)" }
    public var debugDescription: String { "KeyFileSecret(<redacted>)" }

    /// Full lowercase hex SHA-256 fingerprint of the 256-bit key material (safe to display).
    public var fingerprint: String {
        let digest = SHA256.hash(data: bytes)
        return Self.hexString(digest)
    }

    /// Compact grouped fingerprint (`XXXX-XXXX-XXXX-XXXX`) for quick visual confirmation.
    public var shortFingerprint: String {
        let upper = Array(fingerprint.prefix(16).uppercased())
        return stride(from: 0, to: upper.count, by: 4)
            .map { String(upper[$0..<min($0 + 4, upper.count)]) }
            .joined(separator: "-")
    }

    internal func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try bytes.withUnsafeBytes(body)
    }

    /// Generates a fresh 256-bit CSPRNG secret and its canonical `.vkkey` file representation.
    public static func generateStructuredKeyFile() -> (secret: KeyFileSecret, fileData: Data) {
        var raw = Array(randomBytes(secretByteCount))
        defer { zeroize(&raw) }
        let secret = KeyFileSecret(rawBytes: Data(raw))
        let fileData = Data((magicHeader + "\n" + hexString(raw) + "\n").utf8)
        return (secret, fileData)
    }

    /// Parses a structured `.vkkey` file or hashes an arbitrary local key file (`32 B...1 MiB`).
    public static func parse(_ data: Data) throws -> KeyFileSecret {
        var copy = Array(data)
        defer { zeroize(&copy) }
        return try parseBytes(copy)
    }

    /// TOCTOU-free, symlink-refusing, bounded read of a local key file (`<= 1 MiB`).
    public static func load(from url: URL) throws -> KeyFileSecret {
        guard url.isFileURL else { throw KeyFileError.unreadableFile }
        let path = url.path(percentEncoded: false)
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw KeyFileError.unreadableFile }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else { throw KeyFileError.unreadableFile }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw KeyFileError.unreadableFile }
        guard st.st_size >= 0 else { throw KeyFileError.unreadableFile }
        if st.st_size > Int64(maxBytes) { throw KeyFileError.fileTooLarge }

        var buffer = [UInt8]()
        buffer.reserveCapacity(min(Int(st.st_size), maxBytes))
        defer { zeroize(&buffer) }

        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        defer { zeroize(&chunk) }

        while true {
            let n = chunk.withUnsafeMutableBytes { buf in
                Darwin.read(fd, buf.baseAddress, buf.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw KeyFileError.unreadableFile
            }
            if n == 0 { break }
            if buffer.count + n > maxBytes {
                throw KeyFileError.fileTooLarge
            }
            buffer.append(contentsOf: chunk[0..<n])
        }

        return try parseBytes(buffer)
    }

    /// Atomically writes a validated structured `.vkkey` file with `0600` permissions.
    public static func writeStructured(_ data: Data, to url: URL) throws {
        guard url.isFileURL else { throw KeyFileError.unreadableFile }
        guard startsWithMagicHeader(Array(data.prefix(magicHeaderBytes.count))) else {
            throw KeyFileError.invalidStructuredKeyFile
        }
        _ = try parse(data)

        let directory = url.deletingLastPathComponent()
        let tempURL = directory.appending(path: ".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let tempPath = tempURL.path(percentEncoded: false)
        let destPath = url.path(percentEncoded: false)

        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

        var renamed = false
        defer {
            if !renamed { _ = unlink(tempPath) }
        }

        do {
            guard fchmod(fd, 0o600) == 0 else {
                let err = errno
                close(fd)
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
            try data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < rawBuf.count {
                    let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        let err = errno
                        close(fd)
                        throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
                    }
                    written += n
                }
            }
            guard fsync(fd) == 0 else {
                let err = errno
                close(fd)
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
            guard close(fd) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            #if os(iOS)
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: tempPath
            )
            #endif
            guard rename(tempPath, destPath) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            renamed = true
        } catch {
            throw error
        }
    }

    // MARK: Internal Parsing

    private static func parseBytes(_ bytes: [UInt8]) throws -> KeyFileSecret {
        if bytes.count > maxBytes {
            throw KeyFileError.fileTooLarge
        }
        // Check structured magic header BEFORE `minBytes` so truncated `.vkkey` files report
        // `.invalidStructuredKeyFile` instead of `.fileTooSmall`.
        if startsWithMagicHeader(bytes) {
            return try parseStructuredBytes(bytes)
        }
        guard bytes.count >= minBytes else {
            throw KeyFileError.fileTooSmall
        }
        let digest = SHA256.hash(data: bytes)
        return KeyFileSecret(rawBytes: Data(digest))
    }

    private static func startsWithMagicHeader(_ bytes: [UInt8]) -> Bool {
        bytes.count >= magicHeaderBytes.count && bytes.prefix(magicHeaderBytes.count).elementsEqual(magicHeaderBytes)
    }

    /// Strictly validates exact 2-line format:
    /// `VAULTKEEP-KEYFILE-V1` + (`\r\n` | `\n`) + 64 ASCII hex chars + optional (`\r\n` | `\n`), zero trailing junk.
    private static func parseStructuredBytes(_ bytes: [UInt8]) throws -> KeyFileSecret {
        var idx = magicHeaderBytes.count
        guard idx < bytes.count else { throw KeyFileError.invalidStructuredKeyFile }
        if bytes[idx] == 0x0D { // '\r'
            idx += 1
            guard idx < bytes.count, bytes[idx] == 0x0A else { throw KeyFileError.invalidStructuredKeyFile }
            idx += 1
        } else if bytes[idx] == 0x0A { // '\n'
            idx += 1
        } else {
            throw KeyFileError.invalidStructuredKeyFile
        }

        let hexCount = secretByteCount * 2
        guard idx + hexCount <= bytes.count else { throw KeyFileError.invalidStructuredKeyFile }

        var decoded = [UInt8](repeating: 0, count: secretByteCount)
        defer { zeroize(&decoded) }

        for i in 0..<secretByteCount {
            guard let hi = hexNibble(bytes[idx + i * 2]),
                  let lo = hexNibble(bytes[idx + i * 2 + 1]) else {
                throw KeyFileError.invalidStructuredKeyFile
            }
            decoded[i] = (hi << 4) | lo
        }
        idx += hexCount

        // Only optional trailing `\r\n` or `\n` is permitted; reject any trailing junk or extra lines.
        if idx < bytes.count {
            if bytes[idx] == 0x0D {
                idx += 1
                guard idx < bytes.count, bytes[idx] == 0x0A else { throw KeyFileError.invalidStructuredKeyFile }
                idx += 1
            } else if bytes[idx] == 0x0A {
                idx += 1
            } else {
                throw KeyFileError.invalidStructuredKeyFile
            }
        }
        guard idx == bytes.count else { throw KeyFileError.invalidStructuredKeyFile }

        return KeyFileSecret(rawBytes: Data(decoded))
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30             // '0'...'9'
        case 0x61...0x66: byte - 0x61 + 10        // 'a'...'f'
        case 0x41...0x46: byte - 0x41 + 10        // 'A'...'F'
        default: nil
        }
    }

    private static func hexString<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var out: [UInt8] = []
        for b in bytes {
            out.append(hexDigits[Int(b >> 4)])
            out.append(hexDigits[Int(b & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}
