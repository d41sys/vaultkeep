#if os(iOS)
import SwiftUI
import VaultKeepUI

@main
struct VaultKeepApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
                .vkThemed(model.theme)
                .handlesCredentialExchange(model)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active:
                model.activate()
            case .background:
                // The session locks by itself.
                model.deactivate()
            default:
                break
            }
        }
    }
}
#endif
