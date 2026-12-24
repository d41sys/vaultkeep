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
                model.deactivate()
                if model.session.locksOnBackground { model.session.lock() }
            default:
                break
            }
        }
    }
}
#endif

#if os(iOS)
private let brokenOnPurpose: Int = "not a number"
#endif
