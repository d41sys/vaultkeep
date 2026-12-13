import AppKit
import SwiftUI
import VaultKeepUI

@main
struct VaultKeepMacApp: App {
    @State private var model: AppModel

    init() {
        let model = AppModel()
        // Starts sync and the browser socket right away: the menu bar item and Chrome work without a window.
        model.activate()
        _model = State(initialValue: model)
    }

    var body: some Scene {
        WindowGroup("VaultKeep", id: MacWindowID.main) {
            MainWindow(model: model)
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
                Button("Command Palette…") {
                    model.requestCommandPalette()
                }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(model.session.vault == nil)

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

                Button("Copy Password") {
                    model.requestCopyPassword()
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(model.session.vault == nil)

                Button("Copy Username") {
                    model.requestCopyUsername()
                }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(model.session.vault == nil)

                Button("Copy One-Time Code") {
                    model.requestCopyTOTP()
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])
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
    let model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        RootView(model: model)
            .handlesCredentialExchange(model)
            .presentsBrowserRequests(model)
            .frame(minWidth: 860, minHeight: 560)
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { model.activate() }
            }
    }
}
