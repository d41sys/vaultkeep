import Foundation
import Observation
import Security
import VaultCore
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Metadata for one local encrypted backup file in `VaultStore.backupsURL`.
public struct BackupInfo: Identifiable, Equatable, Sendable {
    public var id: URL { url }
    public let url: URL
    public let createdAt: Date
    public let byteCount: Int

    public init(url: URL, createdAt: Date, byteCount: Int) {
        self.url = url
        self.createdAt = createdAt
        self.byteCount = byteCount
    }
}

public enum PasswordChangeError: Error, LocalizedError, Equatable, Sendable {
    /// Another device synced a newer master-password change while Argon2 derivation was in flight.
    case superseded

    public var errorDescription: String? {
        switch self {
        case .superseded:
            "Your master password was updated on another device while this change was in progress. Try again."
        }
    }
}

/// The app's single owner of the vault: lock state, unlocking, persistence, auto-lock and AutoFill publishing.
///
/// Persistence is immediate: every mutation helper (and `save()`, for changes made directly on `vault`, such as
/// sync merges) writes the whole vault through `VaultStore` before returning, so nothing is lost if the app is
/// killed. A vault serializes in milliseconds, and `VaultStore` throttles backups itself. If a save throws, the
/// change stays in memory and is written by the next successful save.
///
/// Auto-lock: the vault locks once `autoLockInterval` passes without `noteActivity()`, measured on the
/// continuous clock (time asleep counts), and immediately on system sleep, screen lock, session switch, or (iOS)
/// entering the background and protected data becoming unavailable. Locking drops the decrypted vault and clears
/// any secret this session left on the pasteboard.
@MainActor
@Observable
public final class VaultSession {
    public enum State {
        case noVault
        case locked
        case unlocked(UnlockedVault)
    }

    public enum SessionError: Error, Equatable {
        case locked
        case noVault
        case vaultExists
    }

    public private(set) var state: State
    /// Whether a biometric-protected copy of the vault key exists for this vault.
    public private(set) var isBiometricUnlockEnabled = false
    /// The last failure publishing AutoFill identities, cleared by the next success.
    public private(set) var autoFillError: (any Error)?
    /// Increments whenever vault contents may have changed (unlock, local edit, merge from disk or sync).
    /// `UnlockedVault` is not observable, so views read this to re-render.
    public private(set) var revision = 0

    @ObservationIgnored public let store: VaultStore
    @ObservationIgnored public let biometrics: BiometricKeyStore
    @ObservationIgnored public let clipboard: ClipboardService
    @ObservationIgnored public var publishesAutoFillIdentities: Bool
    /// Nil disables idle locking (system events still lock).
    @ObservationIgnored public var autoLockInterval: Duration? {
        didSet { scheduleAutoLock() }
    }
    @ObservationIgnored public var locksOnBackground = true

    @ObservationIgnored private var lastActivity = ContinuousClock.now
    @ObservationIgnored private var autoLockTask: Task<Void, Never>?
    @ObservationIgnored private var autoFillTask: Task<Void, Never>?
    @ObservationIgnored private var observers: NotificationObservers?

    public init(store: VaultStore, biometrics: BiometricKeyStore = BiometricKeyStore(),
                clipboard: ClipboardService = ClipboardService(), autoLockInterval: Duration? = .seconds(300),
                publishesAutoFillIdentities: Bool = true, observesSystemEvents: Bool = true) {
        self.store = store
        self.biometrics = biometrics
        self.clipboard = clipboard
        self.autoLockInterval = autoLockInterval
        self.publishesAutoFillIdentities = publishesAutoFillIdentities
        state = store.exists ? .locked : .noVault
        if let id = try? storedVaultID() { isBiometricUnlockEnabled = biometrics.hasKey(for: id) }
        if observesSystemEvents { observers = NotificationObservers(session: self) }
    }

    public var vault: UnlockedVault? {
        if case .unlocked(let vault) = state { vault } else { nil }
    }

    // MARK: Lifecycle

    /// Creates, saves and unlocks a new vault. If `enableBiometrics` is set and storing the key fails, the vault
    /// still exists and stays unlocked; the error is rethrown.
    public func createVault(password: String, enableBiometrics: Bool, kdf: KDFParams = .standard()) async throws {
        guard !store.exists else { throw SessionError.vaultExists }
        let vault = try await Self.create(password: password, kdf: kdf)
        try store.save(vault)
        didUnlock(vault)
        publishAutoFill(vault)
        if enableBiometrics { try self.enableBiometrics() }
    }

    /// Saves and unlocks a replica received by pairing (`UnlockedVault.join`). It opens with the same master
    /// password as the inviting device; records arrive with the first sync.
    public func adoptJoinedVault(_ vault: UnlockedVault) throws {
        guard !store.exists else { throw SessionError.vaultExists }
        try store.save(vault)
        didUnlock(vault)
    }

    /// Key derivation runs off the main actor.
    public func unlock(password: String) async throws {
        let data = try loadVaultData()
        didUnlock(try await Self.open(data, password: password))
    }

    /// Shows the biometric prompt with `reason`. On `BiometricError.keyInvalidated` the stored key is gone or
    /// the enrollment changed: `isBiometricUnlockEnabled` turns false and the user must unlock with the password.
    public func unlockWithBiometrics(reason: String) async throws {
        let data = try loadVaultData()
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
        didUnlock(try await Self.open(data, vaultKey: key))
    }

    public func lock() {
        autoLockTask?.cancel()
        autoLockTask = nil
        clipboard.clearIfUnchanged()
        if case .unlocked = state { state = .locked }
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
        guard case .unlocked = state, let autoLockInterval else { return nil }
        return lastActivity.advanced(by: autoLockInterval)
    }

    /// Sleeps until the current deadline, then re-checks: activity in the meantime pushes the deadline out.
    private func scheduleAutoLock() {
        autoLockTask?.cancel()
        autoLockTask = Task { [weak self] in
            while let deadline = self?.autoLockDeadline {
                guard (try? await Task.sleep(until: deadline, clock: .continuous)) != nil else { return }
                self?.lockIfIdle()
            }
        }
    }

    fileprivate func systemWillSuspendOrSleep() { lock() }
    fileprivate func appDidEnterBackground() { if locksOnBackground { lock() } }
    fileprivate func appDidBecomeActive() { lockIfIdle() }

    // MARK: Mutations

    @discardableResult
    public func add(_ draft: CredentialDraft) throws -> Credential {
        let vault = try unlockedVault()
        noteActivity()
        let credential = vault.add(draft)
        try save()
        return credential
    }

    public func update(_ id: UUID, to draft: CredentialDraft) throws {
        try unlockedVault().update(id, to: draft)
        noteActivity()
        try save()
    }

    public func delete(_ id: UUID) throws {
        try unlockedVault().delete(id)
        noteActivity()
        try save()
    }

    /// Self-learning AutoFill: remembers that the user picked `id` for `url`.
    public func learn(url: String, for id: UUID) throws {
        try unlockedVault().learn(url: url, for: id)
        noteActivity()
        try save()
    }

    // MARK: Master Password & Backups

    /// Verifies `current` and re-wraps the vault key under `newPassword` off the main actor, then adopts and
    /// persists the updated wrapping on `@MainActor`. Biometric unlock stays valid because the vault key itself
    /// does not change.
    public func changePassword(current: String, to newPassword: String, kdf: KDFParams = .standard()) async throws {
        let capturedVault = try unlockedVault()
        noteActivity()
        let context = capturedVault.preparePasswordChange()
        let newWrapped = try await Task.detached(priority: .userInitiated) {
            try context.verifyAndWrap(current: current, new: newPassword, kdf: kdf)
        }.value
        guard self.vault === capturedVault else { throw SessionError.locked }
        guard capturedVault.adoptPreparedPasswordKey(newWrapped) else {
            throw PasswordChangeError.superseded
        }
        noteActivity()
        try save()
    }

    /// Lists encrypted backup snapshots in `store.backupsURL`, newest first.
    public func listBackups() throws -> [BackupInfo] {
        try store.backups().map { url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let createdAt = VaultStore.backupDate(for: url) ?? values?.contentModificationDate ?? .distantPast
            let byteCount = values?.fileSize ?? 0
            return BackupInfo(url: url, createdAt: createdAt, byteCount: byteCount)
        }
    }

    /// Immediately writes an encrypted backup of the current on-disk vault file.
    @discardableResult
    public func createBackupNow() throws -> URL {
        _ = try unlockedVault()
        noteActivity()
        return try store.createBackup()
    }

    /// Decrypts and previews the effect of restoring the backup at `url` without mutating the vault.
    public func previewBackup(at url: URL, mode: UnlockedVault.RestoreMode = .mergeAndRevert) throws -> UnlockedVault.RestorePreview {
        let vault = try unlockedVault()
        let data = try store.loadBackup(at: url)
        return try vault.previewRestore(from: data, mode: mode)
    }

    /// Absorbs any concurrent disk changes (e.g. from AutoFill), takes a safety backup of the current vault,
    /// applies a CRDT-safe restore from `url`, and persists the result.
    @discardableResult
    public func restoreBackup(at url: URL, mode: UnlockedVault.RestoreMode = .mergeAndRevert) throws -> UnlockedVault.RestoreSummary {
        let vault = try unlockedVault()
        try reloadFromDisk()
        let data = try store.loadBackup(at: url)
        _ = try vault.previewRestore(from: data, mode: mode)
        _ = try store.createBackup()
        let summary = try vault.restore(from: data, mode: mode)
        noteActivity()
        try save()
        return summary
    }

    /// Merges changes another process (the AutoFill extension) saved, writes the vault and republishes AutoFill
    /// identities. Mutation helpers call this; call it yourself after changing `vault` directly (sync merges,
    /// password change). It does not count as user activity, so merges from other devices never postpone auto-lock.
    public func save() throws {
        let vault = try unlockedVault()
        try store.save(vault)
        revision += 1
        publishAutoFill(vault)
    }

    /// Catches up with what another process did to the vault file. Unlocked: merges the changes the AutoFill
    /// extension (or the app) saved. Otherwise: notices a vault that was created or removed, and biometric unlock
    /// that was switched on or off, since this session started.
    public func reloadFromDisk() throws {
        guard case .unlocked(let vault) = state else {
            switch (state, store.exists) {
            case (.noVault, true): state = .locked
            case (.locked, false): state = .noVault
            default: break
            }
            let enabled = (try? storedVaultID()).map(biometrics.hasKey(for:)) ?? false
            if enabled != isBiometricUnlockEnabled { isBiometricUnlockEnabled = enabled }
            return
        }
        guard store.exists, !(try vault.absorb(store.load())).isEmpty else { return }
        revision += 1
    }

    // MARK: Helpers

    private func unlockedVault() throws(SessionError) -> UnlockedVault {
        switch state {
        case .unlocked(let vault): vault
        case .locked: throw .locked
        case .noVault: throw .noVault
        }
    }

    private func loadVaultData() throws -> Data {
        guard store.exists else { throw SessionError.noVault }
        return try store.load()
    }

    private func storedVaultID() throws -> UUID {
        try UnlockedVault.vaultID(in: loadVaultData())
    }

    private func didUnlock(_ vault: UnlockedVault) {
        state = .unlocked(vault)
        revision += 1
        isBiometricUnlockEnabled = biometrics.hasKey(for: vault.vaultID)
        noteActivity()
        scheduleAutoLock()
    }

    /// Identity-store updates run in order, so an older snapshot can never overwrite a newer one.
    private func publishAutoFill(_ vault: UnlockedVault) {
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

    private nonisolated static func open(_ data: Data, password: String) async throws -> sending UnlockedVault {
        try UnlockedVault.open(data, password: password)
    }

    private nonisolated static func open(_ data: Data, vaultKey: Data) async throws -> sending UnlockedVault {
        try UnlockedVault.open(data, vaultKey: vaultKey)
    }

    // MARK: Location

    /// `<App Group container>/Vault` when the process is entitled to `appGroup`, so the app and its AutoFill
    /// extension share one file; otherwise `<Application Support>/VaultKeep` (unsigned development builds).
    public nonisolated static func vaultDirectory(appGroup: String?) -> URL {
        if let appGroup, isEntitled(toAppGroup: appGroup),
           let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) {
            return container.appending(path: "Vault", directoryHint: .isDirectory)
        }
        return URL.applicationSupportDirectory.appending(path: "VaultKeep", directoryHint: .isDirectory)
    }

    /// iOS returns no container without the entitlement. macOS returns a path regardless, so the entitlement is
    /// read from the code signature.
    private nonisolated static func isEntitled(toAppGroup group: String) -> Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let groups = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil)
        else { return false }
        return (groups as? [String])?.contains(group) ?? false
        #else
        return true
        #endif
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
        #endif
    }

    deinit {
        for (center, token) in tokens { center.removeObserver(token) }
    }
}
