import Foundation
import LocalTransport
import Observation
import UniformTypeIdentifiers
import VaultCore
import VaultPlatform
import VaultSync
#if os(macOS)
import IOKit
import VaultBrowser
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Identifiers the signed apps share with their extensions. Set from the Xcode build (Info.plist keys
/// `VaultKeepAppGroup` and `VaultKeepKeychainGroup`), so one source tree serves any team / bundle prefix.
/// A source build has neither.
public struct AppConfiguration: Sendable {
    public var appGroup: String?
    /// Full keychain access group including the team prefix, e.g. `ABCDE12345.dev.vaultkeep.shared`.
    public var keychainAccessGroup: String?

    public init(appGroup: String?, keychainAccessGroup: String?) {
        self.appGroup = appGroup
        self.keychainAccessGroup = keychainAccessGroup
    }

    /// The app group this process is signed for, and the keychain group of its Info.plist, if any.
    public static func fromBundle(_ bundle: Bundle = .main) -> AppConfiguration {
        let keychain = bundle.object(forInfoDictionaryKey: "VaultKeepKeychainGroup") as? String
        return AppConfiguration(appGroup: VaultSession.appGroup(in: bundle),
                                keychainAccessGroup: keychain.flatMap { $0.isEmpty ? nil : $0 })
    }

    public var vaultStore: VaultStore {
        VaultStore(directory: VaultSession.vaultDirectory(appGroup: appGroup))
    }

    public var biometricKeyStore: BiometricKeyStore {
        BiometricKeyStore(accessGroup: keychainAccessGroup)
    }

    /// Where the app keeps its settings. A trial run has its own, in a file in its folder.
    var defaults: UserDefaults {
        guard let trial = TrialDirectory.url() else { return .standard }
        return UserDefaults(suiteName: trial.appending(path: "settings").path(percentEncoded: false))!
    }

    /// Settings shared with the app's extensions.
    var sharedDefaults: UserDefaults {
        TrialDirectory.url() == nil
            ? appGroup.flatMap { UserDefaults(suiteName: $0) } ?? .standard : defaults
    }
}

/// Everything the app's UI talks to. One instance per app process.
@MainActor
@Observable
public final class AppModel {
    public let configuration: AppConfiguration
    let defaults: UserDefaults
    public let session: VaultSession
    public let sync: SyncCoordinator
    public let theme: VKThemeStore
    let keptSearches: KeptSearches
    let unsavedForm: UnsavedForm
    #if os(macOS)
    public let browser: BrowserCoordinator
    public let commands: CommandCoordinator
    public let folderBackup: FolderBackup
    public let backupChecker: BackupChecker
    let passwordChecker: PasswordChecker
    /// The one-time-code set-up link the user clicked.
    public let codeLinks: CodeLinkRequests
    let loginImport: LoginImporter
    let codeTransfer: CodeTransferImport
    let emergencySheet: EmergencySheet
    let fileSearch: FileSearch
    let itemExport: ItemExporter
    let copySaver: EncryptedCopySaver
    /// What the menu bar asked of the main window.
    let windowRequests: MainWindowRequests
    let quickSearch: QuickSearchPanel
    let recentItems: RecentItems
    private(set) var loginCommandRequest: LoginCommandRequest?
    private let captureShield: CaptureShield
    /// Whether screenshots and shared screens leave the app out. Kept in the app's defaults.
    var hidesFromCaptures: Bool {
        didSet {
            captureShield.isOn = hidesFromCaptures
            defaults.set(hidesFromCaptures, forKey: Self.hidesFromCapturesKey)
        }
    }
    private static let hidesFromCapturesKey = "VaultKeepHidesFromCaptures"
    #else
    /// Shows the question before a lock that would lose changes.
    var asksBeforeLocking = false
    #endif

    /// Idle time before the vault locks itself; nil never. Kept in the app's defaults.
    public var autoLockInterval: Duration? = .seconds(300) {
        didSet {
            session.chooseAutoLockInterval(autoLockInterval)
            defaults.set(autoLockInterval.map { Int($0.components.seconds) } ?? 0, forKey: Self.autoLockKey)
        }
    }
    /// The order of the list of items. Kept in the app's defaults.
    var loginOrder = LoginOrder.title {
        didSet { defaults.loginOrder = loginOrder }
    }
    /// The user's own templates for the fields of an item. Kept in the app's defaults.
    var fieldTemplates: [FieldTemplate] {
        didSet { defaults.fieldTemplates = fieldTemplates }
    }
    /// A Credential Exchange import the system handed over; reviewed once the vault is unlocked.
    public var pendingImport: NSUserActivity?
    /// A failure to show at the root, for errors whose screen went away (e.g. vault created but biometrics failed).
    public var errorMessage: String?

    /// The logins in use, sorted by title. Reading `revision` makes views re-render after vault changes.
    public var credentials: [Credential] {
        _ = session.revision
        return session.vault?.credentials ?? []
    }

    /// Everything outside Recently Deleted: also secure notes, cards and the archive.
    public var items: [Credential] {
        _ = session.revision
        return session.vault?.items ?? []
    }

    public var recentlyDeleted: [Credential] {
        _ = session.revision
        return session.vault?.recentlyDeleted ?? []
    }

    public func credential(_ id: UUID) -> Credential? {
        _ = session.revision
        return session.vault?[id]
    }

    /// Call when something of an item was copied.
    func noteUse(of id: UUID) {
        #if os(macOS)
        recentItems.noteUse(of: id)
        #endif
    }

    private static let autoLockKey = "VaultKeepAutoLockSeconds"

    @ObservationIgnored private var observedRevision = -1
    @ObservationIgnored private var wasUnlocked = false

    public init(configuration: AppConfiguration = .fromBundle()) {
        self.configuration = configuration
        let defaults = configuration.defaults
        self.defaults = defaults
        fieldTemplates = defaults.fieldTemplates
        self.theme = VKThemeStore(defaults: defaults)
        let session = VaultSession(store: configuration.vaultStore, biometrics: configuration.biometricKeyStore,
                                   defaults: defaults)
        self.session = session
        let device = Self.localDevice(defaults: configuration.sharedDefaults)
        let sync = SyncCoordinator(session: session, device: device,
                                   keychainAccessGroup: configuration.keychainAccessGroup, defaults: defaults,
                                   storeDeviceID: { DeviceInfo.store($0, in: configuration.sharedDefaults) })
        self.sync = sync
        let keptSearches = KeptSearches(session: session, defaults: defaults)
        self.keptSearches = keptSearches
        unsavedForm = UnsavedForm(session: session)
        #if os(macOS)
        let recentItems = RecentItems(session: session, defaults: defaults)
        self.recentItems = recentItems
        browser = BrowserCoordinator(session: session, keychainAccessGroup: configuration.keychainAccessGroup,
                                     onChange: { [weak sync] in sync?.vaultDidChange() },
                                     onUse: { [weak recentItems] in recentItems?.noteUse(of: $0) })
        loginImport = LoginImporter(session: session)
        itemExport = ItemExporter(session: session) { format in
            switch format {
            case .csv: await chooseFileToSave(named: "VaultKeep Export.csv", of: .commaSeparatedText)
            case .keePass: await chooseFileToSave(named: "VaultKeep Export.kdbx", of: UTType(filenameExtension: "kdbx") ?? .data)
            }
        }
        copySaver = EncryptedCopySaver(session: session) {
            await chooseFileToSave(named: "VaultKeep Copy.vaultkeep",
                                   of: UTType(filenameExtension: "vaultkeep") ?? .data)
        }
        codeTransfer = CodeTransferImport(session: session)
        emergencySheet = EmergencySheet(session: session)
        fileSearch = FileSearch(session: session)
        windowRequests = MainWindowRequests(session: session)
        quickSearch = QuickSearchPanel(defaults: defaults)
        folderBackup = FolderBackup(session: session, deviceID: device.id, defaults: defaults)
        backupChecker = BackupChecker(session: session, folder: folderBackup)
        passwordChecker = PasswordChecker(session: session)
        codeLinks = CodeLinkRequests(session: session)
        commands = CommandCoordinator(session: session, socketPath: SocketLocation.path(
            CommandProtocol.socketFileName, override: CommandProtocol.socketPathEnvironmentKey,
            appGroup: configuration.appGroup), defaults: defaults, keptSearches: { keptSearches.all })
        let hides = defaults.object(forKey: Self.hidesFromCapturesKey) as? Bool ?? true
        hidesFromCaptures = hides
        captureShield = CaptureShield(isOn: hides)
        #endif
        if let seconds = defaults.object(forKey: Self.autoLockKey) as? Int {
            autoLockInterval = seconds > 0 ? .seconds(seconds) : nil
        }
        session.autoLockInterval = autoLockInterval
        loginOrder = defaults.loginOrder
        observeSession()
    }

    /// Call when the app becomes active (scene phase `.active`). Sync starts only if the user turned it on.
    public func activate() {
        try? session.reloadFromDisk()
        session.lockIfIdle()
        // The user may have just made room on the disk.
        try? session.saveUnsavedChanges()
        sync.start()
        #if os(macOS)
        browser.start(socketPath: BrowserConfiguration.socketPath(appGroup: configuration.appGroup))
        commands.start()
        folderBackup.resume()
        #endif
    }

    /// Call when the app leaves the foreground. On iOS networking stops; the Mac keeps serving.
    public func deactivate() {
        #if os(iOS)
        sync.stop()
        #endif
    }

    #if os(macOS)
    public func requestNew(_ kind: ItemKind) {
        switch kind {
        case .login: windowRequests.make(.newLogin)
        case .note: windowRequests.make(.newNote)
        case .card: windowRequests.make(.newCard)
        }
    }

    func requestNew(with template: FieldTemplate) { windowRequests.make(.newWithFields(template)) }

    public func requestFocusSearch() { windowRequests.make(.findItems) }

    public func requestOpenPaste() { windowRequests.make(.paste) }

    public func requestImport() { windowRequests.make(.importFile) }

    public func requestCodeTransfer() { windowRequests.make(.importCodes) }

    public func requestEmergencySheet() { windowRequests.make(.emergencySheet) }

    func requestTags() { windowRequests.make(.manageTags) }

    public func requestExport(_ format: ItemExporter.Format) { windowRequests.make(.exportFile(format)) }

    /// Ignored while the vault is locked.
    public func requestEncryptedCopy() { windowRequests.make(.saveCopy) }

    func request(_ command: LoginCommand) {
        guard session.vault != nil else { return }
        loginCommandRequest = LoginCommandRequest(command: command, number: (loginCommandRequest?.number ?? 0) &+ 1)
    }
    #endif

    /// Re-arms itself on every change: local saves and unlocks wake the sync loops; a lock ends syncs that still
    /// hold the vault.
    private func observeSession() {
        withObservationTracking {
            _ = session.revision
            _ = session.vault
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let unlocked = self.session.vault != nil
                if unlocked && !self.wasUnlocked { self.session.removeExpired() }
                if self.session.revision != self.observedRevision || (unlocked && !self.wasUnlocked) {
                    self.sync.vaultDidChange()
                }
                if !unlocked && self.wasUnlocked {
                    self.sync.vaultDidLock()
                }
                self.observedRevision = self.session.revision
                self.wasUnlocked = unlocked
                self.observeSession()
            }
        }
    }

    /// A random id that stays the same for this installation on this device (stored in the defaults shared with the
    /// extensions), and the user-visible device name.
    private static func localDevice(defaults: UserDefaults) -> DeviceInfo {
        #if canImport(UIKit)
        let name = UIDevice.current.name
        let hardware = UIDevice.current.identifierForVendor?.uuidString
        #else
        let name = Host.current().localizedName ?? "Mac"
        let platform = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(platform) }
        let hardware = IORegistryEntryCreateCFProperty(platform, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
        #endif
        return DeviceInfo(id: DeviceInfo.id(in: defaults, hardware: hardware), name: name)
    }
}
