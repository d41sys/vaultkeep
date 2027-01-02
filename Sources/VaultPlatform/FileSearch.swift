#if os(macOS)
import Foundation
import Observation
import VaultCore

/// "Passwords in Files": looks through a folder the user picked for files that hold passwords in plain text. Everything
/// stays on this Mac, and a lock forgets what was found.
@MainActor
@Observable
public final class FileSearch {
    public struct Found: Identifiable, Equatable, Sendable {
        public let url: URL
        /// The folder it is in, from the picked one.
        public let place: String
        public let secrets: FileSecrets
        fileprivate let mark: Mark
        public var id: URL { url }
        public var name: String { url.lastPathComponent }
    }

    public enum Phase: Equatable, Sendable {
        case idle, searching, stopped, done
    }

    public enum DeleteError: Error, Equatable {
        /// The file is not the one that was looked at.
        case changed
    }

    /// What tells that a file is still the same.
    fileprivate struct Mark: Equatable, Sendable {
        let inode: UInt64
        let size: Int64
        let seconds: Int
        let nanoseconds: Int
    }

    private struct Progress: Sendable {
        var found: [Found] = []
        /// How many files were met, whatever they are.
        var looked = 0
        /// How many could not be read, and how many are only in iCloud: reading these would download them.
        var unreadable = 0
        var elsewhere = 0
    }

    public private(set) var phase = Phase.idle
    public private(set) var folder: URL?
    private var progress = Progress()
    /// Deleted while the search still reports them.
    private var gone: Set<URL> = []
    public var found: [Found] { gone.isEmpty ? progress.found : progress.found.filter { !gone.contains($0.url) } }
    public var looked: Int { progress.looked }
    public var unreadable: Int { progress.unreadable }
    public var elsewhere: Int { progress.elsewhere }

    /// What is started before the latest of these comes to nothing.
    @ObservationIgnored private var number = 0
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    /// Whether `folder` was opened for the sandbox.
    @ObservationIgnored private var isScoped = false
    @ObservationIgnored private let session: VaultSession

    public init(session: VaultSession) {
        self.session = session
        session.onLock { [weak self] in self?.close() }
    }

    public func search(_ folder: URL) {
        close()
        guard let vault = session.vault else { return }
        session.noteActivity()
        isScoped = folder.startAccessingSecurityScopedResource()
        self.folder = folder
        phase = .searching
        let number = number, items = vault.items
        let (updates, report) = AsyncStream.makeStream(of: Progress.self, bufferingPolicy: .bufferingNewest(1))
        let work = Task.detached(priority: .utility) {
            Self.look(in: folder, for: PasswordPatterns(items)) { report.yield($0) }
            report.finish()
        }
        task = Task { [weak self] in
            await withTaskCancellationHandler {
                for await update in updates {
                    guard let self, number == self.number, self.phase == .searching else { continue }
                    self.progress = update
                }
                guard let self, number == self.number, self.phase == .searching else { return }
                self.phase = .done
            } onCancel: {
                work.cancel()
            }
        }
    }

    /// Ends the search. What it has found so far stays.
    public func stop() {
        guard phase == .searching else { return }
        phase = .stopped
        task?.cancel()
    }

    public func close() {
        number += 1
        task?.cancel()
        task = nil
        if isScoped { folder?.stopAccessingSecurityScopedResource() }
        isScoped = false
        folder = nil
        progress = Progress()
        gone = []
        phase = .idle
    }

    /// Deletes a file that was found, not to the Trash. Throws if it was changed since. False if there is none at its place
    /// any more: it may have been moved.
    public func delete(_ file: Found) throws -> Bool {
        session.noteActivity()
        guard let mark = Self.look(at: file.url)?.mark else {
            gone.insert(file.url)
            return false
        }
        guard mark == file.mark else { throw DeleteError.changed }
        try FileManager.default.removeItem(at: file.url)
        gone.insert(file.url)
        return true
    }

    // MARK: Off the main actor

    private nonisolated static let leftOut: Set<String> = ["node_modules", ".git"]

    private nonisolated static func look(in folder: URL, for passwords: PasswordPatterns, report: (Progress) -> Void) {
        var progress = Progress(), reported = ContinuousClock.now
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil, options: .skipsPackageDescendants) { _, _ in
            progress.unreadable += 1
            return true
        }
        let root = folder.standardizedFileURL.pathComponents.count
        while !Task.isCancelled, let url = files?.nextObject() as? URL {
            autoreleasepool {
                guard let file = look(at: url) else { return }
                if file.isFolder {
                    if file.isElsewhere { progress.elsewhere += 1 }
                    if file.isElsewhere || leftOut.contains(url.lastPathComponent) { files?.skipDescendants() }
                    return
                }
                guard file.isRegular else { return }
                progress.looked += 1
                let name = url.lastPathComponent
                guard let count = FileSecrets.bytesToRead(name: name, size: Int(file.mark.size)) else { return }
                if file.isElsewhere {
                    progress.elsewhere += 1
                    return
                }
                guard let data = read(url, count: count) else {
                    progress.unreadable += 1
                    return
                }
                guard let secrets = FileSecrets(of: data, name: name, passwords: passwords) else { return }
                let place = url.standardizedFileURL.deletingLastPathComponent().pathComponents.dropFirst(root).joined(separator: "/")
                progress.found.append(Found(url: url, place: place, secrets: secrets, mark: file.mark))
            }
            if .now - reported > .milliseconds(100) {
                report(progress)
                reported = .now
            }
        }
        report(progress)
    }

    private nonisolated static func read(_ url: URL, count: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: count) ?? Data()
    }

    /// The entry itself: a link is not followed.
    private nonisolated static func look(at url: URL) -> (mark: Mark, isFolder: Bool, isRegular: Bool, isElsewhere: Bool)? {
        var info = stat()
        guard lstat(url.path(percentEncoded: false), &info) == 0 else { return nil }
        let kind = info.st_mode & S_IFMT
        return (Mark(inode: info.st_ino, size: info.st_size, seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec),
                kind == S_IFDIR, kind == S_IFREG, info.st_flags & UInt32(SF_DATALESS) != 0)
    }
}
#endif
