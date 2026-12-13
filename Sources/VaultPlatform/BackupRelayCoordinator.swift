#if os(macOS)
import Foundation
import Observation
import VaultCore

/// macOS coordinator for encrypted local/mounted-folder backup relay.
/// Persists the chosen destination folder via a security-scoped bookmark in `UserDefaults`.
@MainActor
@Observable
public final class BackupRelayCoordinator {
    private static let bookmarkKey = "VaultKeepBackupRelayBookmark"
    private static let keepLastKey = "VaultKeepBackupRelayKeepLast"
    private static let lastRelayKey = "VaultKeepBackupRelayLastDate"
    private static let remoteTargetKey = "VaultKeepBackupRelayRemoteTarget"
    private static let uploadToolKey = "VaultKeepBackupRelayUploadTool"

    public private(set) var destinationURL: URL?
    public private(set) var destinationName: String?
    public private(set) var lastRelayDate: Date?
    public private(set) var lastRelayError: String?
    public private(set) var snapshots: [BackupRelay.SnapshotInfo] = []
    public private(set) var auditEntries: [BackupRelay.SnapshotAuditEntry] = []
    public private(set) var isBusy = false

    public var keepLast: Int {
        didSet {
            let clamped = min(max(keepLast, BackupRelay.validRetentionRange.lowerBound),
                              BackupRelay.validRetentionRange.upperBound)
            if clamped != keepLast {
                keepLast = clamped
                return
            }
            defaults.set(keepLast, forKey: Self.keepLastKey)
        }
    }

    public var remoteTarget: String {
        didSet {
            defaults.set(remoteTarget, forKey: Self.remoteTargetKey)
        }
    }

    public var uploadTool: BackupRelay.UploadTool {
        didSet {
            defaults.set(uploadTool.rawValue, forKey: Self.uploadToolKey)
        }
    }

    @ObservationIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let storedKeep = defaults.object(forKey: Self.keepLastKey) as? Int
        if let storedKeep, BackupRelay.validRetentionRange.contains(storedKeep) {
            self.keepLast = storedKeep
        } else {
            self.keepLast = 15
        }
        self.remoteTarget = defaults.string(forKey: Self.remoteTargetKey) ?? ""
        self.uploadTool = defaults.string(forKey: Self.uploadToolKey)
            .flatMap(BackupRelay.UploadTool.init(rawValue:)) ?? .rsync
        if let ts = defaults.object(forKey: Self.lastRelayKey) as? Double {
            self.lastRelayDate = Date(timeIntervalSince1970: ts)
        }
        restoreDestinationFromBookmark()
    }

    /// Selects and validates a backup folder, persisting a security-scoped bookmark.
    public func selectDestination(_ url: URL) throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        // Validate immediately (rejects symlinks and non-directories before storing bookmark).
        let entries = try BackupRelay.auditSnapshots(in: url)
        let bookmark = try createBookmark(for: url)
        defaults.set(bookmark, forKey: Self.bookmarkKey)

        destinationURL = url
        destinationName = url.lastPathComponent.isEmpty ? url.path(percentEncoded: false) : url.lastPathComponent
        auditEntries = entries
        snapshots = entries.compactMap { $0.isValid ? $0.info : nil }
        lastRelayError = nil
    }

    public func clearDestination() {
        defaults.removeObject(forKey: Self.bookmarkKey)
        destinationURL = nil
        destinationName = nil
        snapshots = []
        auditEntries = []
        lastRelayError = nil
    }

    /// Writes, verifies, and prunes an encrypted backup snapshot in the configured folder.
    @discardableResult
    public func relayNow(vault: UnlockedVault) throws -> BackupRelay.SnapshotInfo {
        guard !isBusy else {
            throw BackupRelayError.invalidDestination("A backup operation is already in progress.")
        }
        isBusy = true
        defer { isBusy = false }

        do {
            let serialized = try vault.serialized()
            let (info, entries) = try withScopedDestination { dir in
                let written = try BackupRelay.relaySnapshot(vaultData: serialized, to: dir, keepLast: keepLast)
                let audit = try BackupRelay.auditSnapshots(in: dir)
                return (written, audit)
            }
            let now = Date()
            lastRelayDate = now
            defaults.set(now.timeIntervalSince1970, forKey: Self.lastRelayKey)
            auditEntries = entries
            snapshots = entries.compactMap { $0.isValid ? $0.info : nil }
            lastRelayError = nil
            return info
        } catch {
            lastRelayError = error.localizedDescription
            throw error
        }
    }

    /// Verifies SHA-256 and vault headers for every `.vkbackup` file in the configured folder.
    @discardableResult
    public func verifyAllSnapshots() throws -> [BackupRelay.SnapshotAuditEntry] {
        guard !isBusy else { return auditEntries }
        isBusy = true
        defer { isBusy = false }

        do {
            let entries = try withScopedDestination { dir in
                try BackupRelay.auditSnapshots(in: dir)
            }
            auditEntries = entries
            snapshots = entries.compactMap { $0.isValid ? $0.info : nil }
            lastRelayError = nil
            return entries
        } catch {
            lastRelayError = error.localizedDescription
            throw error
        }
    }

    public func refreshSnapshots() {
        guard destinationURL != nil else { return }
        _ = try? verifyAllSnapshots()
    }

    /// Builds a copy-only `rsync` or `sftp` command for a snapshot. Never executes a shell process.
    public func uploadCommand(for snapshot: BackupRelay.SnapshotInfo) throws -> String {
        try BackupRelay.remoteUploadCommand(kind: uploadTool, localFile: snapshot.url, remoteTarget: remoteTarget)
    }

    // MARK: Security-Scoped Bookmark Helpers

    private func withScopedDestination<T>(_ body: (URL) throws -> T) throws -> T {
        guard let url = destinationURL else {
            throw BackupRelayError.invalidDestination("Choose a backup destination folder first.")
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try body(url)
    }

    private func createBookmark(for url: URL) throws -> Data {
        do {
            return try url.bookmarkData(options: .withSecurityScope,
                                        includingResourceValuesForKeys: nil,
                                        relativeTo: nil)
        } catch {
            // Unsigned / non-sandboxed dev builds may not have the security-scoped bookmark entitlement.
            return try url.bookmarkData(options: [],
                                        includingResourceValuesForKeys: nil,
                                        relativeTo: nil)
        }
    }

    private func restoreDestinationFromBookmark() {
        guard let data = defaults.data(forKey: Self.bookmarkKey) else { return }
        var isStale = false
        let resolved: URL? = (try? URL(resolvingBookmarkData: data,
                                       options: .withSecurityScope,
                                       relativeTo: nil,
                                       bookmarkDataIsStale: &isStale))
            ?? (try? URL(resolvingBookmarkData: data,
                         options: [],
                         relativeTo: nil,
                         bookmarkDataIsStale: &isStale))
        guard let url = resolved else { return }
        destinationURL = url
        destinationName = url.lastPathComponent.isEmpty ? url.path(percentEncoded: false) : url.lastPathComponent
        if isStale, let refreshed = try? createBookmark(for: url) {
            defaults.set(refreshed, forKey: Self.bookmarkKey)
        }
        refreshSnapshots()
    }
}
#endif
