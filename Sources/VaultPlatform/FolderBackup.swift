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
        /// The vault file does not open with the open vault, so it was not copied.
        case vaultFile
        /// A newer version wrote the vault file.
        case newerVaultFile(format: Int)
        case passwordChanged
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

    /// Runs on the folder's thread, before a written copy takes its place.
    @ObservationIgnored var beforeRename: @Sendable () -> Void = {}

    @ObservationIgnored private var timer: Task<Void, Never>?
    /// The copy that is running. Another one, or one of another folder, is not it, and what it finds is dropped.
    @ObservationIgnored private var job: Job?
    /// What was asked for while `job` was running.
    @ObservationIgnored private var next: Request?
    /// The latest `choose`: an earlier one that is still waiting for its folder comes to nothing.
    @ObservationIgnored private var choosing: UUID?

    private struct Request {
        let vaultID: UUID
        /// The vault file, opened with the vault; nil if it holds nothing to copy.
        var data: Data?
        /// Why there is nothing to copy although there should be.
        var failure: Problem?
    }

    /// One copy: what it has to do, and what ends with it.
    private final class Job {
        let request: Request
        let wanted = Wanted()
        var task: Task<Void, Never>?
        var watchdog: Task<Void, Never>?

        init(_ request: Request) { self.request = request }

        func abandon() {
            wanted.withdraw()
            watchdog?.cancel()
        }
    }

    /// Read on the folder's thread, which may be long after nobody waits for it.
    private final class Wanted: @unchecked Sendable {
        private let lock = NSLock()
        private var value = true
        var isSet: Bool { lock.withLock { value } }
        func withdraw() { lock.withLock { value = false } }
    }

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

    /// `url` is what the system's open panel gave. Throws if the folder cannot be remembered, and then the folder
    /// that was chosen before stays.
    public func choose(_ url: URL) async throws {
        let choice = UUID()
        choosing = choice
        let onDisk = onDisk
        let bookmark = try await Self.inBackground {
            onDisk()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        guard choosing == choice else { return }
        abandon()
        state = State(bookmark: bookmark, path: url.path(percentEncoded: false), changedSince: now())
        copyNow()
    }

    /// The copies stay in the folder.
    public func stop() {
        choosing = nil
        abandon()
        state = nil
    }

    private func abandon() {
        timer?.cancel()
        job?.abandon()
        (timer, job, next) = (nil, nil, nil)
    }

    /// Copies what is not copied yet, without waiting for quiet. Nothing while the vault is locked.
    public func copyNow() {
        guard state != nil, let request = request() else { return }
        timer?.cancel()
        timer = nil
        if job == nil {
            start(request)
        } else {
            next = request
        }
    }

    /// What there is to copy now, checked while the vault is open: at a lock, that is the last moment.
    private func request() -> Request? {
        guard let vault = session.vault else { return nil }
        var request = Request(vaultID: vault.vaultID)
        do {
            let file = try session.store.load()
            // A running copy may change what is new, and so may the check of one that was only compared.
            if job != nil || state?.unchecked != nil || isNew(file) {
                // A damaged file must not take the place of a good copy.
                guard try vault.openCopy(file) != nil else { throw Problem.vaultFile }
                request.data = file
            }
        } catch {
            // Not `problem(_:)`, which speaks of the folder.
            if case VaultError.unsupportedFormat(let format) = error {
                request.failure = .newerVaultFile(format: format)
            } else {
                request.failure = .vaultFile
            }
            if state?.changedSince == nil { state?.changedSince = now() }
        }
        return request
    }

    private func start(_ request: Request) {
        let job = Job(request)
        self.job = job
        job.watchdog = Task { [weak self, weak job, sleep] in
            guard (try? await sleep(Self.answerPatience)) != nil, !Task.isCancelled else { return }
            if let self, let job, self.job === job { self.state?.problem = .noAnswer }
        }
        job.task = Task { [weak self] in
            await self?.run(job)
            job.watchdog?.cancel()
            guard let self, self.job === job else { return }
            self.job = nil
            if let next = self.next {
                self.next = nil
                self.start(next)
            }
        }
    }

    private func run(_ job: Job) async {
        do {
            try await openUnchecked(job)
            try await write(job)
        } catch {
            if self.job === job { state?.problem = Self.problem(error) }
        }
    }

    /// Returns once no copy is running or waiting.
    func idle() async {
        while let task = job?.task { await task.value }
    }

    var isWaitingForQuiet: Bool { timer != nil }

    /// Starts the wait for quiet if the vault file holds something that is not copied.
    public func resume() {
        if timer == nil, job == nil { vaultDidChange() }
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
        if job != nil { return true }
        guard session.vault != nil, let data = try? session.store.load() else { return false }
        return isNew(data)
    }

    /// Copies what is not copied yet, and waits for it, but not for long.
    public func finishBeforeQuit() async {
        if hasWorkBeforeQuit { copyNow() }
        await waitForCopies(atMost: Self.quitPatience)
    }

    private func waitForCopies(atMost patience: Duration) async {
        guard job != nil else { return }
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
                await idle()
                timeout.cancel()
                finish()
            }
        }
    }

    /// Opens what was only compared, if the vault is open.
    private func openUnchecked(_ job: Job) async throws {
        let vaultID = job.request.vaultID
        guard let unchecked = state?.unchecked, session.vault?.vaultID == vaultID else { return }
        let data = try await inFolder(vaultID) { try $0.contents(of: unchecked.name) }
        guard self.job === job, session.vault != nil else { return }
        state?.unchecked = nil
        guard let data, VaultSession.digest(data) == unchecked.checksum, opens(data) else {
            state?.problem = .unreadable
            return
        }
        try await succeeded(unchecked, job)
    }

    /// In a function of its own, so that no reference to the vault, which holds its key, lasts over a wait.
    private func opens(_ data: Data) -> Bool {
        (try? session.vault?.openCopy(data)) != nil
    }

    private func write(_ job: Job) async throws {
        guard self.job === job else { return }
        if let failure = job.request.failure { throw failure }
        guard let data = job.request.data, isNew(data) else {
            if (try? session.store.load()).map(VaultSession.digest) == state?.copied {
                state?.changedSince = nil
                state?.problem = nil
            }
            return
        }
        let vaultID = job.request.vaultID, date = now()
        let wanted = job.wanted, beforeRename = beforeRename, onDisk = onDisk
        let name = try await inFolder(vaultID) {
            try $0.write(data, on: date, isWanted: { wanted.isSet }, willReplace: beforeRename, written: onDisk)
        }
        guard self.job === job else { return }
        let copy = Unchecked(name: name, checksum: VaultSession.digest(data), date: date)
        // `data` was opened before it was written and read back the same; a locked vault still opens it once more.
        guard session.vault?.vaultID == vaultID else {
            state?.unchecked = copy
            state?.problem = nil
            return
        }
        try await succeeded(copy, job)
    }

    private func succeeded(_ copy: Unchecked, _ job: Job) async throws {
        state?.lastSuccess = copy.date
        state?.copied = copy.checksum
        state?.unchecked = nil
        state?.problem = nil
        let current = (try? session.store.load()).map(VaultSession.digest)
        state?.changedSince = current == copy.checksum ? nil : copy.date
        try await inFolder(job.request.vaultID) { try $0.prune(keeping: copy.name) }
    }

    /// Runs `body` with the chosen folder, on another thread. A bookmark that went stale, as after the folder was
    /// moved or renamed, is made anew.
    private func inFolder<T: Sendable>(_ vaultID: UUID,
                                       _ body: @escaping @Sendable (BackupFolder) throws -> T) async throws -> T {
        guard let bookmark = state?.bookmark else { throw Problem.folderMissing }
        let deviceID = deviceID, onDisk = onDisk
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
        // Not if another folder was chosen meanwhile.
        if state?.bookmark == bookmark {
            state?.path = path
            if let renewed { state?.bookmark = renewed }
        }
        return result
    }

    /// Not Swift's own background threads, which a disk that never answers would use up.
    nonisolated static func inBackground<T: Sendable>(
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
        case VaultError.passwordChanged: return .passwordChanged
        case is VaultError: return .vaultFile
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

    // MARK: Checking a copy

    /// The names of the files in the folder that this device named as copies of the vault `vaultID`, or of any vault
    /// if that is not known; newest first. Throws a `Problem`.
    public func copies(of vaultID: UUID?) async throws -> [String] {
        try await reporting {
            try await inFolder(vaultID ?? UUID()) { try $0.namedCopies(ofAnyVault: vaultID == nil).sorted(by: >) }
        }
    }

    /// What the copy `name` holds.
    func data(ofCopy name: String) async throws -> Data {
        // The name says which file, so no vault is needed.
        try await inFolder(UUID()) { try VaultSession.vaultFileData(at: $0.url.appending(path: name)) }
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
        await waitForCopies(atMost: Self.answerPatience)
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
