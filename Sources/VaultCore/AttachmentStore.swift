import CryptoKit
import Darwin
import Foundation

public enum AttachmentError: Error, LocalizedError, Equatable, Sendable {
    case emptyFile
    case fileTooLarge(maxBytes: Int)
    case tooManyAttachments(maxCount: Int)
    case invalidVaultKey
    case invalidMetadata
    case invalidBlobFormat
    case authenticationFailed
    case integrityMismatch
    case attachmentNotFound(UUID)
    case symlinkRejected
    case notRegularFile
    case ioFailed(code: Int32)

    public var errorDescription: String? {
        switch self {
        case .emptyFile:
            return "Empty files cannot be attached."
        case .fileTooLarge(let maxBytes):
            let formatted = ByteCountFormatter.string(fromByteCount: Int64(maxBytes), countStyle: .binary)
            return "Attachments must be \(formatted) or smaller."
        case .tooManyAttachments(let maxCount):
            return "A login can have at most \(maxCount) attachments."
        case .invalidVaultKey:
            return "The vault key is invalid."
        case .invalidMetadata:
            return "The attachment metadata is invalid."
        case .invalidBlobFormat:
            return "The encrypted attachment file is damaged or uses an unsupported format."
        case .authenticationFailed:
            return "The encrypted attachment could not be verified."
        case .integrityMismatch:
            return "The decrypted attachment did not match its recorded checksum."
        case .attachmentNotFound:
            return "The encrypted attachment file was not found on this device."
        case .symlinkRejected:
            return "Symbolic links cannot be used for attachments."
        case .notRegularFile:
            return "Only regular files can be attached."
        case .ioFailed(let code):
            return "Attachment file operation failed (error \(code))."
        }
    }
}

/// Manages per-attachment AES-256-GCM sidecar files in `<vaultDir>/Attachments/<id>.vkblob`.
///
/// Blobs are stored outside `vault.vaultkeep` so memory-constrained processes (such as AutoFill extensions)
/// never load attachment bytes when opening the vault. Every blob is encrypted under a fresh HKDF-SHA256
/// subkey derived from the 32-byte vault key and a random 16-byte salt, with AAD binding the vault,
/// credential, attachment ID, and plaintext SHA-256 digest.
public struct AttachmentStore: Sendable {
    public static let maxAttachmentBytes = 512 * 1024
    public static let maxAttachmentsPerCredential = 8
    public static let fileExtension = "vkblob"
    public static let directoryName = "Attachments"
    public static let maxFilenameUTF8Bytes = 255

    private static let blobMagic = Data("VKBLOB".utf8)
    private static let formatVersion: UInt8 = 1
    private static let saltLength = 16
    private static let nonceLength = 12
    private static let tagLength = 16
    private static let headerLength = blobMagic.count + 1 + saltLength
    /// Minimum valid blob length: header (23 B) + nonce (12 B) + 1 B min plaintext + tag (16 B) = 52 B.
    public static let minimumBlobBytes = headerLength + nonceLength + 1 + tagLength
    public static let maxBlobBytes = maxAttachmentBytes + 256

    public let vaultDirectory: URL

    public init(vaultDirectory: URL) {
        self.vaultDirectory = vaultDirectory
    }

    public var attachmentsDirectory: URL {
        vaultDirectory.appending(path: Self.directoryName, directoryHint: .isDirectory)
    }

    public func blobURL(for attachmentID: UUID) -> URL {
        attachmentsDirectory.appending(path: Self.blobFilename(for: attachmentID))
    }

    private static func blobFilename(for attachmentID: UUID) -> String {
        "\(attachmentID.uuidString).\(fileExtension)"
    }

    // MARK: - Zeroization

    /// Overwrites `data` in place with zeros using `memset_s`, which the compiler cannot elide, then clears it.
    public static func zeroize(_ data: inout Data) {
        if !data.isEmpty {
            data.withUnsafeMutableBytes { buf in
                guard let base = buf.baseAddress else { return }
                _ = memset_s(base, buf.count, 0, buf.count)
            }
        }
        data.removeAll(keepingCapacity: false)
    }

    /// Overwrites `bytes` in place with zeros using `memset_s`, then clears it.
    public static func zeroize(_ bytes: inout [UInt8]) {
        if !bytes.isEmpty {
            bytes.withUnsafeMutableBytes { buf in
                guard let base = buf.baseAddress else { return }
                _ = memset_s(base, buf.count, 0, buf.count)
            }
        }
        bytes.removeAll(keepingCapacity: false)
    }

    // MARK: - Sanitization & Metadata Helpers

    /// Returns a safe single-component filename (`<= 255` UTF-8 bytes) with path traversal, separators,
    /// control characters, and bidirectional override characters removed.
    public static func sanitizeFilename(_ raw: String) -> String {
        let segments = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" })
        let base = segments.last.map(String.init) ?? ""

        let filteredScalars = base.unicodeScalars.filter { scalar in
            let v = scalar.value
            if v <= 0x1F || (v >= 0x7F && v <= 0x9F) { return false }
            if v == 0x061C || v == 0x200E || v == 0x200F { return false }
            if (v >= 0x202A && v <= 0x202E) || (v >= 0x2066 && v <= 0x2069) { return false }
            if scalar == "/" || scalar == "\\" || scalar == ":" { return false }
            return true
        }
        let edgeSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))
        let cleaned = String(String.UnicodeScalarView(filteredScalars))
            .trimmingCharacters(in: edgeSet)

        if cleaned.isEmpty || cleaned == "." || cleaned == ".." { return "attachment" }
        if cleaned.utf8.count <= maxFilenameUTF8Bytes { return cleaned }

        // Preserve a short extension when truncating long filenames to <= 255 UTF-8 bytes.
        var candidate: String?
        if let dotIndex = cleaned.lastIndex(of: "."), dotIndex > cleaned.startIndex {
            let ext = String(cleaned[dotIndex...])
            if ext.utf8.count <= 32 {
                let stemBudget = maxFilenameUTF8Bytes - ext.utf8.count
                let truncatedStem = truncateUTF8(String(cleaned[..<dotIndex]), maxBytes: stemBudget)
                    .trimmingCharacters(in: edgeSet)
                let safeStem = (truncatedStem.isEmpty || truncatedStem == "." || truncatedStem == "..")
                    ? "file" : truncatedStem
                let combined = safeStem + ext
                if combined.utf8.count <= maxFilenameUTF8Bytes {
                    candidate = combined
                }
            }
        }
        let result = (candidate ?? truncateUTF8(cleaned, maxBytes: maxFilenameUTF8Bytes))
            .trimmingCharacters(in: edgeSet)
        return (result.isEmpty || result == "." || result == "..") ? "attachment" : result
    }

    private static func truncateUTF8(_ s: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        var result = ""
        var used = 0
        for ch in s {
            let len = ch.utf8.count
            if used + len > maxBytes { break }
            result.append(ch)
            used += len
        }
        return result
    }

    public static func inferMIMEType(for filename: String) -> String {
        let ext = URL(fileURLWithPath: sanitizeFilename(filename)).pathExtension.lowercased()
        switch ext {
        case "txt", "text", "log": return "text/plain"
        case "md", "markdown": return "text/markdown"
        case "csv": return "text/csv"
        case "json": return "application/json"
        case "xml": return "application/xml"
        case "pdf": return "application/pdf"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "pem", "crt", "cer", "pub", "key": return "application/x-pem-file"
        case "p12", "pfx": return "application/x-pkcs12"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }

    public static func sanitizeMIMEType(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { scalar in
            let v = scalar.value
            return v >= 0x21 && v <= 0x7E
        }
        let cleaned = String(String.UnicodeScalarView(filtered)).lowercased()
        guard !cleaned.isEmpty, cleaned.count <= 127, cleaned.contains("/") else {
            return "application/octet-stream"
        }
        return cleaned
    }

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func isValidSHA256Hex(_ hex: String) -> Bool {
        hex.count == 64 && hex.unicodeScalars.allSatisfy { scalar in
            (scalar >= "0" && scalar <= "9") || (scalar >= "a" && scalar <= "f")
        }
    }

    // MARK: - Authenticated Encryption

    static func aad(vaultID: UUID, credentialID: UUID, attachmentID: UUID, sha256Hex: String) -> Data {
        Data("vaultkeep.attachment.v1|\(vaultID.uuidString)|\(credentialID.uuidString)|\(attachmentID.uuidString)|\(sha256Hex)".utf8)
    }

    private static func deriveAttachmentKey(vaultKey: SymmetricKey, salt: Data,
                                            vaultID: UUID, credentialID: UUID, attachmentID: UUID) -> SymmetricKey {
        let info = Data("vaultkeep.attachment-key.v1|\(vaultID.uuidString)|\(credentialID.uuidString)|\(attachmentID.uuidString)".utf8)
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: vaultKey, salt: salt, info: info, outputByteCount: 32)
    }

    /// Encrypts `plaintext` into a self-contained `.vkblob` payload and returns its metadata reference.
    public static func seal(plaintext: Data, filename: String, mimeType: String? = nil,
                            vaultKeyData: Data, vaultID: UUID, credentialID: UUID,
                            attachmentID: UUID = UUID(), createdAt: Date = Date()) throws -> (ref: AttachmentRef, blob: Data) {
        guard vaultKeyData.count == 32 else { throw AttachmentError.invalidVaultKey }
        guard !plaintext.isEmpty else { throw AttachmentError.emptyFile }
        guard plaintext.count <= maxAttachmentBytes else {
            throw AttachmentError.fileTooLarge(maxBytes: maxAttachmentBytes)
        }

        let safeName = sanitizeFilename(filename)
        let safeMIME = mimeType.map(sanitizeMIMEType) ?? inferMIMEType(for: safeName)
        let digestHex = sha256Hex(of: plaintext)

        var keyCopy = vaultKeyData
        defer { zeroize(&keyCopy) }
        let masterKey = SymmetricKey(data: keyCopy)

        let salt = randomBytes(saltLength)
        let subkey = deriveAttachmentKey(vaultKey: masterKey, salt: salt,
                                         vaultID: vaultID, credentialID: credentialID, attachmentID: attachmentID)
        let aadData = aad(vaultID: vaultID, credentialID: credentialID, attachmentID: attachmentID, sha256Hex: digestHex)

        let sealed: AES.GCM.SealedBox
        do {
            sealed = try AES.GCM.seal(plaintext, using: subkey, authenticating: aadData)
        } catch {
            throw AttachmentError.authenticationFailed
        }
        guard let combined = sealed.combined else { throw AttachmentError.invalidBlobFormat }

        var blob = Data()
        blob.reserveCapacity(headerLength + combined.count)
        blob.append(blobMagic)
        blob.append(formatVersion)
        blob.append(salt)
        blob.append(combined)

        let ref = AttachmentRef(id: attachmentID, filename: safeName, mimeType: safeMIME,
                                byteCount: plaintext.count, sha256Hex: digestHex, createdAt: createdAt)
        return (ref, blob)
    }

    /// Decrypts and authenticates `blob` against `ref`, `vaultID`, and `credentialID`, and verifies
    /// that the decrypted byte count and SHA-256 digest match `ref`.
    public static func open(blob: Data, ref: AttachmentRef, vaultKeyData: Data,
                            vaultID: UUID, credentialID: UUID) throws -> Data {
        guard vaultKeyData.count == 32 else { throw AttachmentError.invalidVaultKey }
        guard isValidSHA256Hex(ref.sha256Hex),
              ref.byteCount > 0,
              ref.byteCount <= maxAttachmentBytes else {
            throw AttachmentError.invalidMetadata
        }
        guard blob.count >= minimumBlobBytes, blob.count <= maxBlobBytes else {
            throw AttachmentError.invalidBlobFormat
        }
        let magicEnd = blob.index(blob.startIndex, offsetBy: blobMagic.count)
        guard blob[blob.startIndex..<magicEnd] == blobMagic else {
            throw AttachmentError.invalidBlobFormat
        }
        guard blob[magicEnd] == formatVersion else {
            throw AttachmentError.invalidBlobFormat
        }

        let saltStart = blob.index(after: magicEnd)
        let saltEnd = blob.index(saltStart, offsetBy: saltLength)
        let salt = Data(blob[saltStart..<saltEnd])
        let combined = Data(blob[saltEnd..<blob.endIndex])

        var keyCopy = vaultKeyData
        defer { zeroize(&keyCopy) }
        let masterKey = SymmetricKey(data: keyCopy)

        let subkey = deriveAttachmentKey(vaultKey: masterKey, salt: salt,
                                         vaultID: vaultID, credentialID: credentialID, attachmentID: ref.id)
        let aadData = aad(vaultID: vaultID, credentialID: credentialID, attachmentID: ref.id, sha256Hex: ref.sha256Hex)

        var plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            plaintext = try AES.GCM.open(box, using: subkey, authenticating: aadData)
        } catch {
            throw AttachmentError.authenticationFailed
        }

        guard !plaintext.isEmpty,
              plaintext.count <= maxAttachmentBytes,
              plaintext.count == ref.byteCount,
              sha256Hex(of: plaintext) == ref.sha256Hex else {
            zeroize(&plaintext)
            throw AttachmentError.integrityMismatch
        }
        return plaintext
    }

    // MARK: - TOCTOU-Free POSIX File I/O

    /// Reads a user-selected plaintext file using `open(O_RDONLY | O_NOFOLLOW | O_CLOEXEC)` + `fstat`
    /// + bounded `read`, rejecting symlinks, non-regular files, empty files, and files over `maxAttachmentBytes`.
    public static func readPlaintextFile(at url: URL) throws -> Data {
        let path = strippedPath(url)
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            throw mapOpenError(errno)
        }
        defer { Darwin.close(fd) }
        return try readRegularFD(fd, maxBytes: maxAttachmentBytes)
    }

    /// Encrypts `plaintext` and atomically writes the `.vkblob` file (`0600`) inside `<vaultDir>/Attachments/` (`0700`).
    public func store(plaintext: Data, filename: String, mimeType: String? = nil,
                      vaultKeyData: Data, vaultID: UUID, credentialID: UUID,
                      attachmentID: UUID = UUID(), createdAt: Date = Date()) throws -> AttachmentRef {
        let (ref, blob) = try Self.seal(plaintext: plaintext, filename: filename, mimeType: mimeType,
                                        vaultKeyData: vaultKeyData, vaultID: vaultID,
                                        credentialID: credentialID, attachmentID: attachmentID, createdAt: createdAt)
        try writeBlob(blob, id: ref.id)
        return ref
    }

    /// Atomically writes a pre-sealed `.vkblob` file with `0600` permissions inside a hardened `0700` directory.
    public func writeBlob(_ blob: Data, id: UUID) throws {
        guard blob.count >= Self.minimumBlobBytes, blob.count <= Self.maxBlobBytes else {
            throw AttachmentError.invalidBlobFormat
        }
        let dirFD = try ensureAttachmentsDirectoryFD()
        defer { Darwin.close(dirFD) }

        let finalName = Self.blobFilename(for: id)
        var existingStat = stat()
        if fstatat(dirFD, finalName, &existingStat, AT_SYMLINK_NOFOLLOW) == 0,
           (existingStat.st_mode & S_IFMT) == S_IFLNK {
            throw AttachmentError.symlinkRejected
        }

        let tempName = ".\(finalName).tmp.\(UUID().uuidString)"
        let fd = openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.mapOpenError(errno) }

        var fdOpen = true
        var committed = false
        defer {
            if fdOpen { _ = Darwin.close(fd) }
            if !committed { _ = unlinkat(dirFD, tempName, 0) }
        }

        guard Darwin.fchmod(fd, 0o600) == 0 else {
            throw AttachmentError.ioFailed(code: errno)
        }

        try blob.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw AttachmentError.ioFailed(code: errno)
                }
                written += n
            }
        }

        guard Darwin.fsync(fd) == 0 else {
            throw AttachmentError.ioFailed(code: errno)
        }
        let closeResult = Darwin.close(fd)
        fdOpen = false
        guard closeResult == 0 else {
            throw AttachmentError.ioFailed(code: errno)
        }

        #if os(iOS)
        let tempPath = attachmentsDirectory.appending(path: tempName).path(percentEncoded: false)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: tempPath
        )
        #endif

        guard renameat(dirFD, tempName, dirFD, finalName) == 0 else {
            throw AttachmentError.ioFailed(code: errno)
        }
        committed = true
    }

    /// Reads the raw `.vkblob` bytes for `id` using TOCTOU-free `openat(O_RDONLY | O_NOFOLLOW | O_CLOEXEC)` + `fstat`.
    public func readBlob(id: UUID) throws -> Data {
        let dirFD = try openExistingAttachmentsDirectoryFD()
        guard let dirFD else { throw AttachmentError.attachmentNotFound(id) }
        defer { Darwin.close(dirFD) }

        let fd = openat(dirFD, Self.blobFilename(for: id), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { throw AttachmentError.attachmentNotFound(id) }
            throw Self.mapOpenError(errno)
        }
        defer { Darwin.close(fd) }
        return try Self.readRegularFD(fd, maxBytes: Self.maxBlobBytes)
    }

    /// Loads and decrypts an attachment from disk, verifying its AEAD tag and plaintext SHA-256 digest.
    public func load(ref: AttachmentRef, vaultKeyData: Data, vaultID: UUID, credentialID: UUID) throws -> Data {
        let blob = try readBlob(id: ref.id)
        return try Self.open(blob: blob, ref: ref, vaultKeyData: vaultKeyData,
                             vaultID: vaultID, credentialID: credentialID)
    }

    /// Removes the `.vkblob` file for `attachmentID` if present. Succeeds silently if already absent.
    public func delete(attachmentID: UUID) throws {
        guard let dirFD = try openExistingAttachmentsDirectoryFD() else { return }
        defer { Darwin.close(dirFD) }
        if unlinkat(dirFD, Self.blobFilename(for: attachmentID), 0) != 0, errno != ENOENT {
            throw AttachmentError.ioFailed(code: errno)
        }
    }

    /// Removes all `.vkblob` files inside `<vaultDir>/Attachments/` whose UUID is not in `validIDs`.
    /// Returns the number of unreferenced blob files deleted.
    @discardableResult
    public func purgeOrphans(keeping validIDs: Set<UUID>) throws -> Int {
        guard let dirFD = try openExistingAttachmentsDirectoryFD() else { return 0 }
        guard let dir = fdopendir(dirFD) else {
            let err = errno
            Darwin.close(dirFD)
            throw AttachmentError.ioFailed(code: err)
        }
        defer { closedir(dir) }

        let suffix = ".\(Self.fileExtension)"
        var removed = 0
        while let entryPtr = readdir(dir) {
            let name = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            guard name.hasSuffix(suffix), !name.hasPrefix(".") else { continue }
            let stem = String(name.dropLast(suffix.count))
            if let uuid = UUID(uuidString: stem), validIDs.contains(uuid) {
                continue
            }
            if unlinkat(dirfd(dir), name, 0) == 0 {
                removed += 1
            }
        }
        return removed
    }

    // MARK: - Internal POSIX Helpers

    private static func strippedPath(_ url: URL) -> String {
        var path = url.path(percentEncoded: false)
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    private func ensureAttachmentsDirectoryFD() throws -> Int32 {
        try FileManager.default.createDirectory(at: vaultDirectory, withIntermediateDirectories: true)
        let dirPath = Self.strippedPath(attachmentsDirectory)
        if Darwin.mkdir(dirPath, 0o700) != 0, errno != EEXIST {
            throw AttachmentError.ioFailed(code: errno)
        }
        let fd = Darwin.open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            throw Self.mapDirectoryOpenError(errno, path: dirPath)
        }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw AttachmentError.ioFailed(code: err)
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            Darwin.close(fd)
            throw AttachmentError.notRegularFile
        }
        guard Darwin.fchmod(fd, 0o700) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw AttachmentError.ioFailed(code: err)
        }
        return fd
    }

    private func openExistingAttachmentsDirectoryFD() throws -> Int32? {
        let dirPath = Self.strippedPath(attachmentsDirectory)
        let fd = Darwin.open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw Self.mapDirectoryOpenError(errno, path: dirPath)
        }
        return fd
    }

    private static func readRegularFD(_ fd: Int32, maxBytes: Int) throws -> Data {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw AttachmentError.ioFailed(code: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw AttachmentError.notRegularFile
        }
        guard st.st_size > 0 else {
            throw AttachmentError.emptyFile
        }
        guard st.st_size <= Int64(maxBytes) else {
            throw AttachmentError.fileTooLarge(maxBytes: maxBytes)
        }

        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        defer { zeroize(&chunk) }

        var data = Data()
        data.reserveCapacity(Int(st.st_size))

        while true {
            let n = chunk.withUnsafeMutableBytes { buf -> Int in
                guard let base = buf.baseAddress else { return 0 }
                return Darwin.read(fd, base, buf.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                zeroize(&data)
                throw AttachmentError.ioFailed(code: errno)
            }
            if n == 0 { break }
            if data.count + n > maxBytes {
                zeroize(&data)
                throw AttachmentError.fileTooLarge(maxBytes: maxBytes)
            }
            data.append(chunk, count: n)
        }

        guard !data.isEmpty else {
            throw AttachmentError.emptyFile
        }
        return data
    }

    private static func mapOpenError(_ code: Int32) -> AttachmentError {
        switch code {
        case ELOOP: return .symlinkRejected
        case EISDIR: return .notRegularFile
        default: return .ioFailed(code: code)
        }
    }

    private static func mapDirectoryOpenError(_ code: Int32, path: String) -> AttachmentError {
        switch code {
        case ELOOP:
            return .symlinkRejected
        case ENOTDIR:
            var st = stat()
            if Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                return .symlinkRejected
            }
            return .notRegularFile
        default:
            return .ioFailed(code: code)
        }
    }
}
