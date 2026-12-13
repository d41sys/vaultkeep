import Foundation
import Observation
import Security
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
    /// Active Travel Mode state for the current vault.
    public private(set) var travelMode = TravelModeConfig(isEnabled: false)
    /// True only while an ephemeral RAM-only decoy vault is open. Never persisted.
    public private(set) var isDecoySession = false
    /// Whether a Keychain duress policy is configured for this vault (always `false` in decoy mode).
    public private(set) var isDuressConfigured = false
    /// The last failure publishing AutoFill identities, cleared by the next success.
    public private(set) var autoFillError: (any Error)?
    /// Increments whenever vault contents may have changed (unlock, local edit, merge from disk or sync).
    /// `UnlockedVault` is not observable, so views read this to re-render.
    public private(set) var revision = 0

    @ObservationIgnored public let store: VaultStore
    @ObservationIgnored public let biometrics: BiometricKeyStore
    @ObservationIgnored public let clipboard: ClipboardService
    @ObservationIgnored public let travelStore: TravelModeStore
    @ObservationIgnored public let duressStore: DuressStore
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
        self.travelStore = TravelModeStore(directory: store.directory)
        self.duressStore = DuressStore(accessGroup: biometrics.accessGroup)
        self.autoLockInterval = autoLockInterval
        self.publishesAutoFillIdentities = publishesAutoFillIdentities
        state = store.exists ? .locked : .noVault
        if let id = try? storedVaultID() {
            isBiometricUnlockEnabled = biometrics.hasKey(for: id)
            travelMode = travelStore.load(for: id)
            isDuressConfigured = duressStore.hasConfig(for: id)
        }
        if observesSystemEvents { observers = NotificationObservers(session: self) }
    }

    public var isDuressSupported: Bool { DuressStore.isSupported }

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
        do {
            didUnlock(try await Self.open(data, password: password))
        } catch let error as VaultError where error == .wrongPasswordOrCorrupted {
            guard DuressStore.isSupported,
                  let vaultID = try? UnlockedVault.vaultID(in: data),
                  let config = try? duressStore.load(for: vaultID) else {
                throw error
            }
            // Sequential off-main-actor verification keeps peak memory within 32 MiB.
            let matched = await Self.verifyDuress(passcode: password, config: config)
            guard matched else { throw error }
            try await handleDuressTrigger(passcode: password, config: config)
        }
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
        let wasDecoy = isDecoySession
        isDecoySession = false
        if case .unlocked = state {
            state = store.exists ? .locked : .noVault
        }
        if wasDecoy {
            refreshLockedMetadata()
            revision += 1
        }
    }

    /// Stores the vault key behind the current biometric enrollment.
    public func enableBiometrics() throws {
        if isDecoySession { throw BiometricError.notAvailable }
        let vault = try unlockedVault()
        try biometrics.store(vault.vaultKeyData, for: vault.vaultID)
        isBiometricUnlockEnabled = true
    }

    public func disableBiometrics() throws {
        if isDecoySession {
            isBiometricUnlockEnabled = false
            return
        }
        try biometrics.delete(for: vault?.vaultID ?? storedVaultID())
        isBiometricUnlockEnabled = false
    }

    // MARK: Travel Mode

    /// Enables Travel Mode so only credentials carrying a safe tag are exposed across the app, browser, and AutoFill.
    public func enableTravelMode(safeTags: [String] = [TravelModeConfig.defaultSafeTag]) throws {
        let vault = try unlockedVault()
        noteActivity()
        let config = TravelModeConfig(isEnabled: true, safeTags: safeTags)
        if isDecoySession {
            vault.travelFilter = config
            travelMode = config
            revision += 1
            return
        }
        try travelStore.save(config, for: vault.vaultID)
        vault.travelFilter = config
        travelMode = config
        revision += 1
        publishAutoFill(vault)
    }

    /// Updates the configured safe tags without changing whether Travel Mode is currently enabled.
    public func updateTravelModeTags(_ safeTags: [String]) throws {
        let vault = try unlockedVault()
        noteActivity()
        let config = TravelModeConfig(isEnabled: travelMode.isEnabled, safeTags: safeTags)
        if isDecoySession {
            vault.travelFilter = config.isEnabled ? config : nil
            travelMode = config
            revision += 1
            return
        }
        try travelStore.save(config, for: vault.vaultID)
        vault.travelFilter = config.isEnabled ? config : nil
        travelMode = config
        revision += 1
        if config.isEnabled { publishAutoFill(vault) }
    }

    /// Disables Travel Mode after verifying the master password off the main actor.
    public func disableTravelMode(password: String) async throws {
        let vault = try unlockedVault()
        noteActivity()
        let wrappedKey = vault.passwordKey.value
        try await Self.verifyPassword(password, against: wrappedKey)
        guard self.vault === vault else { throw SessionError.locked }
        let disabled = TravelModeConfig(isEnabled: false, safeTags: travelMode.safeTags)
        if isDecoySession {
            vault.travelFilter = nil
            travelMode = disabled
            revision += 1
            return
        }
        try travelStore.save(disabled, for: vault.vaultID)
        vault.travelFilter = nil
        travelMode = disabled
        revision += 1
        publishAutoFill(vault)
    }

    /// Disables Travel Mode after biometric verification.
    public func disableTravelModeWithBiometrics(reason: String) async throws {
        if isDecoySession { throw BiometricError.notAvailable }
        let vault = try unlockedVault()
        guard isBiometricUnlockEnabled else { throw BiometricError.notAvailable }
        noteActivity()
        var releasedKey: Data
        do {
            releasedKey = try await biometrics.load(for: vault.vaultID, reason: reason)
        } catch {
            if error == .keyInvalidated {
                try? biometrics.delete(for: vault.vaultID)
                isBiometricUnlockEnabled = false
            }
            throw error
        }
        defer { Self.zeroize(&releasedKey) }
        guard self.vault === vault, !isDecoySession else { throw SessionError.locked }
        var expectedKey = vault.vaultKeyData
        defer { Self.zeroize(&expectedKey) }
        guard DuressPolicy.constantTimeEqual(releasedKey, expectedKey) else {
            throw BiometricError.authenticationFailed
        }
        let disabled = TravelModeConfig(isEnabled: false, safeTags: travelMode.safeTags)
        try travelStore.save(disabled, for: vault.vaultID)
        vault.travelFilter = nil
        travelMode = disabled
        revision += 1
        publishAutoFill(vault)
    }

    // MARK: Duress Policy

    /// Returns the stored duress configuration for the unlocked real vault, or `nil` when locked,
    /// unsupported, unconfigured, or in a decoy session.
    public func loadDuressConfig() -> DuressConfig? {
        guard !isDecoySession, let vault, DuressStore.isSupported else { return nil }
        return try? duressStore.load(for: vault.vaultID)
    }

    /// Configures or updates the Keychain-only duress policy after verifying the current master password.
    public func configureDuress(masterPassword: String,
                                duressPasscode: String,
                                action: DuressAction,
                                decoyItems: [DecoyItem],
                                kdf: KDFParams = .standard()) async throws {
        if isDecoySession { throw VaultError.wrongPasswordOrCorrupted }
        let vault = try unlockedVault()
        guard DuressStore.isSupported else { throw DuressStoreError.missingEntitlement }
        guard !duressPasscode.isEmpty else { throw DuressError.emptyPasscode }
        guard masterPassword.precomposedStringWithCanonicalMapping != duressPasscode.precomposedStringWithCanonicalMapping else {
            throw DuressError.matchesMasterPassword
        }
        noteActivity()
        let wrappedKey = vault.passwordKey.value
        try await Self.verifyPassword(masterPassword, against: wrappedKey)
        guard self.vault === vault, !isDecoySession else { throw SessionError.locked }
        let config = try await Self.configureDuressPolicy(passcode: duressPasscode,
                                                          action: action,
                                                          decoyItems: decoyItems,
                                                          vaultID: vault.vaultID,
                                                          kdf: kdf)
        guard self.vault === vault, !isDecoySession else { throw SessionError.locked }
        try duressStore.save(config)
        isDuressConfigured = true
        revision += 1
    }

    /// Removes the stored duress policy after verifying the current master password.
    public func removeDuress(masterPassword: String) async throws {
        if isDecoySession { throw VaultError.wrongPasswordOrCorrupted }
        let vault = try unlockedVault()
        noteActivity()
        let wrappedKey = vault.passwordKey.value
        try await Self.verifyPassword(masterPassword, against: wrappedKey)
        guard self.vault === vault, !isDecoySession else { throw SessionError.locked }
        try duressStore.delete(for: vault.vaultID)
        isDuressConfigured = false
        revision += 1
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

    /// Merges changes another process (the AutoFill extension) saved, writes the vault and republishes AutoFill
    /// identities. Mutation helpers call this; call it yourself after changing `vault` directly (sync merges,
    /// password change). It does not count as user activity, so merges from other devices never postpone auto-lock.
    public func save() throws {
        let vault = try unlockedVault()
        if isDecoySession {
            revision += 1
            return
        }
        try store.save(vault)
        revision += 1
        publishAutoFill(vault)
    }

    /// Catches up with what another process did to the vault file. Unlocked: merges the changes the AutoFill
    /// extension (or the app) saved, and re-reads Travel Mode state. Otherwise: notices a vault that was created
    /// or removed, and biometric unlock / Travel Mode / duress status changes since this session started.
    public func reloadFromDisk() throws {
        if isDecoySession { return }
        guard case .unlocked(let vault) = state else {
            switch (state, store.exists) {
            case (.noVault, true): state = .locked
            case (.locked, false): state = .noVault
            default: break
            }
            refreshLockedMetadata()
            return
        }
        var changed = false
        if store.exists, !(try vault.absorb(store.load())).isEmpty {
            changed = true
        }
        let loadedTravel = travelStore.load(for: vault.vaultID)
        let nextFilter: TravelModeConfig? = loadedTravel.isEnabled ? loadedTravel : nil
        if vault.travelFilter != nextFilter || travelMode != loadedTravel {
            vault.travelFilter = nextFilter
            travelMode = loadedTravel
            changed = true
        }
        if changed { revision += 1 }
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

    private func didUnlock(_ vault: UnlockedVault, isDecoy: Bool = false) {
        if isDecoy {
            isDecoySession = true
            vault.travelFilter = nil
            travelMode = TravelModeConfig(isEnabled: false)
            isBiometricUnlockEnabled = false
            isDuressConfigured = false
            state = .unlocked(vault)
            revision += 1
            noteActivity()
            scheduleAutoLock()
            return
        }
        isDecoySession = false
        let loadedTravel = travelStore.load(for: vault.vaultID)
        vault.travelFilter = loadedTravel.isEnabled ? loadedTravel : nil
        travelMode = loadedTravel
        isBiometricUnlockEnabled = biometrics.hasKey(for: vault.vaultID)
        isDuressConfigured = duressStore.hasConfig(for: vault.vaultID)
        state = .unlocked(vault)
        revision += 1
        noteActivity()
        scheduleAutoLock()
        publishAutoFill(vault)
    }

    private func handleDuressTrigger(passcode: String, config: DuressConfig) async throws {
        switch config.action {
        case .decoyVault:
            let decoy = try await Self.makeDecoyVault(passcode: passcode, items: config.decoyItems, kdf: config.kdf)
            didUnlock(decoy, isDecoy: true)
        case .fakeError:
            throw VaultError.wrongPasswordOrCorrupted
        case .wipeLocal:
            await wipeLocalVault(vaultID: config.vaultID)
        }
    }

    /// Performs a local-only destructive wipe without emitting CRDT tombstones or syncing to paired devices.
    private func wipeLocalVault(vaultID: UUID) async {
        lock()
        // Delete biometric key BEFORE deleting the vault file so storedVaultID() still resolves if needed.
        try? disableBiometrics()
        try? biometrics.delete(for: vaultID)

        let fm = FileManager.default
        try? fm.removeItem(at: store.vaultURL)
        try? fm.removeItem(at: store.backupsURL)
        try? fm.removeItem(at: store.directory.appending(path: "vault.lock"))
        try? travelStore.remove()
        try? duressStore.delete(for: vaultID)
        try? await AutoFillIdentities.removeAll()

        isDecoySession = false
        isBiometricUnlockEnabled = false
        isDuressConfigured = false
        travelMode = TravelModeConfig(isEnabled: false)
        state = .noVault
        revision += 1
    }

    private func refreshLockedMetadata() {
        if let id = try? storedVaultID() {
            let enabled = biometrics.hasKey(for: id)
            if enabled != isBiometricUnlockEnabled { isBiometricUnlockEnabled = enabled }
            let loadedTravel = travelStore.load(for: id)
            if loadedTravel != travelMode { travelMode = loadedTravel }
            let configured = duressStore.hasConfig(for: id)
            if configured != isDuressConfigured { isDuressConfigured = configured }
        } else {
            if isBiometricUnlockEnabled { isBiometricUnlockEnabled = false }
            let defaultTravel = TravelModeConfig(isEnabled: false)
            if travelMode != defaultTravel { travelMode = defaultTravel }
            if isDuressConfigured { isDuressConfigured = false }
        }
    }

    /// Identity-store updates run in order, so an older snapshot can never overwrite a newer one.
    private func publishAutoFill(_ vault: UnlockedVault) {
        guard publishesAutoFillIdentities, !isDecoySession else { return }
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

    private nonisolated static func verifyPassword(_ password: String, against wrapped: PasswordWrappedKey) async throws {
        _ = try wrapped.unwrap(password: password)
    }

    private nonisolated static func verifyDuress(passcode: String, config: DuressConfig) async -> Bool {
        DuressPolicy.verify(passcode: passcode, against: config)
    }

    private nonisolated static func configureDuressPolicy(passcode: String,
                                                          action: DuressAction,
                                                          decoyItems: [DecoyItem],
                                                          vaultID: UUID,
                                                          kdf: KDFParams) async throws -> DuressConfig {
        try DuressPolicy.configure(passcode: passcode, action: action, decoyItems: decoyItems, vaultID: vaultID, kdf: kdf)
    }

    private nonisolated static func makeDecoyVault(passcode: String,
                                                   items: [DecoyItem],
                                                   kdf: KDFParams) async throws -> sending UnlockedVault {
        try DuressPolicy.makeDecoyVault(passcode: passcode, items: items, kdf: kdf)
    }

    private static func zeroize(_ data: inout Data) {
        data.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) in
            if let base = buf.baseAddress {
                _ = memset_s(base, buf.count, 0, buf.count)
            }
        }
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
