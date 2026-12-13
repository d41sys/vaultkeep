import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Symlink-safe, depth- and size-bounded local disk scanner that identifies plaintext `.env*` secrets
/// and unencrypted SSH/PEM private keys without ever storing or returning secret values.
public struct LocalSecretScanner: Sendable {
    public struct Options: Equatable, Sendable {
        public var maxDepth: Int
        public var maxFilesScanned: Int
        public var maxFileSizeBytes: Int
        public var skippedDirectories: Set<String>

        public static let defaultSkippedDirectories: Set<String> = [
            ".git",
            "node_modules",
            ".build",
            "DerivedData",
        ]

        public init(
            maxDepth: Int = 8,
            maxFilesScanned: Int = 10_000,
            maxFileSizeBytes: Int = 1_048_576,
            skippedDirectories: Set<String> = Self.defaultSkippedDirectories
        ) {
            self.maxDepth = max(0, maxDepth)
            self.maxFilesScanned = max(0, maxFilesScanned)
            self.maxFileSizeBytes = max(0, maxFileSizeBytes)
            self.skippedDirectories = skippedDirectories
        }
    }

    /// A non-secret metadata record of a detected exposure. Never holds raw secret values or key bytes.
    public struct Finding: Codable, Equatable, Hashable, Sendable {
        public enum Kind: String, Codable, Hashable, Sendable {
            case dotenvSecret = "dotenv_secret"
            case unencryptedSSHKey = "unencrypted_ssh_key"
        }

        public var path: String
        public var kind: Kind
        public var line: Int?
        public var keyName: String?
        public var detail: String

        public init(path: String, kind: Kind, line: Int?, keyName: String?, detail: String) {
            self.path = path
            self.kind = kind
            self.line = line
            self.keyName = keyName
            self.detail = detail
        }
    }

    public struct ScanReport: Codable, Equatable, Sendable {
        public var rootPath: String
        public var filesScanned: Int
        public var skippedSymlinks: Int
        public var skippedOversizedFiles: Int
        public var truncatedByFileLimit: Bool
        public var truncatedByDepth: Bool
        public var findings: [Finding]

        public init(
            rootPath: String,
            filesScanned: Int,
            skippedSymlinks: Int,
            skippedOversizedFiles: Int,
            truncatedByFileLimit: Bool,
            truncatedByDepth: Bool,
            findings: [Finding]
        ) {
            self.rootPath = rootPath
            self.filesScanned = filesScanned
            self.skippedSymlinks = skippedSymlinks
            self.skippedOversizedFiles = skippedOversizedFiles
            self.truncatedByFileLimit = truncatedByFileLimit
            self.truncatedByDepth = truncatedByDepth
            self.findings = findings
        }
    }

    public enum ScanError: Error, Equatable, Sendable {
        case pathNotFound(String)
        case unsupportedFileType(String)
    }

    public let options: Options

    public init(options: Options = Options()) {
        self.options = options
    }

    public func scan(path: String) throws -> ScanReport {
        let normalizedPath = (path as NSString).expandingTildeInPath
        var rootStat = stat()
        guard lstat(normalizedPath, &rootStat) == 0 else {
            throw ScanError.pathNotFound(path)
        }

        let fileType = rootStat.st_mode & S_IFMT
        if fileType == S_IFLNK {
            return ScanReport(
                rootPath: normalizedPath,
                filesScanned: 0,
                skippedSymlinks: 1,
                skippedOversizedFiles: 0,
                truncatedByFileLimit: false,
                truncatedByDepth: false,
                findings: []
            )
        }

        var filesScanned = 0
        var skippedSymlinks = 0
        var skippedOversizedFiles = 0
        var truncatedByFileLimit = false
        var truncatedByDepth = false
        var findings: [Finding] = []

        if fileType == S_IFREG {
            if options.maxFilesScanned == 0 {
                truncatedByFileLimit = true
            } else {
                filesScanned += 1
                scanCandidateFile(
                    path: normalizedPath,
                    fileName: URL(fileURLWithPath: normalizedPath).lastPathComponent,
                    skippedSymlinks: &skippedSymlinks,
                    skippedOversizedFiles: &skippedOversizedFiles,
                    findings: &findings
                )
            }
            return ScanReport(
                rootPath: normalizedPath,
                filesScanned: filesScanned,
                skippedSymlinks: skippedSymlinks,
                skippedOversizedFiles: skippedOversizedFiles,
                truncatedByFileLimit: truncatedByFileLimit,
                truncatedByDepth: truncatedByDepth,
                findings: findings
            )
        }

        guard fileType == S_IFDIR else {
            throw ScanError.unsupportedFileType(path)
        }

        // Manual depth-bounded directory walk using `contentsOfDirectory` and explicit symlink checks.
        let fm = FileManager.default
        let resourceKeys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]
        var stack: [(url: URL, depth: Int)] = [(URL(fileURLWithPath: normalizedPath, isDirectory: true), 0)]

        while let current = stack.popLast() {
            if truncatedByFileLimit { break }

            let entries: [URL]
            do {
                entries = try fm.contentsOfDirectory(
                    at: current.url,
                    includingPropertiesForKeys: resourceKeys,
                    options: []
                )
            } catch {
                // Skip unreadable directories without aborting the entire scan.
                continue
            }

            let sortedEntries = entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
            var subdirectoriesToPush: [(url: URL, depth: Int)] = []

            for entry in sortedEntries {
                let entryPath = entry.path(percentEncoded: false)
                let values = try? entry.resourceValues(forKeys: Set(resourceKeys))

                if values?.isSymbolicLink == true {
                    skippedSymlinks += 1
                    continue
                }

                // Double-check with lstat to avoid following symlinks regardless of cached URL resource state.
                var entryStat = stat()
                guard lstat(entryPath, &entryStat) == 0 else { continue }
                let modeType = entryStat.st_mode & S_IFMT
                if modeType == S_IFLNK {
                    skippedSymlinks += 1
                    continue
                }

                if values?.isDirectory == true || modeType == S_IFDIR {
                    let dirName = entry.lastPathComponent
                    if options.skippedDirectories.contains(dirName) {
                        continue
                    }
                    if current.depth >= options.maxDepth {
                        truncatedByDepth = true
                        continue
                    }
                    subdirectoriesToPush.append((entry, current.depth + 1))
                } else if values?.isRegularFile == true || modeType == S_IFREG {
                    if filesScanned >= options.maxFilesScanned {
                        truncatedByFileLimit = true
                        break
                    }
                    filesScanned += 1
                    scanCandidateFile(
                        path: entryPath,
                        fileName: entry.lastPathComponent,
                        skippedSymlinks: &skippedSymlinks,
                        skippedOversizedFiles: &skippedOversizedFiles,
                        findings: &findings
                    )
                }
            }

            // Push in reverse so lexicographically earlier subdirectories are visited first.
            for subdir in subdirectoriesToPush.reversed() {
                stack.append(subdir)
            }
        }

        return ScanReport(
            rootPath: normalizedPath,
            filesScanned: filesScanned,
            skippedSymlinks: skippedSymlinks,
            skippedOversizedFiles: skippedOversizedFiles,
            truncatedByFileLimit: truncatedByFileLimit,
            truncatedByDepth: truncatedByDepth,
            findings: findings
        )
    }

    // MARK: - File Opening & Bounded Read

    private enum ReadOutcome {
        case bytes([UInt8])
        case symlink
        case oversized
        case skipped
    }

    private func readRegularFileNoFollow(path: String) -> ReadOutcome {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ELOOP {
                return .symlink
            }
            return .skipped
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else { return .skipped }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return .skipped }
        guard st.st_size >= 0 else { return .skipped }
        if Int64(st.st_size) > Int64(options.maxFileSizeBytes) {
            return .oversized
        }

        let maxBytes = options.maxFileSizeBytes
        var result: [UInt8] = []
        result.reserveCapacity(min(Int(st.st_size), maxBytes))

        var chunk = [UInt8](repeating: 0, count: 16_384)
        defer { Self.zeroize(&chunk) }

        while true {
            let remainingBudget = (maxBytes + 1) - result.count
            if remainingBudget <= 0 {
                Self.zeroize(&result)
                return .oversized
            }
            let toRead = min(chunk.count, remainingBudget)
            let count = chunk.withUnsafeMutableBytes { buf -> ssize_t in
                guard let base = buf.baseAddress else { return -1 }
                return read(fd, base, toRead)
            }
            if count < 0 {
                if errno == EINTR { continue }
                Self.zeroize(&result)
                return .skipped
            }
            if count == 0 {
                break
            }
            result.append(contentsOf: chunk[0..<Int(count)])
            if result.count > maxBytes {
                Self.zeroize(&result)
                return .oversized
            }
        }
        return .bytes(result)
    }

    private func scanCandidateFile(
        path: String,
        fileName: String,
        skippedSymlinks: inout Int,
        skippedOversizedFiles: inout Int,
        findings: inout [Finding]
    ) {
        switch readRegularFileNoFollow(path: path) {
        case .symlink:
            skippedSymlinks += 1
        case .oversized:
            skippedOversizedFiles += 1
        case .skipped:
            break
        case .bytes(var bytes):
            defer { Self.zeroize(&bytes) }
            if Self.isDotenvFileName(fileName) {
                findings.append(contentsOf: Self.scanDotenvBytes(bytes, path: path))
            }
            if Self.containsPEMHeader(bytes) {
                findings.append(contentsOf: Self.scanPrivateKeyBytes(bytes, path: path))
            }
        }
    }

    // MARK: - .env Detection

    static func isDotenvFileName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == ".env" || lower.hasPrefix(".env.") || lower.hasSuffix(".env")
    }

    static func scanDotenvBytes(_ bytes: [UInt8], path: String) -> [Finding] {
        // Skip binary files.
        guard !bytes.contains(0) else { return [] }
        var findings: [Finding] = []
        let lines = splitLines(bytes)

        for (index, rawLine) in lines.enumerated() {
            let lineNumber = index + 1
            guard let line = String(bytes: rawLine, encoding: .utf8) else { continue }
            guard let parsed = parseEnvAssignment(line) else { continue }
            guard isSecretEnvKey(parsed.key, value: parsed.value) else { continue }
            guard !isPlaceholderValue(parsed.value) else { continue }

            findings.append(Finding(
                path: path,
                kind: .dotenvSecret,
                line: lineNumber,
                keyName: parsed.key,
                detail: "Plaintext secret key '\(parsed.key)' in environment file"
            ))
        }
        return findings
    }

    private static func parseEnvAssignment(_ rawLine: String) -> (key: String, value: String)? {
        var line = rawLine.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, !line.hasPrefix("#") else { return nil }

        if line.hasPrefix("export ") || line.hasPrefix("export\t") {
            line = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        }

        guard let eqIndex = line.firstIndex(of: "=") else { return nil }
        let key = String(line[..<eqIndex]).trimmingCharacters(in: .whitespaces)
        guard isValidEnvKeyIdentifier(key) else { return nil }

        let rawValue = String(line[line.index(after: eqIndex)...]).trimmingCharacters(in: .whitespaces)
        let value = extractEnvValue(rawValue)
        guard !value.isEmpty else { return nil }
        return (key, value)
    }

    private static func isValidEnvKeyIdentifier(_ key: String) -> Bool {
        guard let first = key.unicodeScalars.first else { return false }
        guard CharacterSet.letters.contains(first) || first == "_" else { return false }
        for scalar in key.unicodeScalars {
            let valid = (scalar >= "A" && scalar <= "Z")
                || (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "_"
            if !valid { return false }
        }
        return true
    }

    private static func extractEnvValue(_ rawValue: String) -> String {
        guard let first = rawValue.first else { return "" }
        if first == "\"" || first == "'" {
            let quote = first
            var result = ""
            var escaped = false
            for char in rawValue.dropFirst() {
                if quote == "\"" && escaped {
                    result.append(char)
                    escaped = false
                    continue
                }
                if quote == "\"" && char == "\\" {
                    escaped = true
                    continue
                }
                if char == quote {
                    break
                }
                result.append(char)
            }
            return result.trimmingCharacters(in: .whitespaces)
        }

        // Unquoted: strip trailing inline comment preceded by whitespace.
        var out = rawValue
        if let range = out.range(of: " #") ?? out.range(of: "\t#") {
            out = String(out[..<range.lowerBound])
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    private static let nonSecretKeySuffixes: [String] = [
        "_PUBLIC_KEY",
        "_PUB_KEY",
        "_PUBLISHABLE_KEY",
        "_KEY_ID",
        "_KEY_NAME",
        "_KEY_PATH",
        "_KEY_FILE",
        "_TOKEN_URL",
        "_TOKEN_ENDPOINT",
        "_TOKEN_TTL",
        "_TOKEN_EXPIRY",
        "_PASSWORD_MIN_LENGTH",
    ]

    private static let exactNonSecretKeys: Set<String> = [
        "PUBLIC_KEY",
        "PUB_KEY",
        "PUBLISHABLE_KEY",
        "SSH_PUBLIC_KEY",
    ]

    private static let exactSecretKeys: Set<String> = [
        "SECRET",
        "PASSWORD",
        "PASSWD",
        "PASS",
        "TOKEN",
        "API_KEY",
        "APIKEY",
        "PRIVATE_KEY",
        "DATABASE_URL",
        "DATABASE_URI",
        "DB_URL",
        "DB_URI",
        "REDIS_URL",
        "MONGO_URL",
        "MONGODB_URI",
        "POSTGRES_URL",
        "MYSQL_URL",
        "AMQP_URL",
        "CONNECTION_STRING",
        "DSN",
        "AWS_SECRET_ACCESS_KEY",
        "AWS_SESSION_TOKEN",
        "JWT_SECRET",
        "AUTH_TOKEN",
        "ACCESS_TOKEN",
        "REFRESH_TOKEN",
        "CLIENT_SECRET",
        "SIGNING_KEY",
        "ENCRYPTION_KEY",
        "MASTER_KEY",
        "MASTER_PASSWORD",
        "SESSION_SECRET",
        "COOKIE_SECRET",
        "WEBHOOK_SECRET",
        "BEARER_TOKEN",
    ]

    private static let secretKeySuffixes: [String] = [
        "_KEY",
        "_SECRET",
        "_TOKEN",
        "_PASSWORD",
        "_PASS",
        "_PASSWD",
        "_PWD",
        "_APIKEY",
        "_CREDENTIAL",
        "_CREDENTIALS",
        "_AUTH",
        "_PAT",
        "_DSN",
        "_CONNECTION_STRING",
    ]

    private static let secretKeySubstrings: [String] = [
        "_SECRET_",
        "_PASSWORD_",
        "_PRIVATE_KEY",
        "_TOKEN_",
        "_API_KEY",
    ]

    private static func isSecretEnvKey(_ key: String, value: String) -> Bool {
        let upper = key.uppercased()
        if exactNonSecretKeys.contains(upper) { return false }
        if nonSecretKeySuffixes.contains(where: { upper.hasSuffix($0) }) { return false }

        if exactSecretKeys.contains(upper) { return true }
        if secretKeySuffixes.contains(where: { upper.hasSuffix($0) }) { return true }
        if secretKeySubstrings.contains(where: { upper.contains($0) }) { return true }

        // Flag *_URL / *_URI if the value embeds credentials (`scheme://user:pass@host`).
        if (upper.hasSuffix("_URL") || upper.hasSuffix("_URI")),
           let comps = URLComponents(string: value),
           let password = comps.password, !password.isEmpty {
            return true
        }
        return false
    }

    private static let placeholderLiterals: Set<String> = [
        "changeme",
        "change_me",
        "change-me",
        "placeholder",
        "example",
        "your_api_key",
        "your-api-key",
        "your_secret",
        "your-secret",
        "your_token",
        "your-token",
        "your_password",
        "your-password",
        "replace_me",
        "replace-me",
        "todo",
        "tbd",
        "xxx",
        "xxxx",
        "xxxxx",
        "none",
        "null",
        "nil",
        "true",
        "false",
        "dummy",
        "sample",
        "test",
        "redacted",
        "••••••••",
    ]

    private static func isPlaceholderValue(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        // Variable interpolation like `${API_KEY}` or `$SECRET`.
        if trimmed.hasPrefix("$") { return true }
        // Angle-bracket templates like `<your-key-here>`.
        if trimmed.hasPrefix("<") && trimmed.hasSuffix(">") { return true }
        // Mustache/template tokens like `{{SECRET}}`.
        if trimmed.hasPrefix("{{") && trimmed.hasSuffix("}}") { return true }

        let lower = trimmed.lowercased()
        if placeholderLiterals.contains(lower) { return true }
        if lower.hasPrefix("your_") || lower.hasPrefix("your-") { return true }
        if lower.hasPrefix("example_") || lower.hasPrefix("example-") { return true }
        if lower.hasPrefix("replace_") || lower.hasPrefix("replace-") { return true }
        if Set(trimmed).count == 1 && (trimmed.first == "*" || trimmed.first == "x" || trimmed.first == "X" || trimmed.first == "•") {
            return true
        }
        return false
    }

    // MARK: - SSH & Legacy PEM Private Key Detection

    private static let pemBeginNeedle = Array("-----BEGIN ".utf8)

    private static func containsPEMHeader(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= pemBeginNeedle.count else { return false }
        let limit = bytes.count - pemBeginNeedle.count
        let firstByte = pemBeginNeedle[0]
        var i = 0
        while i <= limit {
            if bytes[i] == firstByte {
                var matched = true
                for j in 1..<pemBeginNeedle.count where bytes[i + j] != pemBeginNeedle[j] {
                    matched = false
                    break
                }
                if matched { return true }
            }
            i += 1
        }
        return false
    }

    private static let legacyPEMTypes: Set<String> = [
        "RSA PRIVATE KEY",
        "EC PRIVATE KEY",
        "DSA PRIVATE KEY",
        "PRIVATE KEY",
    ]

    static func scanPrivateKeyBytes(_ bytes: [UInt8], path: String) -> [Finding] {
        var findings: [Finding] = []
        let rawLines = splitLines(bytes)
        var i = 0

        while i < rawLines.count {
            guard let line = String(bytes: rawLines[i], encoding: .utf8)?.trimmingCharacters(in: .whitespaces) else {
                i += 1
                continue
            }

            if line == "-----BEGIN OPENSSH PRIVATE KEY-----" {
                let beginLine = i + 1
                var bodyLines: [String] = []
                i += 1
                var foundEnd = false
                while i < rawLines.count {
                    let current = String(bytes: rawLines[i], encoding: .utf8)?.trimmingCharacters(in: .whitespaces) ?? ""
                    i += 1
                    if current == "-----END OPENSSH PRIVATE KEY-----" {
                        foundEnd = true
                        break
                    }
                    bodyLines.append(current)
                }
                if foundEnd, let cipher = parseOpenSSHCipherName(base64Lines: bodyLines) {
                    if cipher == "none" {
                        findings.append(Finding(
                            path: path,
                            kind: .unencryptedSSHKey,
                            line: beginLine,
                            keyName: nil,
                            detail: "Unencrypted OpenSSH private key (cipher: none)"
                        ))
                    }
                }
                continue
            }

            if line == "-----BEGIN ENCRYPTED PRIVATE KEY-----" {
                // PKCS#8 encrypted private key; advance past END marker without flagging.
                i += 1
                while i < rawLines.count {
                    let current = String(bytes: rawLines[i], encoding: .utf8)?.trimmingCharacters(in: .whitespaces) ?? ""
                    i += 1
                    if current == "-----END ENCRYPTED PRIVATE KEY-----" { break }
                }
                continue
            }

            if line.hasPrefix("-----BEGIN ") && line.hasSuffix("-----") {
                let startIdx = line.index(line.startIndex, offsetBy: "-----BEGIN ".count)
                let endIdx = line.index(line.endIndex, offsetBy: -"-----".count)
                if startIdx < endIdx {
                    let headerType = String(line[startIdx..<endIdx])
                    if legacyPEMTypes.contains(headerType) {
                        let beginLine = i + 1
                        let endMarker = "-----END \(headerType)-----"
                        var blockLines: [String] = []
                        i += 1
                        var foundEnd = false
                        while i < rawLines.count {
                            let current = String(bytes: rawLines[i], encoding: .utf8)?.trimmingCharacters(in: .whitespaces) ?? ""
                            i += 1
                            if current == endMarker {
                                foundEnd = true
                                break
                            }
                            blockLines.append(current)
                        }
                        if foundEnd && !isLegacyPEMEncrypted(blockLines) && hasPEMBody(blockLines) {
                            findings.append(Finding(
                                path: path,
                                kind: .unencryptedSSHKey,
                                line: beginLine,
                                keyName: nil,
                                detail: "Unencrypted PEM private key (\(headerType))"
                            ))
                        }
                        continue
                    }
                }
            }

            i += 1
        }

        return findings
    }

    /// Parses the OpenSSH binary key header (`PROTOCOL.key`):
    /// `AUTH_MAGIC ("openssh-key-v1\0") | string ciphername | string kdfname | string kdfoptions | uint32 numkeys`
    /// Returns the `ciphername` if the header is valid OpenSSH v1 format, otherwise `nil`.
    static func parseOpenSSHCipherName(base64Lines: [String]) -> String? {
        let joined = base64Lines.joined()
        guard let decoded = Data(base64Encoded: joined, options: .ignoreUnknownCharacters) else {
            return nil
        }
        var bytes = Array(decoded)
        defer { Self.zeroize(&bytes) }

        let magic = Array("openssh-key-v1\0".utf8)
        guard bytes.count >= magic.count else { return nil }
        for idx in 0..<magic.count where bytes[idx] != magic[idx] {
            return nil
        }

        var offset = magic.count
        guard let cipherBytes = readSSHString(bytes, offset: &offset),
              let cipherName = String(bytes: cipherBytes, encoding: .utf8),
              let _ = readSSHString(bytes, offset: &offset), // kdfname
              let _ = readSSHString(bytes, offset: &offset)  // kdfoptions
        else {
            return nil
        }
        return cipherName
    }

    private static func readSSHString(_ bytes: [UInt8], offset: inout Int) -> ArraySlice<UInt8>? {
        guard offset <= bytes.count - 4 else { return nil }
        let length = (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
        offset += 4
        let count = Int(length)
        guard count >= 0, count <= bytes.count - offset else { return nil }
        let slice = bytes[offset..<(offset + count)]
        offset += count
        return slice
    }

    private static func isLegacyPEMEncrypted(_ blockLines: [String]) -> Bool {
        for line in blockLines {
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":") else {
                // Reached Base64 body without seeing an encryption header.
                break
            }
            let headerName = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let headerValue = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()
            if headerName == "proc-type" {
                let compact = headerValue.replacingOccurrences(of: " ", with: "")
                if compact.contains("4,encrypted") || compact.contains("encrypted") {
                    return true
                }
            } else if headerName == "dek-info" {
                return true
            }
        }
        return false
    }

    private static func hasPEMBody(_ blockLines: [String]) -> Bool {
        for line in blockLines where !line.isEmpty && !line.contains(":") {
            return true
        }
        return false
    }

    // MARK: - Byte Helpers

    /// Splits raw bytes on LF (`0x0A`) and trims trailing CR (`0x0D`) so CRLF line endings preserve exact line numbers.
    private static func splitLines(_ bytes: [UInt8]) -> [ArraySlice<UInt8>] {
        var lines: [ArraySlice<UInt8>] = []
        var lineStart = 0
        for idx in 0..<bytes.count {
            if bytes[idx] == 0x0A {
                let lineEnd = (idx > lineStart && bytes[idx - 1] == 0x0D) ? idx - 1 : idx
                lines.append(bytes[lineStart..<lineEnd])
                lineStart = idx + 1
            }
        }
        if lineStart < bytes.count {
            let lineEnd = (bytes.count > lineStart && bytes[bytes.count - 1] == 0x0D) ? bytes.count - 1 : bytes.count
            lines.append(bytes[lineStart..<lineEnd])
        }
        return lines
    }

    private static func zeroize(_ buffer: inout [UInt8]) {
        guard !buffer.isEmpty else { return }
        buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            _ = memset_s(base, raw.count, 0, raw.count)
        }
    }
}
