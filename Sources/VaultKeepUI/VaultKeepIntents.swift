import AppIntents
import Foundation
import VaultCore
import VaultPlatform

/// Exposes VaultKeep's privacy-first system shortcuts to host macOS and iOS app bundles.
/// Intents never index vault items or reveal secrets in spoken or visual confirmation dialogs.
public struct VaultKeepIntentsPackage: AppIntentsPackage {}

/// Bridges App Intents to the live app session and retains a fallback clipboard service so
/// auto-clear timers survive when an intent runs without an active model.
@MainActor
public final class AppIntentBridge {
    public static let shared = AppIntentBridge()

    private weak var model: AppModel?
    #if os(macOS)
    private var openMainWindow: (() -> Void)?
    #endif
    private let fallbackClipboard = ClipboardService(clearAfter: .seconds(30))

    private init() {}

    public func register(model: AppModel) {
        self.model = model
    }

    #if os(macOS)
    public func register(openMainWindow: @escaping @MainActor () -> Void) {
        self.openMainWindow = openMainWindow
    }
    #endif

    public func copyGeneratedSecret(_ secret: String) {
        (model?.session.clipboard ?? fallbackClipboard).copy(secret)
    }

    func lockVault() {
        model?.session.lock()
    }

    #if os(macOS)
    func openMainWindowAndFocusSearch() async {
        openMainWindow?()
        try? await Task.sleep(for: .milliseconds(150))
        model?.requestFocusSearch()
    }
    #endif

    func vaultLockStatus() -> VaultLockStatus {
        if let state = model?.session.state {
            switch state {
            case .unlocked: return .unlocked
            case .locked: return .locked
            case .noVault: return .noVault
            }
        }
        return AppConfiguration.fromBundle().vaultStore.exists ? .locked : .noVault
    }
}

enum VaultLockStatus: Sendable {
    case unlocked
    case locked
    case noVault

    var label: String {
        switch self {
        case .unlocked: "Unlocked"
        case .locked: "Locked"
        case .noVault: "No vault"
        }
    }

    var dialog: IntentDialog {
        switch self {
        case .unlocked: "VaultKeep is unlocked."
        case .locked: "VaultKeep is locked."
        case .noVault: "No vault is set up in VaultKeep."
        }
    }
}

public enum GeneratedPasswordStyle: String, AppEnum, Sendable {
    case characters
    case passphrase

    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Password Style")
    public static let caseDisplayRepresentations: [GeneratedPasswordStyle: DisplayRepresentation] = [
        .characters: DisplayRepresentation(title: "Random Characters"),
        .passphrase: DisplayRepresentation(title: "Passphrase"),
    ]

    public var intentStyle: IntentPasswordStyle {
        switch self {
        case .characters: .characters
        case .passphrase: .passphrase
        }
    }
}

public struct GenerateStrongPasswordIntent: AppIntent {
    public static let title: LocalizedStringResource = "Generate Strong Password"
    public static let description = IntentDescription(
        "Generates a strong random password or passphrase locally without unlocking your vault."
    )
    public static let openAppWhenRun: Bool = false

    @Parameter(title: "Style", default: .characters)
    public var style: GeneratedPasswordStyle

    @Parameter(title: "Length", default: 20, inclusiveRange: (8, 128))
    public var length: Int

    @Parameter(title: "Word Count", default: 5, inclusiveRange: (3, 12))
    public var wordCount: Int

    @Parameter(title: "Copy to Clipboard", default: true)
    public var copyToClipboard: Bool

    public static var parameterSummary: some ParameterSummary {
        When(\Self.$style, .equalTo, .characters) {
            Summary("Generate a \(\.$length)-character password") {
                \.$style
                \.$copyToClipboard
            }
        } otherwise: {
            Summary("Generate a \(\.$wordCount)-word passphrase") {
                \.$style
                \.$copyToClipboard
            }
        }
    }

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult & ReturnsValue<String?> & ProvidesDialog {
        let request = IntentPasswordRequest(
            style: style.intentStyle,
            length: length,
            wordCount: wordCount
        )
        let generated = try request.generate()
        if copyToClipboard {
            AppIntentBridge.shared.copyGeneratedSecret(generated)
            let dialog: IntentDialog = style == .passphrase
                ? "Strong passphrase copied to clipboard."
                : "Strong password copied to clipboard."
            return .result(value: nil, dialog: dialog)
        } else {
            let dialog: IntentDialog = style == .passphrase
                ? "Generated a strong passphrase."
                : "Generated a strong password."
            return .result(value: generated, dialog: dialog)
        }
    }
}

public struct LockVaultIntent: AppIntent {
    public static let title: LocalizedStringResource = "Lock VaultKeep"
    public static let description = IntentDescription(
        "Immediately locks your VaultKeep vault and clears any copied secret from the clipboard."
    )
    public static let openAppWhenRun: Bool = false

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult & ProvidesDialog {
        AppIntentBridge.shared.lockVault()
        return .result(dialog: "VaultKeep locked.")
    }
}

public struct OpenVaultSearchIntent: AppIntent {
    public static let title: LocalizedStringResource = "Search VaultKeep"
    public static let description = IntentDescription(
        "Opens VaultKeep and focuses search if your vault is already unlocked."
    )
    public static let openAppWhenRun: Bool = true

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        #if os(macOS)
        await AppIntentBridge.shared.openMainWindowAndFocusSearch()
        #endif
        return .result()
    }
}

public struct CheckVaultLockStatusIntent: AppIntent {
    public static let title: LocalizedStringResource = "Check VaultKeep Lock Status"
    public static let description = IntentDescription(
        "Reports whether VaultKeep is unlocked, locked, or has no vault set up."
    )
    public static let openAppWhenRun: Bool = false

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let status = AppIntentBridge.shared.vaultLockStatus()
        return .result(value: status.label, dialog: status.dialog)
    }
}

public struct VaultKeepShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: GenerateStrongPasswordIntent(),
            phrases: [
                "Generate a strong password with \(.applicationName)",
                "Generate a password in \(.applicationName)",
                "Create a strong password with \(.applicationName)",
            ],
            shortTitle: "Generate Password",
            systemImageName: "key.fill"
        )
        AppShortcut(
            intent: LockVaultIntent(),
            phrases: [
                "Lock \(.applicationName)",
                "Lock my vault in \(.applicationName)",
            ],
            shortTitle: "Lock VaultKeep",
            systemImageName: "lock.fill"
        )
        AppShortcut(
            intent: OpenVaultSearchIntent(),
            phrases: [
                "Search \(.applicationName)",
                "Find a login in \(.applicationName)",
            ],
            shortTitle: "Search VaultKeep",
            systemImageName: "magnifyingglass"
        )
    }
}
