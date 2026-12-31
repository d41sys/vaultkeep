#if os(macOS)
import Foundation
import Observation
import VaultCore

/// Keeps a copy of the vault file in a folder the user picked: after five quiet minutes, and at lock and quit. What
/// another process changed is copied at the next unlock.
///
/// A copy counts once it was read back and opened with the open vault. One made as the vault locks is only compared,
/// and opened at the next unlock: no key is kept for it.
///
/// Every call on the folder runs on another thread, since a disk can take any time to answer, or never do.
@MainActor
@Observable
public final class FolderBackup {
    public static let quietTime = Duration.seconds(5 * 60)
    /// How long quitting waits for the folder.
    public static let quitPatience = Duration.seconds(5)
    static let answerPatience = Duration.seconds(60)
    public static let overdueAfter: TimeInterval = 7 * 24 * 60 * 60

    /// Why there is no new copy.
    public enum Problem: Codable, Equatable, Sendable, Error {
        case folderMissing
        case noPermission
        case diskFull
        case nameTaken
        /// The copy could not be read back, or did not open.
        case unreadable
        case noAnswer
        case other(String)
    }

    /// A copy that was compared with the vault file, and not yet opened.
    struct Unchecked: Codable, Equatable {
        let name: String
        let checksum: Data
        let date: Date
    }

    /// The chosen folder and how the copies stand, kept in the app's defaults.
    public struct State: Codable, Equatable {
        var bookmark: Data
        public internal(set) var path: String
        public internal(set) var lastSuccess: Date?
        /// The checksum of the vault file that the last successful copy holds.
        var copied: Data?
        var unchecked: Unchecked?
        /// When the first change that no successful copy has was seen.
        var changedSince: Date?
        /// Why the last attempt did not end in a copy.
        public internal(set) var problem: Problem?
    }

    private static let stateKey = "VaultKeepBackupFolder"
    private static let explainedKey = "VaultKeepBackupFolderExplained"

    /// Nil while no folder is chosen.
    public private(set) var state: State? {
        didSet {
            guard state != oldValue else { return }
            defaults.set(state.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.stateKey)
        }
    }
    /// Whether the user was told that whoever gets a copy can try passwords against it.
    public private(set) var isExplained: Bool

    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let deviceID: UUID
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    /// Runs on the folder's thread, before it is reached and between writing a copy and reading it back.
    @ObservationIgnored var onDisk: @Sendable () -> Void = {}

    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var copying: Task<Void, Never>?
    /// The vault that was asked to be copied while a copy was running.
    @ObservationIgnored private var next: UUID?
    /// Counts changes of folder: what was begun for an earlier one comes to nothing.
    @ObservationIgnored private var generation = 0

    public init(session: VaultSession, deviceID: UUID, defaults: UserDefaults, now: @escaping () -> Date = Date.init,
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.session = session
        self.deviceID = deviceID
        self.defaults = defaults
        self.now = now
        self.sleep = sleep
        state = defaults.data(forKey: Self.stateKey).flatMap { try? JSONDecoder().decode(State.self, from: $0) }
        isExplained = defaults.bool(forKey: Self.explainedKey)
        session.onVaultChange { [weak self] in self?.vaultDidChange() }
        session.onUnlock { [weak self] in self?.copyNow() }
        session.onDiscard { [weak self] in self?.copyNow() }
    }

    public func explained() {
        isExplained = true
        defaults.set(true, forKey: Self.explainedKey)
    }

    /// `url` is what the system's open panel gave. Throws if the folder cannot be remembered.
    public func choose(_ url: URL) async throws {
        generation += 1
        let chosen = generation
        let onDisk = onDisk
        let bookmark = try await Self.inBackground {
            onDisk()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        guard chosen == generation else { return }
        forget()
        state = State(bookmark: bookmark, path: url.path(percentEncoded: false), changedSince: now())
        copyNow()
    }

    /// The copies stay in the folder.
    public func stop() {
        generation += 1
        forget()
        state = nil
    }

    private func forget() {
        timer?.cancel()
        (timer, copying, next) = (nil, nil, nil)
    }

    /// Copies what is not copied yet, without waiting for quiet. Nothing while the vault is locked.
    public func copyNow() {
        guard state != nil, let id = session.vault?.vaultID else { return }
        timer?.cancel()
        timer = nil
        guard copying == nil else {
            next = id
            return
        }
        let generation = generation
        copying = Task { [weak self] in
            var id: UUID? = id
            while let vault = id, let self, generation == self.generation {
                await self.copy(vault, generation: generation)
                guard generation == self.generation else { return }
                (id, self.next) = (self.next, nil)
            }
            if let self, generation == self.generation { self.copying = nil }
        }
    }

    var isWaitingForQuiet: Bool { timer != nil }

    /// Returns once no copy is running. For tests.
    func idle() async {
        while let copying { await copying.value }
    }

    /// Starts the wait for quiet if the vault file holds something that is not copied.
    public func resume() {
        if timer == nil, copying == nil { vaultDidChange() }
    }

    private func vaultDidChange() {
        guard state != nil, session.vault != nil, let data = try? session.store.load(), isNew(data) else { return }
        if state?.changedSince == nil { state?.changedSince = now() }
        timer?.cancel()
        timer = Task { [weak self, sleep] in
            guard (try? await sleep(Self.quietTime)) != nil, !Task.isCancelled else { return }
            self?.timer = nil
            self?.copyNow()
        }
    }

    private func isNew(_ data: Data) -> Bool {
        let checksum = VaultSession.digest(data)
        return checksum != state?.copied && checksum != state?.unchecked?.checksum
    }

    /// Whether quitting has to wait for `finishBeforeQuit`.
    public var hasWorkBeforeQuit: Bool {
        guard state != nil else { return false }
        if copying != nil { return true }
        guard session.vault != nil, let data = try? session.store.load() else { return false }
        return isNew(data)
    }

    /// Copies what is not copied yet, and waits for it, but not for long.
    public func finishBeforeQuit() async {
        if hasWorkBeforeQuit { copyNow() }
        await wait(for: copying, atMost: Self.quitPatience)
    }

    private func wait(for task: Task<Void, Never>?, atMost patience: Duration) async {
        guard let task else { return }
        let sleep = sleep
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var waiting: CheckedContinuation<Void, Never>? = continuation
            let finish = { @MainActor in
                waiting?.resume()
                waiting = nil
            }
            let timeout = Task {
                try? await sleep(patience)
                finish()
            }
            Task {
                await task.value
                timeout.cancel()
                finish()
            }
        }
    }

    private func copy(_ vaultID: UUID, generation: Int) async {
        let watchdog = Task { [weak self, sleep] in
            guard (try? await sleep(Self.answerPatience)) != nil, !Task.isCancelled else { return }
            self?.state?.problem = .noAnswer
        }
        defer { watchdog.cancel() }
        do {
            try await openUnchecked(vaultID, generation: generation)
            try await write(vaultID, generation: generation)
        } catch {
            if generation == self.generation { state?.problem = Self.problem(error) }
        }
    }

    /// Opens what was only compared, if the vault is open.
    private func openUnchecked(_ vaultID: UUID, generation: Int) async throws {
        guard let unchecked = state?.unchecked, session.vault?.vaultID == vaultID else { return }
        let data = try await inFolder(vaultID) { try $0.contents(of: unchecked.name) }
        guard generation == self.generation, let vault = session.vault else { return }
        state?.unchecked = nil
        guard let data, VaultSession.digest(data) == unchecked.checksum, (try? vault.openCopy(data)) != nil else {
            state?.problem = .unreadable
            return
        }
        try await succeeded(unchecked, of: vaultID, generation: generation)
    }

    private func write(_ vaultID: UUID, generation: Int) async throws {
        guard generation == self.generation, state != nil else { return }
        let data = try session.store.load()
        guard isNew(data) else {
            if VaultSession.digest(data) == state?.copied {
                state?.changedSince = nil
                state?.problem = nil
            }
            return
        }
        let date = now(), onDisk = onDisk
        let name = try await inFolder(vaultID) { try $0.write(data, on: date, written: onDisk) }
        guard generation == self.generation else { return }
        let copy = Unchecked(name: name, checksum: VaultSession.digest(data), date: date)
        guard let vault = session.vault, vault.vaultID == vaultID else {
            state?.unchecked = copy
            state?.problem = nil
            return
        }
        guard (try? vault.openCopy(data)) != nil else { throw Problem.unreadable }
        try await succeeded(copy, of: vaultID, generation: generation)
    }

    private func succeeded(_ copy: Unchecked, of vaultID: UUID, generation: Int) async throws {
        state?.lastSuccess = copy.date
        state?.copied = copy.checksum
        state?.unchecked = nil
        state?.problem = nil
        let current = (try? session.store.load()).map(VaultSession.digest)
        state?.changedSince = current == copy.checksum ? nil : copy.date
        try await inFolder(vaultID) { try $0.prune(keeping: copy.name) }
    }

    /// Runs `body` with the chosen folder, on another thread. A bookmark that went stale, as after the folder was
    /// moved or renamed, is made anew.
    private func inFolder<T: Sendable>(_ vaultID: UUID,
                                       _ body: @escaping @Sendable (BackupFolder) throws -> T) async throws -> T {
        guard let bookmark = state?.bookmark else { throw Problem.folderMissing }
        let deviceID = deviceID, onDisk = onDisk, generation = generation
        let (result, renewed, path) = try await Self.inBackground {
            onDisk()
            var isStale = false
            let url: URL
            do {
                url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                              relativeTo: nil, bookmarkDataIsStale: &isStale)
            } catch {
                throw Problem.folderMissing
            }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let renewed = isStale ? try? url.bookmarkData(options: .withSecurityScope,
                                                          includingResourceValuesForKeys: nil, relativeTo: nil) : nil
            let result = try body(BackupFolder(url: url, vaultID: vaultID, deviceID: deviceID))
            return (result, renewed, url.path(percentEncoded: false))
        }
        if generation == self.generation {
            if let renewed { state?.bookmark = renewed }
            state?.path = path
        }
        return result
    }

    /// Not Swift's own background threads, which a disk that never answers would use up.
    private nonisolated static func inBackground<T: Sendable>(
        _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(with: Result { try body() }) }
        }
    }

    private static func problem(_ error: any Error) -> Problem {
        switch error {
        case let problem as Problem: return problem
        case BackupFolderError.folderMissing: return .folderMissing
        case BackupFolderError.nameTaken: return .nameTaken
        case BackupFolderError.readBackDiffers: return .unreadable
        default: break
        }
        let cocoa = error as NSError
        let posix = (error as? POSIXError)?.code.rawValue
            ?? (cocoa.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { $0.domain == NSPOSIXErrorDomain ? Int32($0.code) : nil }
        return switch posix {
        case ENOSPC, EDQUOT: .diskFull
        case EACCES, EPERM, EROFS: .noPermission
        case ENOENT: .folderMissing
        default: .other(cocoa.localizedDescription)
        }
    }

    /// Why the folder has had no copy of the newest changes for a week; nil while there is nothing to say.
    public var overdue: Problem? {
        guard let state, let since = state.changedSince, now().timeIntervalSince(since) >= Self.overdueAfter else {
            return nil
        }
        return state.problem
    }

    // MARK: After a change of the master password

    /// How many copies an earlier master password may open. Throws a `Problem` if the folder cannot be read.
    public func countOldCopies() async throws -> Int {
        guard state != nil, let vaultID = session.vault?.vaultID else { return 0 }
        let current = try session.store.load()
        return try await reporting {
            try await inFolder(vaultID) { try $0.copiesUnderOtherPasswords(than: current).count }
        }
    }

    /// Makes a new copy, and once it has succeeded removes those an earlier master password may open. Returns how many
    /// were removed; throws a `Problem`, and removes nothing, if there is no new copy.
    public func replaceOldCopies() async throws -> Int {
        guard state != nil, let vaultID = session.vault?.vaultID else { return 0 }
        try session.ensureSaved()
        let current = try session.store.load(), checksum = VaultSession.digest(current)
        state?.copied = nil
        state?.unchecked = nil
        copyNow()
        await wait(for: copying, atMost: Self.answerPatience)
        guard state?.copied == checksum, let date = state?.lastSuccess else { throw state?.problem ?? Problem.noAnswer }
        return try await reporting {
            try await inFolder(vaultID) {
                try $0.removeCopiesUnderOtherPasswords(than: current, provenBy: $0.names.name(on: date))
            }
        }
    }

    private func reporting<T>(_ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch {
            throw Self.problem(error)
        }
    }
}
#endif
