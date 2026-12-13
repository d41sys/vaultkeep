import Foundation

/// In-memory and shared-container configuration for Travel Mode.
///
/// When enabled, only credentials carrying at least one tag matching `safeTags` (case-insensitively)
/// are visible through `UnlockedVault.credentials` and `UnlockedVault.subscript(_:)`. Underlying
/// records stay intact in memory, on disk, and in CRDT sync without emitting tombstones.
public struct TravelModeConfig: Codable, Equatable, Hashable, Sendable {
    public static let defaultSafeTag = "travel-safe"
    public static let maxSafeTags = 32
    public static let maxTagLength = 128

    public var isEnabled: Bool
    public var safeTags: [String]

    public init(isEnabled: Bool = false, safeTags: [String] = [TravelModeConfig.defaultSafeTag]) {
        self.isEnabled = isEnabled
        self.safeTags = Self.normalizedTags(safeTags)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
        let rawTags = try container.decodeIfPresent([String].self, forKey: .safeTags) ?? [Self.defaultSafeTag]
        self.safeTags = Self.normalizedTags(rawTags)
    }

    /// Trims whitespace, drops empties, clamps length, deduplicates case-insensitively, and caps count.
    public static func normalizedTags(_ tags: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in tags {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let bounded = trimmed.count > maxTagLength ? String(trimmed.prefix(maxTagLength)) : trimmed
            let key = bounded.lowercased()
            if seen.insert(key).inserted {
                result.append(bounded)
                if result.count >= maxSafeTags { break }
            }
        }
        return result
    }

    public var normalizedSafeTagSet: Set<String> {
        Set(safeTags.compactMap { tag in
            let normalized = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return normalized.isEmpty ? nil : normalized
        })
    }

    /// Returns whether `credential` should be exposed under this Travel Mode configuration.
    public func isVisible(_ credential: Credential) -> Bool {
        guard isEnabled else { return true }
        let allowed = normalizedSafeTagSet
        guard !allowed.isEmpty else { return false }
        return credential.tags.value.contains { tag in
            let normalized = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !normalized.isEmpty && allowed.contains(normalized)
        }
    }
}

/// Persists `travel-mode.json` atomically with `0600` permissions inside the shared vault directory
/// so the main app and the AutoFill extension observe identical Travel Mode state.
public struct TravelModeStore: Sendable {
    public static let fileName = "travel-mode.json"
    public static let currentFormat = 1
    public static let maxFileBytes = 64 * 1024

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public var fileURL: URL {
        directory.appending(path: Self.fileName)
    }

    private struct StoredState: Codable, Equatable {
        var format: Int
        var vaultID: UUID
        var config: TravelModeConfig
    }

    /// Loads the stored Travel Mode state for `vaultID`, defaulting to disabled if absent,
    /// unreadable, oversized, or belonging to a different vault.
    public func load(for vaultID: UUID) -> TravelModeConfig {
        let path = fileURL.path(percentEncoded: false)
        var st = stat()
        guard lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              st.st_size <= Self.maxFileBytes,
              let data = try? Data(contentsOf: fileURL),
              let stored = try? JSONDecoder().decode(StoredState.self, from: data),
              stored.format == Self.currentFormat,
              stored.vaultID == vaultID else {
            return TravelModeConfig(isEnabled: false)
        }
        return TravelModeConfig(isEnabled: stored.config.isEnabled, safeTags: stored.config.safeTags)
    }

    /// Writes `travel-mode.json` atomically with `0600` permissions.
    public func save(_ config: TravelModeConfig, for vaultID: UUID) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let normalized = TravelModeConfig(isEnabled: config.isEnabled, safeTags: config.safeTags)
        let payload = try JSONEncoder.canonical.encode(
            StoredState(format: Self.currentFormat, vaultID: vaultID, config: normalized)
        )
        let tempURL = directory.appending(path: ".travel-mode-\(UUID().uuidString).tmp")
        let tempPath = tempURL.path(percentEncoded: false)
        let destPath = fileURL.path(percentEncoded: false)

        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var moved = false
        defer {
            if !moved {
                _ = unlink(tempPath)
            }
        }

        do {
            try Self.writeAll(payload, to: fd)
            if fchmod(fd, 0o600) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if fsync(fd) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if close(fd) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            _ = close(fd)
            throw error
        }

        #if os(iOS)
        try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                              ofItemAtPath: tempPath)
        #endif

        guard rename(tempPath, destPath) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        moved = true
    }

    /// Deletes `travel-mode.json` if present (idempotent).
    public func remove() throws {
        let path = fileURL.path(percentEncoded: false)
        if unlink(path) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
                remaining -= written
            }
        }
    }
}
