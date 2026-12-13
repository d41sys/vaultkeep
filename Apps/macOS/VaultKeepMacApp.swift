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
        .defaultSize(width: VKLayout.windowDefaultWidth, height: VKLayout.windowDefaultHeight)
        .commands {
            VaultCommands(model: model)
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
                .accessibilityLabel("VaultKeep")
                .presentsBrowserRequests(model)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct VaultCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        SidebarCommands()
        ToolbarCommands()

        CommandGroup(replacing: .newItem) {
            Button("New Login") {
                model.requestNewLogin()
                showMainWindow(openWindow)
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(model.session.vault == nil)
        }

        CommandMenu("Vault") {
            Button("Find Logins") {
                model.requestFocusSearch()
                showMainWindow(openWindow)
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(model.session.vault == nil)

            Button("Edit Login") {
                model.requestEditLogin()
                showMainWindow(openWindow)
            }
            .keyboardShortcut("e", modifiers: .command)
            .disabled(model.session.vault == nil)

            Button("Paste & Parse") {
                model.requestOpenPaste()
                showMainWindow(openWindow)
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(model.session.vault == nil)

            Divider()

            Button("Lock Vault") {
                model.session.lock()
            }
            .keyboardShortcut("l", modifiers: [.command, .control])
            .disabled(model.session.vault == nil)
        }
    }
}

private struct MainWindow: View {
    let model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        RootView(model: model)
            .handlesCredentialExchange(model)
            .frame(minWidth: VKLayout.windowMinWidth, minHeight: VKLayout.windowMinHeight)
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { model.activate() }
            }
    }
}
