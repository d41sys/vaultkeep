import AppKit
import Observation
import SwiftUI
import VaultKeepUI

@MainActor
@Observable
private final class ImportExportCommands {
    var importRequestCount = 0
    var exportRequestCount = 0

    func requestImport() {
        importRequestCount &+= 1
    }

    func requestExport() {
        exportRequestCount &+= 1
    }
}

@main
struct VaultKeepMacApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var model: AppModel
    @State private var importExport = ImportExportCommands()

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
            MainWindow(model: model, importExport: importExport)
                .vkThemed(model.theme)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(MacWindowSize.initial)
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
                Button("Export…") {
                    model.requestExport()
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

                Divider()

                Button("Import CSV…") {
                    importExport.requestImport()
                }
                .disabled(model.session.vault == nil)

                Button("Export Vault…") {
                    importExport.requestExport()
                }
                .disabled(model.session.vault == nil)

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
    private enum Sheet: Identifiable {
        case importCSV
        case exportVault

        var id: Self { self }
    }

    let model: AppModel
    let importExport: ImportExportCommands
    @State private var activeSheet: Sheet?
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
            .onChange(of: importExport.importRequestCount) {
                if model.session.vault != nil { activeSheet = .importCSV }
            }
            .onChange(of: importExport.exportRequestCount) {
                if model.session.vault != nil { activeSheet = .exportVault }
            }
            .onChange(of: model.session.vault == nil) { _, locked in
                if locked { activeSheet = nil }
            }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .importCSV:
                    CSVImportSheet(model: model)
                        .vkThemed(model.theme)
                case .exportVault:
                    VaultExportSheet(model: model)
                        .vkThemed(model.theme)
                }
            }
    }
}
