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
    @State private var model: AppModel
    @State private var importExport = ImportExportCommands()

    init() {
        let model = AppModel()
        // Starts sync and the browser socket right away: the menu bar item and Chrome work without a window.
        model.activate()
        _model = State(initialValue: model)
    }

    var body: some Scene {
        WindowGroup("VaultKeep", id: MacWindowID.main) {
            MainWindow(model: model, importExport: importExport)
                .vkThemed(model.theme)
        }
        .defaultSize(width: 1060, height: 680)
        .commands {
            SidebarCommands()
            ToolbarCommands()

            CommandGroup(replacing: .newItem) {
                Button("New Login") {
                    model.requestNewLogin()
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(model.session.vault == nil)
            }

            CommandMenu("Vault") {
                Button("Find Logins") {
                    model.requestFocusSearch()
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(model.session.vault == nil)

                Button("Paste & Parse") {
                    model.requestOpenPaste()
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(model.session.vault == nil)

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
                    model.session.lock()
                }
                .keyboardShortcut("l", modifiers: [.command, .control])
                .disabled(model.session.vault == nil)
            }
        }

        Window("Browser Request", id: MacWindowID.browserRequest) {
            BrowserRequestView(model: model)
                .vkThemed(model.theme)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)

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
            Image(systemName: model.session.vault == nil ? "lock.shield" : "lock.open")
                .presentsBrowserRequests(model)
        }
        .menuBarExtraStyle(.window)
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
            .frame(minWidth: 860, minHeight: 560)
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
