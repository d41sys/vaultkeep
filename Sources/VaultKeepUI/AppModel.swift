import Foundation
import Observation
import VaultCore
import VaultPlatform
import VaultSync
#if os(macOS)
import VaultBrowser
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Identifiers the signed apps share with their extensions. Set from the Xcode build (Info.plist keys
/// `VaultKeepAppGroup` and `VaultKeepKeychainGroup`), so one source tree serves any team / bundle prefix.
public struct AppConfiguration: Sendable {
    public var appGroup: String
    /// Full keychain access group including the team prefix, e.g. `ABCDE12345.dev.vaultkeep.shared`.
    public var keychainAccessGroup: String?

    public init(appGroup: String, keychainAccessGroup: String?) {
        self.appGroup = appGroup
        self.keychainAccessGroup = keychainAccessGroup
    }

    /// Reads the two Info.plist keys; falls back to `group.dev.vaultkeep` and the default keychain group.
    public static func fromBundle(_ bundle: Bundle = .main) -> AppConfiguration {
        let group = bundle.object(forInfoDictionaryKey: "VaultKeepAppGroup") as? String
        let keychain = bundle.object(forInfoDictionaryKey: "VaultKeepKeychainGroup") as? String
        return AppConfiguration(appGroup: group ?? "group.dev.vaultkeep",
                                keychainAccessGroup: keychain.flatMap { $0.isEmpty ? nil : $0 })
    }

    public var vaultStore: VaultStore {
        VaultStore(directory: VaultSession.vaultDirectory(appGroup: appGroup))
    }

    public var biometricKeyStore: BiometricKeyStore {
        BiometricKeyStore(accessGroup: keychainAccessGroup)
    }

    public var unlockGuardStore: UnlockGuardStore {
        UnlockGuardStore(accessGroup: keychainAccessGroup)
    }
}

/// Everything the app's UI talks to. One instance per app process.
@MainActor
@Observable
public final class AppModel {
    public let configuration: AppConfiguration
    public let session: VaultSession
    public let sync: SyncCoordinator
    public let theme: VKThemeStore
    public let unlockGuard: UnlockGuardStore
    #if os(macOS)
    public let browser: BrowserCoordinator
    /// Command triggers observed by the active macOS main window (so ⌘N, ⌘F, ⇧⌘P work reliably from the menu bar).
    public var newLoginRequestCount = 0
    public var focusSearchRequestCount = 0
    public var openPasteRequestCount = 0
    #endif

    /// Idle time before the vault locks itself; nil never. Kept in the app's defaults.
    public var autoLockInterval: Duration? = .seconds(300) {
        didSet {
            session.autoLockInterval = autoLockInterval
            UserDefaults.standard.set(autoLockInterval.map { Int($0.components.seconds) } ?? 0,
                                      forKey: Self.autoLockKey)
        }
    }
    /// Prevents macOS screen capture and recording of VaultKeep windows. UX preference kept in defaults.
    public var blocksScreenCapture: Bool = true {
        didSet {
            UserDefaults.standard.set(blocksScreenCapture, forKey: Self.blockScreenCaptureKey)
        }
    }
    /// Keychain-backed failed-unlock attempt state and local-wipe threshold (never stored in defaults).
    public private(set) var unlockGuardRecord: UnlockGuardRecord = UnlockGuardRecord()

    public var wipeThreshold: WipeThreshold { unlockGuardRecord.wipeThreshold }
    public var failedUnlockAttempts: Int { unlockGuardRecord.state.failedAttempts }
    public var unlockLockedUntil: Date? { unlockGuardRecord.state.lockedUntil }
    public var remainingAttemptsBeforeWipe: Int? {
        UnlockPolicy.remainingAttemptsBeforeWipe(state: unlockGuardRecord.state, threshold: unlockGuardRecord.wipeThreshold)
    }

    public func remainingUnlockCooldown(at now: Date = Date()) -> TimeInterval {
        UnlockPolicy.remainingCooldown(for: unlockGuardRecord.state, now: now)
    }
    /// A Credential Exchange import the system handed over; reviewed once the vault is unlocked.
    public var pendingImport: NSUserActivity?
    /// A failure to show at the root, for errors whose screen went away (e.g. vault created but biometrics failed).
    public var errorMessage: String?

    /// Live credentials, sorted by title. Reading `revision` makes views re-render after vault changes.
    public var credentials: [Credential] {
        _ = session.revision
        return session.vault?.credentials ?? []
    }

    public func credential(_ id: UUID) -> Credential? {
        _ = session.revision
        return session.vault?[id]
    }

    private static let autoLockKey = "VaultKeepAutoLockSeconds"
    private static let blockScreenCaptureKey = "VaultKeepBlockScreenCapture"

    @ObservationIgnored private var observedRevision = -1
    @ObservationIgnored private var wasUnlocked = false

    public init(configuration: AppConfiguration = .fromBundle()) {
        self.configuration = configuration
        self.theme = VKThemeStore()
        self.unlockGuard = configuration.unlockGuardStore
        let session = VaultSession(store: configuration.vaultStore, biometrics: configuration.biometricKeyStore)
        self.session = session
        let sync = SyncCoordinator(session: session, device: Self.localDevice(appGroup: configuration.appGroup),
                                   keychainAccessGroup: configuration.keychainAccessGroup)
        self.sync = sync
        #if os(macOS)
        browser = BrowserCoordinator(session: session, keychainAccessGroup: configuration.keychainAccessGroup,
                                     onChange: { [weak sync] in sync?.vaultDidChange() })
        #endif
        if let seconds = UserDefaults.standard.object(forKey: Self.autoLockKey) as? Int {
            autoLockInterval = seconds > 0 ? .seconds(seconds) : nil
        }
        if let blockCapture = UserDefaults.standard.object(forKey: Self.blockScreenCaptureKey) as? Bool {
            blocksScreenCapture = blockCapture
        }
        session.autoLockInterval = autoLockInterval
        refreshUnlockGuard()
        observeSession()
    }

    /// Call when the app becomes active (scene phase `.active`).
    public func activate() {
        try? session.reloadFromDisk()
        session.lockIfIdle()
        refreshUnlockGuard()
        sync.start()
        #if os(macOS)
        browser.start(socketPath: BrowserConfiguration.defaultSocketPath(appGroupID: configuration.appGroup))
        #endif
    }

    /// Call when the app leaves the foreground. On iOS networking stops; the Mac keeps serving.
    public func deactivate() {
        #if os(iOS)
        sync.stop()
        #endif
    }

    #if os(macOS)
    public func requestNewLogin() {
        guard session.vault != nil else { return }
        newLoginRequestCount &+= 1
    }

    public func requestFocusSearch() {
        guard session.vault != nil else { return }
        focusSearchRequestCount &+= 1
    }

    public func requestOpenPaste() {
        guard session.vault != nil else { return }
        openPasteRequestCount &+= 1
    }
    #endif

    /// Reloads the unlock guard record from Keychain for the current vault.
    public func refreshUnlockGuard() {
        guard let vaultID = currentVaultID() else {
            unlockGuardRecord = UnlockGuardRecord()
            return
        }
        guard UnlockGuardStore.isSupported else {
            unlockGuardRecord.wipeThreshold = .off
            return
        }
        if let stored = try? unlockGuard.load(for: vaultID) {
            unlockGuardRecord = stored
        }
    }

    /// Updates the local-wipe threshold in Keychain. Requires an unlocked vault and Keychain support.
    public func setWipeThreshold(_ threshold: WipeThreshold) throws {
        guard let vaultID = session.vault?.vaultID else {
            throw VaultSession.SessionError.locked
        }
        guard UnlockGuardStore.isSupported else { return }
        var updated = (try? unlockGuard.load(for: vaultID)) ?? unlockGuardRecord
        updated.wipeThreshold = threshold
        try unlockGuard.save(updated, for: vaultID)
        unlockGuardRecord = updated
    }

    /// Records a failed master-password attempt (`VaultError.wrongPasswordOrCorrupted` only).
    /// Returns `true` if the configured wipe threshold was reached and the local vault was erased.
    @discardableResult
    public func recordFailedPasswordAttempt(now: Date = Date()) async -> Bool {
        let vaultID = currentVaultID()
        let current: UnlockGuardRecord
        if UnlockGuardStore.isSupported, let vaultID {
            current = (try? unlockGuard.load(for: vaultID)) ?? unlockGuardRecord
        } else {
            current = unlockGuardRecord
        }

        let effectiveThreshold: WipeThreshold = UnlockGuardStore.isSupported ? current.wipeThreshold : .off
        let outcome = UnlockPolicy.recordFailure(state: current.state, threshold: effectiveThreshold, now: now)

        if outcome.shouldWipe {
            await UnlockGuardStore.wipeLocalVault(session: session, guardStore: unlockGuard)
            unlockGuardRecord = UnlockGuardRecord()
            errorMessage = "Too many failed password attempts. The local vault copy on this device has been erased."
            return true
        }

        let updated = UnlockGuardRecord(state: outcome.nextState, wipeThreshold: effectiveThreshold)
        if UnlockGuardStore.isSupported, let vaultID {
            try? unlockGuard.save(updated, for: vaultID)
        }
        unlockGuardRecord = updated
        return false
    }

    private func currentVaultID() -> UUID? {
        session.vault?.vaultID ?? (try? UnlockedVault.vaultID(in: session.store.load()))
    }

    private func resetUnlockAttemptsOnSuccess() {
        guard let vaultID = session.vault?.vaultID else { return }
        guard UnlockGuardStore.isSupported else {
            unlockGuardRecord = UnlockGuardRecord(state: .initial, wipeThreshold: .off)
            return
        }
        let existing = (try? unlockGuard.load(for: vaultID)) ?? unlockGuardRecord
        let reset = UnlockPolicy.recordSuccess(record: existing)
        if reset != existing {
            try? unlockGuard.save(reset, for: vaultID)
        }
        unlockGuardRecord = reset
    }

    /// Re-arms itself on every change: local saves and unlocks wake the sync loops; a lock ends syncs that still
    /// hold the vault and declines a browser save nobody can complete any more.
    private func observeSession() {
        withObservationTracking {
            _ = session.revision
            _ = session.vault
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let unlocked = self.session.vault != nil
                if unlocked && !self.wasUnlocked {
                    self.resetUnlockAttemptsOnSuccess()
                }
                if self.session.revision != self.observedRevision || (unlocked && !self.wasUnlocked) {
                    self.sync.vaultDidChange()
                }
                if !unlocked && self.wasUnlocked {
                    self.sync.vaultDidLock()
                    #if os(macOS)
                    self.browser.answerSave(.decline)
                    #endif
                }
                self.observedRevision = self.session.revision
                self.wasUnlocked = unlocked
                self.observeSession()
            }
        }
    }

    /// A stable random id per installation (stored in the App Group defaults) and the user-visible device name.
    private static func localDevice(appGroup: String) -> DeviceInfo {
        let defaults = UserDefaults(suiteName: appGroup) ?? .standard
        let key = "VaultKeepDeviceID"
        let id = defaults.string(forKey: key).flatMap(UUID.init(uuidString:)) ?? {
            let id = UUID()
            defaults.set(id.uuidString, forKey: key)
            return id
        }()
        #if canImport(UIKit)
        let name = UIDevice.current.name
        #else
        let name = Host.current().localizedName ?? "Mac"
        #endif
        return DeviceInfo(id: id, name: name)
    }
}
