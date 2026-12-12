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
        }
        .defaultSize(width: 980, height: 660)
        .commands {
            CommandMenu("Vault") {
                Button("Lock Vault") { model.session.lock() }
                    .keyboardShortcut("l", modifiers: [.command, .control])
                    .disabled(model.session.vault == nil)
            }
        }

        Window("Browser Request", id: MacWindowID.browserRequest) {
            BrowserRequestView(model: model)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)

        Settings {
            SettingsView(model: model)
                .frame(width: 560, height: 620)
        }

        MenuBarExtra {
            QuickSearchView(model: model)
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
            .frame(minWidth: 820, minHeight: 540)
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { model.activate() }
            }
    }
}
