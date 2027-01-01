import AppKit
import SwiftUI
import VaultKeepUI

@main
struct VaultKeepMacApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var model: AppModel

    init() {
        // The system keeps the title bar of a window it reopens in full screen pinned over the header. Without its
        // saved state the app opens as a normal window; `restorationBehavior(.disabled)` would open none.
        // With a mouse attached, the system gives every scroll bar a strip of its own, which pushes the pages off
        // center. Registered, not set: a user who chose to always show scroll bars still gets them.
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true,
                                                  "AppleShowScrollBars": "WhenScrolling"])
        // A tab would be a second main window.
        NSWindow.allowsAutomaticWindowTabbing = false
        let model = AppModel()
        // Starts the browser socket, and sync if it is on, right away: Chrome and the menu bar item work without a
        // window.
        model.activate()
        model.browser.checkRegistration()
        _model = State(initialValue: model)
        appDelegate.model = model
    }

    var body: some Scene {
        WindowGroup("VaultKeep", id: MacWindowID.main) {
            MainWindow(model: model)
                .vkThemed(model.theme)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(MacWindowSize.initial)
        .defaultLaunchBehavior(appDelegate.isOpenedAtLogin ? .suppressed : .automatic)
        .commands {
            // The app never looks for a new version itself: this only hands the page to the browser. Not "/latest",
            // which leaves out pre-releases.
            CommandGroup(after: .appInfo) {
                Link("VaultKeep Releases on GitHub", destination: URL(string: "https://github.com/d41sys/vaultkeep/releases")!)
            }

            // None of these is disabled while the vault is locked: SwiftUI does not refresh a closed menu, so the
            // shortcut would stay blocked after unlocking. The model ignores them until then.
            CommandGroup(replacing: .newItem) {
                NewItemButtons(model: model, bindsShortcuts: true)
            }

            // In place of the system's item, which only says that there is no help.
            CommandGroup(replacing: .help) {
                Link("VaultKeep Help", destination: URL(string: "https://github.com/d41sys/vaultkeep#readme")!)
                    .keyboardShortcut("?", modifiers: .command)
            }

            CommandGroup(replacing: .importExport) {
                Button("Import…") {
                    model.requestImport()
                }
                Button("Scan Code on Screen…") {
                    model.scanCodeOnScreen()
                }
                Button("Codes from Google Authenticator…") {
                    model.requestCodeTransfer()
                }
                Button("Export as CSV…") {
                    model.requestExport(.csv)
                }
                Button("Export to KeePass…") {
                    model.requestExport(.keePass)
                }
                Button("Emergency Sheet…") {
                    model.requestEmergencySheet()
                }
                Button("Save an Encrypted Copy…") {
                    model.requestEncryptedCopy()
                }
            }

            LoginOrderCommands(model: model)

            CommandMenu("Vault") {
                Button("Find Items") {
                    model.requestFocusSearch()
                }
                .keyboardShortcut("f", modifiers: .command)

                Button("Paste & Parse") {
                    model.requestOpenPaste()
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])

                PasswordGeneratorButton()

                Divider()

                Button("Lock Vault") {
                    model.lockVault()
                }
                .keyboardShortcut("l", modifiers: [.command, .control])
                // Works without a `vault` too: while one is being unlocked or created there is none yet, and the user
                // must be able to lock it then.
            }

            LoginCommands(model: model)
        }

        Window("Browser Request", id: MacWindowID.browserRequest) {
            BrowserRequestView(model: model)
                .vkThemed(model.theme)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        // Opens only when a browser asks: without a request it closes itself, so its menu item would do nothing.
        .commandsRemoved()

        Window("One-Time Code Setup", id: MacWindowID.codeLink) {
            CodeLinkView(model: model)
                .vkThemed(model.theme)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        // Opened by `presentsCodeLinks` alone, which knows whether the link is still wanted.
        .handlesExternalEvents(matching: [])

        Window("Password Generator", id: MacWindowID.passwordGenerator) {
            PasswordGeneratorWindow(model: model)
                .vkThemed(model.theme)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        // Opened from the Vault menu and the menu bar.
        .commandsRemoved()

        Window("Terminal Access", id: MacWindowID.commandApproval) {
            CommandApprovalView(model: model)
                .vkThemed(model.theme)
        }
        .windowResizability(.contentSize)
        // Above the terminal that is waiting: the app may not be let to the front.
        .windowLevel(.floating)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Settings {
            SettingsView(model: model)
                .vkThemed(model.theme)
        }
        .windowResizability(.contentSize)

        MenuBarExtra {
            QuickSearchView(model: model)
                .vkThemed(model.theme)
        } label: {
            // The label is always alive, so it also opens browser prompts while no window is open.
            Image(systemName: model.hasSaveNotice ? "exclamationmark.shield"
                              : model.session.vault == nil ? "lock.shield" : "lock.open")
                .presentsBrowserRequests(model)
                .presentsCommandApprovals(model)
                .presentsCodeLinks(model)
                .presentsFailedBrowserSaves(model)
                .presentsMainWindowRequests(model)
                .presentsQuickSearch(model)
                .accessibilityLabel(!model.hasSaveNotice
                                    ? (model.session.vault == nil ? "VaultKeep, locked" : "VaultKeep, unlocked")
                                    : model.session.failedSave == nil && model.session.lostChanges == nil
                                        ? "VaultKeep, vault file was damaged" : "VaultKeep, changes not saved")
        }
        .menuBarExtraStyle(.window)
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?
    /// Then only the menu bar icon appears.
    private(set) var isOpenedAtLogin = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        isOpenedAtLogin = LoginItem.isOpeningAtLogin
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { model?.codeLinks.receive(url) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        guard model.confirmQuit() else { return .terminateCancel }
        guard model.folderBackup.hasWorkBeforeQuit else { return .terminateNow }
        Task {
            await model.folderBackup.finishBeforeQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

private struct MainWindow: View {
    let model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        RootView(model: model)
            .handlesCredentialExchange(model)
            .presentsBrowserRequests(model)
            .presentsCommandApprovals(model)
            // What the system hands over goes to this window; it does not open another.
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
            .frame(minWidth: MacWindowSize.minimum.width, minHeight: MacWindowSize.minimum.height)
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { model.activate() }
            }
    }
}
