import CryptoKit
import Foundation
import LocalTransport
import Observation
import VaultCore
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// The app's single owner of the vault: lock state, unlocking, persistence, auto-lock and AutoFill publishing.
///
/// Persistence is immediate: every mutation helper (and `save()`, for changes made directly on `vault`, such as
/// sync merges) writes the whole vault through `VaultStore` before returning, so nothing is lost if the app is
/// killed. A vault serializes in milliseconds, and `VaultStore` throttles backups itself.
///
/// If a save fails, the change stays in the open vault and `failedSave` is set until a save succeeds. The mutation
/// helpers do not throw for it, because the change was made: a caller that repeated it would add a login twice. A
/// caller whose user cannot see `failedSave` checks it afterwards.
///
/// Recovery: with no vault in memory, a damaged file, or a missing one with backups, shows as `recovery`, and no vault
/// can be created or joined over it. With the vault open, a damaged or missing file is written again from memory
/// before the vault leaves it.
///
/// Auto-lock: the vault locks once `autoLockInterval` passes without `noteActivity()`, measured on the
/// continuous clock (time asleep counts), and immediately on system sleep, screen lock, session switch, or (iOS)
/// entering the background and protected data becoming unavailable. Locking drops the decrypted vault and clears
/// any secret this session left on the pasteboard, except when it is for entering the background.
@MainActor
@Observable
public final class VaultSession {
    public enum State {
        case noVault
        /// The folder of the vault cannot be looked into (`VaultStore.isReachable`): there may or may not be a vault.
        case unreachable
        case locked
        case unlocked(UnlockedVault)
        /// There is a vault, but only a backup can bring it back.
        case recovery(Recovery)
    }

    public enum Recovery: Equatable, Sendable {
        /// The file does not decode, or the right password showed that its contents do not verify. It stays in place.
        case damaged
        /// There is no file, but there are backups.
        case missing
    }

    public enum SessionError: Error, Equatable {
        case locked
        case noVault
        case unreachable
        case vaultExists
        /// The vault file is gone, but there are backups.
        case needsRecovery
        /// The vault file is no longer the one the user agreed to replace.
        case fileChanged
        /// The place picked for a copy is in the folder of the vault.
        case inVaultFolder
        /// What was picked to start from is not a regular file, or too large for a vault file.
        case notAVaultFile
    }

    /// Changes that are only in memory because they could not be written.
    public struct FailedSave {
        /// When the first of these changes failed to save.
        public let since: Date
        /// Everything newer than this is only in memory: `since`, or, if the file no longer holds this vault, the time of
        /// the last change that the vault's newest backup has. Nil if there is no backup.
        public let savedUntil: Date?
        public let lastTried: Date
        public let error: any Error
        /// The vault's change counter at the last attempt.
        fileprivate let sequence: UInt64
    }

    /// Changes that were dropped because the vault locked while it could not be saved, or before a batch was.
    public struct LostChanges: Codable, Equatable, Sendable {
        /// Nil if nothing of the vault was left on disk.
        public let since: Date?
        public let until: Date
    }

    public private(set) var state: State
    /// Whether a biometric-protected copy of the vault key exists for this vault.
    public private(set) var isBiometricUnlockEnabled = false
    /// The last failure publishing AutoFill identities, cleared by the next success.
    public private(set) var autoFillError: (any Error)?
    /// Increments whenever vault contents may have changed (unlock, local edit, merge from disk or sync).
    /// `UnlockedVault` is not observable, so views read this to re-render.
    public private(set) var revision = 0 { didSet { changeHandlers.forEach { $0() } } }
    /// Set while the open vault holds changes that failed to save.
    public private(set) var failedSave: FailedSave?
    /// What automatic locking dropped, until `dismissLostChanges()`. Kept in `defaults`, so it also outlives the app.
    public private(set) var lostChanges: LostChanges? {
        didSet { defaults.set(lostChanges.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.lostChangesKey) }
    }
    private static let lostChangesKey = "VaultKeepLostChanges"
    /// The name of the copy kept of a damaged file the open vault was written over, until `dismissKeptDamagedCopy()`.
    /// Kept in `defaults`.
    public private(set) var keptDamagedCopy: String? {
        didSet { defaults.set(keptDamagedCopy, forKey: Self.keptDamagedCopyKey) }
    }
    private static let keptDamagedCopyKey = "VaultKeepKeptDamagedCopy"
    /// Whether the vault file could not be opened and there are backups: the lock screen then offers to open one.
    public private(set) var offersBackup = false
    /// The digest of the file the right password or the open vault last showed to be damaged, so that it is still known
    /// once the vault is locked or the app restarted. Read from `defaults` only at the start: macOS now and then goes on
    /// giving a process the value it replaced.
    @ObservationIgnored private var damagedFile: Data? {
        didSet { defaults.set(damagedFile, forKey: Self.damagedFileKey) }
    }
    private static let damagedFileKey = "VaultKeepDamagedFile"
    /// A backup opened with no vault open, to look at until the user confirms replacing the vault file with it.
    public internal(set) var openedBackup: OpenedBackup?
    /// A file opened where there is no vault, until the user confirms starting from it.
    public internal(set) var openedFile: OpenedFile?
    /// Raised to make a backup that is still opening come to nothing, like `lockCount` for unlocking.
    @ObservationIgnored var backupRequest = 0
    /// Runs before the vault file is replaced with a backup: what was synced from other devices has to be asked for
    /// again.
    @ObservationIgnored var willReplaceVaultFile: (() -> Void)?
    /// Run at every lock, for what was allowed only while the vault was open.
    @ObservationIgnored private var lockHandlers: [() -> Void] = []
    @ObservationIgnored private var changeHandlers: [() -> Void] = []
    @ObservationIgnored private var unlockHandlers: [() -> Void] = []
    @ObservationIgnored private var discardHandlers: [() -> Void] = []

    @ObservationIgnored public let store: VaultStore
    @ObservationIgnored public let biometrics: any BiometricKeyStoring
    @ObservationIgnored public let clipboard: ClipboardService
    @ObservationIgnored private let defaults: UserDefaults
    /// Whether saving updates the system's AutoFill suggestions. By default only in an app with the extension that
    /// can fill them in.
    @ObservationIgnored public let publishesAutoFillIdentities: Bool
    /// Nil disables idle locking (system events still lock).
    @ObservationIgnored public var autoLockInterval: Duration? {
        didSet { scheduleAutoLock() }
    }
    @ObservationIgnored public var locksOnBackground = true

    /// Counts locks, also those made while the session is locked. Unlocking takes time, so every way of
    /// unlocking notes the count when it starts and passes it to `finishUnlock`.
    @ObservationIgnored public private(set) var lockCount = 0
    /// Counts the batches `apply` wrote, so that an unlock can tell that one was written while it ran.
    @ObservationIgnored private var batchesSaved = 0
    @ObservationIgnored private(set) var lastActivity = ContinuousClock.now
    @ObservationIgnored private var autoLockTask: Task<Void, Never>?
    @ObservationIgnored private var autoFillTask: Task<Void, Never>?
    @ObservationIgnored private var observers: NotificationObservers?

    public init(store: VaultStore, biometrics: any BiometricKeyStoring = BiometricKeyStore(),
                clipboard: ClipboardService = ClipboardService(), defaults: UserDefaults = .standard,
                autoLockInterval: Duration? = .seconds(300),
                publishesAutoFillIdentities: Bool = Bundle.main.containsAutoFillExtension,
                observesSystemEvents: Bool = true) {
        self.store = store
        self.biometrics = biometrics
        self.clipboard = clipboard
        self.defaults = defaults
        self.autoLockInterval = autoLockInterval
        self.publishesAutoFillIdentities = publishesAutoFillIdentities
        let damagedFile = defaults.data(forKey: Self.damagedFileKey)
        self.damagedFile = damagedFile
        state = Self.closedState(store: store, damagedFile: damagedFile)
        keptDamagedCopy = defaults.string(forKey: Self.keptDamagedCopyKey)
        lostChanges = defaults.data(forKey: Self.lostChangesKey)
            .flatMap { try? JSONDecoder().decode(LostChanges.self, from: $0) }
        if let id = try? storedVaultID() { isBiometricUnlockEnabled = biometrics.hasKey(for: id) }
        if observesSystemEvents { observers = NotificationObservers(session: self) }
    }

    public var vault: UnlockedVault? {
        if case .unlocked(let vault) = state { vault } else { nil }
    }

    // MARK: Lifecycle

    /// Creates, saves and unlocks a new vault. If `enableBiometrics` is set and storing the key fails, the vault
    /// still exists and stays unlocked; the error is rethrown. If `lock()` was called meanwhile, the vault is saved
    /// but stays locked, and `enableBiometrics` throws `SessionError.locked`.
    public func createVault(password: String, enableBiometrics: Bool, kdf: KDFParams = .standard()) async throws {
        try expectNoVaultToReplace()
        let lockCountAtStart = lockCount
        let vault = try await Self.create(password: password, kdf: kdf)
        try store.save(vault)
        _ = finishUnlock(vault, lockCountAtStart: lockCountAtStart)
        publishAutoFill(vault)
        if enableBiometrics { try self.enableBiometrics() }
    }

    /// Saves and unlocks a replica received by pairing (`UnlockedVault.join`). It opens with the same master
    /// password as the inviting device; records arrive with the first sync. `lockCountAtStart` is `lockCount` when
    /// the user started joining: if `lock()` was called since, the replica is saved but stays locked.
    public func adoptJoinedVault(_ vault: UnlockedVault, lockCountAtStart: Int) throws {
        try expectNoVaultToReplace()
        try store.save(vault)
        _ = finishUnlock(vault, lockCountAtStart: lockCountAtStart)
    }

    /// Key derivation runs off the main actor. Throws `SessionError.locked` if `lock()` was called meanwhile.
    public func unlock(password: String) async throws {
        let lockCountAtStart = lockCount
        let batchesAtStart = batchesSaved
        let data = try loadVaultData()
        let vault: UnlockedVault
        do {
            vault = try await Self.open(data, password: password)
        } catch VaultError.damaged {
            noteDamaged(data)
            throw VaultError.damaged
        } catch let error as VaultError where error == .wrongPasswordOrCorrupted || error == .unsupportedKDF {
            offerBackup()
            throw error
        }
        guard finishUnlock(vault, lockCountAtStart: lockCountAtStart) else { throw SessionError.locked }
        if batchesSaved != batchesAtStart { takeInSavedBatch() }
    }

    /// Shows the biometric prompt with `reason`. On `BiometricError.keyInvalidated` the stored key is gone or
    /// the enrollment changed: `isBiometricUnlockEnabled` turns false and the user must unlock with the password.
    /// Throws `SessionError.locked` if `lock()` was called meanwhile, also while the prompt was showing.
    public func unlockWithBiometrics(reason: String) async throws {
        let lockCountAtStart = lockCount
        let batchesAtStart = batchesSaved
        let data = try loadVaultData()
        let vault: UnlockedVault
        do {
            let id = try UnlockedVault.vaultID(in: data)
            let key: Data
            do {
                key = try await biometrics.load(for: id, reason: reason)
            } catch {
                if error == .keyInvalidated {
                    try? biometrics.delete(for: id)
                    isBiometricUnlockEnabled = false
                }
                throw error
            }
            vault = try await Self.open(data, vaultKey: key)
        } catch VaultError.damaged {
            noteDamaged(data)
            throw VaultError.damaged
        } catch VaultError.wrongPasswordOrCorrupted {
            throw BiometricError.keyDoesNotFit
        }
        guard finishUnlock(vault, lockCountAtStart: lockCountAtStart) else { throw SessionError.locked }
        if batchesSaved != batchesAtStart { takeInSavedBatch() }
    }

    func onLock(_ handler: @escaping () -> Void) {
        lockHandlers.append(handler)
    }

    /// Run whenever `revision` changes.
    func onVaultChange(_ handler: @escaping () -> Void) {
        changeHandlers.append(handler)
    }

    /// Run after every unlock.
    func onUnlock(_ handler: @escaping () -> Void) {
        unlockHandlers.append(handler)
    }

    /// Run at a lock that drops an open vault, once it has been saved for the last time and while it is still open.
    public func onDiscard(_ handler: @escaping () -> Void) {
        discardHandlers.append(handler)
    }

    /// Locks whatever happens, for locks nobody can answer a question about (idle, sleep, screen lock). Tries to save
    /// unsaved changes first; if that fails they are lost, which `lostChanges` then says. Also makes an unlock that is
    /// still running end locked.
    public func lock() {
        if let failure = endSession() { noteLostChanges(since: failure.savedUntil) }
    }

    /// The lock of an app that leaves the screen. What was copied stays for its time: leaving is how one gets to where it
    /// is pasted.
    func lockInBackground() {
        if let failure = endSession(clearsClipboard: false) { noteLostChanges(since: failure.savedUntil) }
    }

    /// Adds to what was lost before and not dismissed yet.
    private func noteLostChanges(since: Date?) {
        var since = since
        if let earlier = lostChanges {
            since = if let a = since, let b = earlier.since { min(a, b) } else { nil }
        }
        lostChanges = LostChanges(since: since, until: .now)
    }

    /// The lock a user asks for. If unsaved changes cannot be saved, throws and stays unlocked, so that the user can
    /// be asked before `lockDiscardingChanges()`.
    public func lockAfterSaving() throws {
        try ensureSaved()
        _ = endSession(saving: false)
    }

    /// Like `lock()`, once the user agreed to lose what cannot be saved: does not report it again.
    public func lockDiscardingChanges() {
        _ = endSession()
    }

    /// Returns what could not be saved.
    private func endSession(saving: Bool = true, clearsClipboard: Bool = true) -> FailedSave? {
        lockCount += 1
        autoLockTask?.cancel()
        autoLockTask = nil
        if clearsClipboard { clipboard.clearIfUnchanged() }
        closeBackup()
        lockHandlers.forEach { $0() }
        guard case .unlocked = state else { return nil }
        if saving { try? ensureSaved() }
        discardHandlers.forEach { $0() }
        let failure = failedSave
        failedSave = nil
        // Not simply locked: the file may be one that could not be put right.
        state = Self.closedState(store: store, damagedFile: damagedFile)
        return failure
    }

    /// Whether there is a lasting problem with the vault file that the user has not seen to.
    public var hasSaveNotice: Bool {
        failedSave != nil || lostChanges != nil || keptDamagedCopy != nil
    }

    /// While `apply` is writing a batch of logins, which goes on if the vault locks meanwhile.
    public var isSavingBatch: Bool { batchesBeingSaved > 0 }
    @ObservationIgnored private var batchesBeingSaved = 0

    public func dismissLostChanges() {
        lostChanges = nil
    }

    public func dismissKeptDamagedCopy() {
        keptDamagedCopy = nil
    }

    /// Stores the vault key behind the current biometric enrollment.
    public func enableBiometrics() throws {
        let vault = try unlockedVault()
        try biometrics.store(vault.vaultKeyData, for: vault.vaultID)
        isBiometricUnlockEnabled = true
    }

    public func disableBiometrics() throws {
        try biometrics.delete(for: vault?.vaultID ?? storedVaultID())
        isBiometricUnlockEnabled = false
    }

    // MARK: Auto-lock

    /// The idle time the user picks. Picking is using the app: a shorter one must not be over at once.
    public func chooseAutoLockInterval(_ interval: Duration?) {
        noteActivity()
        autoLockInterval = interval
    }

    /// Call on user interaction; restarts the idle interval.
    public func noteActivity() {
        lastActivity = .now
    }

    /// Locks if the idle interval has elapsed. Returns true if it locked.
    @discardableResult
    public func lockIfIdle() -> Bool {
        guard let deadline = autoLockDeadline, ContinuousClock.now >= deadline else { return false }
        lock()
        return true
    }

    private var autoLockDeadline: ContinuousClock.Instant? {
        guard vault != nil || openedBackup != nil || openedFile != nil, let autoLockInterval else { return nil }
        return lastActivity.advanced(by: autoLockInterval)
    }

    /// Sleeps until the current deadline, then re-checks: activity in the meantime pushes the deadline out.
    func scheduleAutoLock() {
        autoLockTask?.cancel()
        autoLockTask = Task { [weak self] in
            while let deadline = self?.autoLockDeadline {
                guard (try? await Task.sleep(until: deadline, clock: .continuous)) != nil else { return }
                self?.lockIfIdle()
            }
        }
    }

    fileprivate func systemWillSuspendOrSleep() { lock() }
    fileprivate func appDidEnterBackground() { if locksOnBackground { lockInBackground() } }
    fileprivate func appDidBecomeActive() { lockIfIdle() }
    fileprivate func appWillTerminate() { clipboard.clearIfUnchanged() }

    // MARK: Mutations

    @discardableResult
    public func add(_ draft: CredentialDraft) throws -> Credential {
        let vault = try unlockedVault()
        noteActivity()
        let credential = vault.add(draft)
        try? save()
        return credential
    }

    /// Changes nothing else, whatever an older copy of the login says.
    public func setFavorite(_ isFavorite: Bool, for id: UUID) throws {
        guard let login = vault?[id], login.favorite.value != isFavorite else { return }
        var draft = CredentialDraft(login)
        draft.favorite = isFavorite
        try update(id, to: draft)
    }

    public func update(_ id: UUID, to draft: CredentialDraft) throws {
        try unlockedVault().update(id, to: draft)
        noteActivity()
        try? save()
    }

    /// Moves an item to Recently Deleted.
    public func delete(_ id: UUID) throws {
        try unlockedVault().delete(id)
        noteActivity()
        try? save()
    }

    public func restore(_ id: UUID) throws {
        try unlockedVault().restore(id)
        noteActivity()
        try? save()
    }

    /// Removes items in Recently Deleted for good. Returns how many: another device may have put one back meanwhile.
    @discardableResult
    public func remove(_ ids: [UUID]) throws -> Int {
        let count = try unlockedVault().remove(ids)
        noteActivity()
        try? save()
        return count
    }

    /// Lets go of what has been in Recently Deleted long enough. Not a change the user made, so it is no activity.
    public func removeExpired(at now: Date = .now) {
        if let vault, vault.removeExpired(at: now) { try? save() }
    }

    /// Self-learning AutoFill: remembers that the user picked `id` for `url`.
    public func learn(url: String, for id: UUID) throws {
        try unlockedVault().learn(url: url, for: id)
        noteActivity()
        try? save()
    }

    /// Saves many changes at once: for an import a backup first, then one save, all off the main actor, so that the
    /// window stays responsive. Returns the logins that were added. Throws if it cannot be done, and then none of the
    /// changes are in the vault.
    ///
    /// `changes` gets the vault as the file holds it right before the save, with what other processes wrote, and makes
    /// the batch and whatever the caller wants back. If it returns nil, nothing is saved. A lock while this runs does
    /// not stop the save, and the session stays locked. If nothing is saved then, `lostChanges` says so.
    @discardableResult
    public func apply<Result: Sendable>(
        backingUp: Bool = true,
        _ changes: @escaping @Sendable (UnlockedVault) throws -> (LoginBatch, Result)?
    ) async throws -> (result: Result, added: [Credential])? {
        let vault = try unlockedVault()
        noteActivity()
        // The copy is made from the file, which must have everything this session has.
        try saveUnsavedChanges()
        let store = store, key = vault.vaultKeyData, start = Date()
        var outcome: BatchOutcome<Result>?
        batchesBeingSaved += 1
        defer {
            batchesBeingSaved -= 1
            // The lock closed the view that asked for this and would have shown the error.
            if outcome == nil, self.vault !== vault { noteLostChanges(since: start) }
        }
        do {
            outcome = try await Self.saveBatch(store: store, key: key, backingUp: backingUp, changes)
        } catch let error where [.damaged, .wrongPasswordOrCorrupted].contains(error as? VaultError)
            || (error as? CocoaError)?.code == .fileReadNoSuchFile {
            // A damaged or missing file is written again from memory first.
            try ensureSaved()
            outcome = try await Self.saveBatch(store: store, key: key, backingUp: backingUp, changes)
        }
        guard let outcome else { return nil }
        if !outcome.saved.isEmpty {
            batchesSaved += 1
            if self.vault === vault {
                vault.adopt(outcome.saved)
                revision += 1
                publishAutoFill(vault)
            } else {
                takeInSavedBatch()
            }
        }
        return (outcome.result, outcome.added)
    }

    /// For a session unlocked again since the batch started, which may have read the file from before it.
    private func takeInSavedBatch() {
        guard vault != nil else { return }
        // If this fails, the logins are on disk, and the next save or reload brings them in.
        try? reloadFromDisk()
        if let vault { publishAutoFill(vault) }
    }

    /// "Save all": saves in one batch, each as `pastedAsNew()`, those of `drafts` that are new to the vault as it is
    /// right before the save. Returns each saved login with the index of its draft.
    public func addNew(_ drafts: [CredentialDraft]) async throws -> [(Int, Credential)] {
        let done = try await apply { vault in
            let new = vault.newLogins(among: drafts)
            return (LoginBatch(added: try new.map { try drafts[$0].cleaned().pastedAsNew() }), new)
        }
        guard let done else { return [] }
        // Another process saved the others, which then show as saved.
        if done.result.count < drafts.count, vault != nil { try? reloadFromDisk() }
        return Array(zip(done.result, done.added))
    }

    /// Makes one change to several items in one save, or to none of them if that fails. Returns what changed, whose `undo`
    /// takes it back. No backup of its own: every change can be taken back.
    @discardableResult
    public func make(_ edits: ItemEdits) async throws -> ItemEdits {
        let done = try await apply(backingUp: false) { vault in
            let effective = vault.effective(edits)
            return (LoginBatch(edits: effective), effective)
        }
        return done?.result ?? ItemEdits(edits.change, of: [])
    }

    /// Gives one login what others of the same account have, and moves these to Recently Deleted, all in one save. Nil if one
    /// of them is gone meanwhile, or if they have several one-time codes, unless the user agreed to that: `joiningCodes`.
    public func join(_ others: [UUID], into kept: UUID, joiningCodes: Bool) async throws -> LoginJoin? {
        try await apply(backingUp: false) { $0.join(others, into: kept, joiningCodes: joiningCodes) }?.result
    }

    public func undo(_ join: LoginJoin) async throws {
        try await apply(backingUp: false) { ($0.undo(join), ()) }
    }

    /// Changes these addresses to https in one save. Nothing is asked of the websites.
    public func secure(_ websites: [InsecureWebsite]) async throws -> SecuredWebsites {
        try await apply(backingUp: false) { $0.secure(websites) }?.result ?? SecuredWebsites()
    }

    public func undo(_ done: SecuredWebsites) async throws {
        try await apply(backingUp: false) { ($0.undo(done), ()) }
    }

    private struct BatchOutcome<Result: Sendable>: Sendable {
        let result: Result
        let added: [Credential]
        let saved: [SavedLogin]
    }

    private nonisolated static func saveBatch<Result: Sendable>(
        store: VaultStore, key: Data, backingUp: Bool,
        _ changes: @Sendable (UnlockedVault) throws -> (LoginBatch, Result)?
    ) async throws -> BatchOutcome<Result>? {
        let copy = try UnlockedVault.open(store.load(), vaultKey: key)
        guard let (batch, result) = try changes(copy) else { return nil }
        guard !batch.isEmpty else {
            return BatchOutcome(result: result, added: [], saved: [])
        }
        if backingUp { try store.makeBackup(of: copy) }
        let before = copy.sequence
        let added = copy.apply(batch)
        try store.save(copy)
        // After the save, which numbers the logins again if another process saved meanwhile.
        let changed = copy.saved(since: before)
        return BatchOutcome(result: result, added: added, saved: changed)
    }

    /// Merges changes another process (the AutoFill extension) saved, writes the vault and republishes AutoFill
    /// identities. Mutation helpers call this; call it yourself after changing `vault` directly (sync merges). It does
    /// not count as user activity, so merges from other devices never postpone auto-lock.
    /// A `generated` password, whose site is nil if it was made in the app, is kept only if the save succeeds, and is not a change at risk if it fails; the same
    /// goes for a `change` of the master password.
    public func save(adding generated: (password: String, site: String?)? = nil,
                     changing change: PasswordChange? = nil) throws {
        let vault = try unlockedVault()
        do {
            try store.save(vault, adding: generated, changing: change) { keptDamagedCopy = $0.lastPathComponent }
        } catch {
            // Show a change that is only in memory, but do not count retries: sync tries again on every revision.
            if failedSave?.sequence != vault.sequence { revision += 1 }
            if vault.hasUnsavedChanges {
                let now = Date(), since = failedSave?.since ?? now
                let savedUntil = fileHolds(vault) ? since : lastChangeInBackups(of: vault).map { min($0, since) }
                failedSave = FailedSave(since: since, savedUntil: savedUntil, lastTried: now, error: error,
                                        sequence: vault.sequence)
            } else {
                failedSave = nil
            }
            throw error
        }
        failedSave = nil
        revision += 1
        publishAutoFill(vault)
    }

    /// Whether what was saved of `vault` earlier is still in the vault file.
    private func fileHolds(_ vault: UnlockedVault) -> Bool {
        guard let data = try? store.load() else { return false }
        do {
            return try vault.openCopy(data) != nil
        } catch VaultError.unsupportedFormat(_) {
            // A newer version took the vault over.
            return true
        } catch {
            return false
        }
    }

    /// The date of a backup is that of the copy, which can lack changes made before it. The change in turn can be dated
    /// in the future, by a device whose clock was ahead.
    private func lastChangeInBackups(of vault: UnlockedVault) -> Date? {
        for backup in (try? store.datedBackups()) ?? [] {
            if let data = try? Data(contentsOf: backup.url), let copy = try? vault.openCopy(data) {
                return min(copy.lastChange, backup.date)
            }
        }
        return nil
    }

    /// Does nothing if everything is on disk, as far as this session knows. If it throws, `failedSave` says what is at
    /// risk.
    public func saveUnsavedChanges() throws {
        guard let vault, vault.hasUnsavedChanges else { return }
        do {
            try save()
        } catch {
            // Reading the file can show that it has every change already.
            if vault.hasUnsavedChanges { throw error }
        }
    }

    /// `saveUnsavedChanges`, but looks at the file first: one that another program damaged or removed is written again,
    /// which only the open vault can do. For when the vault is about to leave memory, and for another try.
    public func ensureSaved() throws {
        // If this fails, `failedSave` says so, or a newer version wrote the file.
        try? reloadFromDisk()
        try saveUnsavedChanges()
    }

    /// Catches up with what another process did to the vault file. Unlocked: merges the changes the AutoFill
    /// extension (or the app) saved, and writes a damaged or missing file again. Otherwise: notices a vault that was
    /// created, removed, damaged or repaired, and biometric unlock that was switched on or off, since this session
    /// started.
    public func reloadFromDisk() throws {
        guard case .unlocked(let vault) = state else {
            switch (state, Self.closedState(store: store, damagedFile: damagedFile)) {
            case (.noVault, .noVault), (.locked, .locked), (.unreachable, .unreachable): break
            case (.recovery(let shown), .recovery(let problem)) where shown == problem: break
            case (_, let now):
                state = now
                closeBackup()
            }
            let enabled = (try? storedVaultID()).map(biometrics.hasKey(for:)) ?? false
            if enabled != isBiometricUnlockEnabled { isBiometricUnlockEnabled = enabled }
            return
        }
        // Missing, or there but unreadable: saving puts the one right and notes the other in `failedSave`.
        guard let data = try? store.load() else { return try save() }
        let generated = vault.generatedPasswords
        let changed: Set<UUID>
        do {
            changed = try vault.absorb(data)
        } catch VaultError.damaged {
            // In case it cannot be written again now.
            rememberDamaged(data)
            return try save()
        }
        // What another process wrote can replace the change that failed to save.
        if !vault.hasUnsavedChanges { failedSave = nil }
        if !changed.isEmpty || vault.generatedPasswords != generated { revision += 1 }
    }

    // MARK: Helpers

    private func unlockedVault() throws(SessionError) -> UnlockedVault {
        switch state {
        case .unlocked(let vault): vault
        case .locked, .recovery: throw .locked
        case .noVault: throw .noVault
        case .unreachable: throw .unreachable
        }
    }

    /// What the session shows while no vault is in memory.
    private static func closedState(store: VaultStore, damagedFile: Data?) -> State {
        guard store.isReachable else { return .unreachable }
        guard store.exists else {
            // Backups that cannot be listed may well be there.
            return (try? store.datedBackups())?.isEmpty == true ? .noVault : .recovery(.missing)
        }
        // A file that cannot be read now is not known to be damaged: unlocking says what is wrong with it.
        guard let data = try? store.load() else { return .locked }
        if damagedFile == digest(data) { return .recovery(.damaged) }
        do {
            _ = try UnlockedVault.vaultID(in: data)
        } catch VaultError.damaged {
            return .recovery(.damaged)
        } catch {}
        return .locked
    }

    /// Creating and joining write a new vault file, which must never happen where a vault is or was.
    func expectNoVaultToReplace() throws(SessionError) {
        switch Self.closedState(store: store, damagedFile: damagedFile) {
        case .noVault: return
        case .unreachable: throw .unreachable
        case .locked, .unlocked, .recovery: throw .vaultExists
        }
    }

    private func noteDamaged(_ data: Data) {
        rememberDamaged(data)
        // Never in place of a vault that another screen unlocked meanwhile.
        if vault == nil { try? reloadFromDisk() }
    }

    private func rememberDamaged(_ data: Data) {
        damagedFile = Self.digest(data)
    }

    nonisolated static func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    private func offerBackup() {
        offersBackup = vault == nil && (try? store.datedBackups())?.isEmpty == false
    }

    private func loadVaultData() throws -> Data {
        guard store.exists else {
            // Removed since this session last looked: with backups, the lock screen gives way to recovery.
            try? reloadFromDisk()
            if case .recovery = state { throw SessionError.needsRecovery }
            if case .unreachable = state { throw SessionError.unreachable }
            throw SessionError.noVault
        }
        do {
            return try store.load()
        } catch {
            offerBackup()
            throw error
        }
    }

    private func storedVaultID() throws -> UUID {
        try UnlockedVault.vaultID(in: store.load())
    }

    /// The only place that unlocks the session. A lock always wins: if there was one after the unlock started, this
    /// returns false, and a vault saved for the first time shows as locked.
    func finishUnlock(_ vault: UnlockedVault, lockCountAtStart: Int) -> Bool {
        guard lockCount == lockCountAtStart else {
            if case .noVault = state, store.exists { state = .locked }
            return false
        }
        // Two screens can be unlocking at once. The vault already in use may hold changes that are not on disk.
        if self.vault == nil { state = .unlocked(vault) }
        closeBackup()
        offersBackup = false
        revision += 1
        isBiometricUnlockEnabled = biometrics.hasKey(for: vault.vaultID)
        noteActivity()
        scheduleAutoLock()
        unlockHandlers.forEach { $0() }
        return true
    }

    /// Identity-store updates run in order, so an older snapshot can never overwrite a newer one.
    func publishAutoFill(_ vault: UnlockedVault) {
        guard publishesAutoFillIdentities else { return }
        let credentials = vault.credentials
        let previous = autoFillTask
        autoFillTask = Task { [weak self] in
            await previous?.value
            do {
                try await AutoFillIdentities.rebuild(from: credentials)
                self?.autoFillError = nil
            } catch {
                self?.autoFillError = error
            }
        }
    }

    private nonisolated static func create(password: String, kdf: KDFParams) async throws -> sending UnlockedVault {
        try UnlockedVault.create(password: password, kdf: kdf)
    }

    nonisolated static func open(_ data: Data, password: String) async throws -> sending UnlockedVault {
        try UnlockedVault.open(data, password: password)
    }

    private nonisolated static func open(_ data: Data, vaultKey: Data) async throws -> sending UnlockedVault {
        try UnlockedVault.open(data, vaultKey: vaultKey)
    }

    // MARK: Location

    /// The app group of this app or extension, from its signature and the name in its bundle.
    public nonisolated static func appGroup(in bundle: Bundle) -> String? {
        AppGroup.current(bundleName: bundle.object(forInfoDictionaryKey: "VaultKeepAppGroup") as? String)
    }

    /// `<shared folder>/Vault` for a program with an app group, so the app and its AutoFill extension share one file;
    /// `<Application Support>/VaultKeep` for one without (source builds). In a trial run, `VaultKeep` in the
    /// `TrialDirectory`. A shared folder that cannot be reached is not swapped for the other: that would show another
    /// vault, or none, as this app's own.
    public nonisolated static func vaultDirectory(
        appGroup: String?,
        container: (String) -> URL? = { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
    ) -> URL {
        if let trial = TrialDirectory.url() { return trial.appending(path: "VaultKeep", directoryHint: .isDirectory) }
        guard let appGroup else {
            return URL.applicationSupportDirectory.appending(path: "VaultKeep", directoryHint: .isDirectory)
        }
        return (container(appGroup) ?? SocketLocation.sharedFolder(appGroup))
            .appending(path: "Vault", directoryHint: .isDirectory)
    }

}

/// Registers the system notifications that lock or re-check the session, and unregisters them when released.
private final class NotificationObservers: @unchecked Sendable {
    // Written once in init, read only in deinit.
    private var tokens: [(NotificationCenter, any NSObjectProtocol)] = []

    @MainActor
    init(session: VaultSession) {
        func observe(_ center: NotificationCenter, _ name: Notification.Name,
                     _ action: @escaping @MainActor (VaultSession) -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak session] _ in
                MainActor.assumeIsolated { session.map(action) }
            }
            tokens.append((center, token))
        }
        #if canImport(UIKit)
        let center = NotificationCenter.default
        observe(center, UIApplication.didEnterBackgroundNotification) { $0.appDidEnterBackground() }
        observe(center, UIApplication.protectedDataWillBecomeUnavailableNotification) { $0.systemWillSuspendOrSleep() }
        observe(center, UIApplication.willEnterForegroundNotification) { $0.appDidBecomeActive() }
        #elseif canImport(AppKit)
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.willSleepNotification) { $0.systemWillSuspendOrSleep() }
        observe(workspace, NSWorkspace.screensDidSleepNotification) { $0.systemWillSuspendOrSleep() }
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.systemWillSuspendOrSleep() }
        observe(workspace, NSWorkspace.didWakeNotification) { $0.appDidBecomeActive() }
        observe(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked")) {
            $0.systemWillSuspendOrSleep()
        }
        observe(NotificationCenter.default, NSApplication.didBecomeActiveNotification) { $0.appDidBecomeActive() }
        observe(NotificationCenter.default, NSApplication.willTerminateNotification) { $0.appWillTerminate() }
        #endif
    }

    deinit {
        for (center, token) in tokens { center.removeObserver(token) }
    }
}
