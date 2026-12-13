#if os(iOS)
import AppIntents
import SwiftUI
import VaultKeepUI

struct VaultKeepiOSIntentsPackage: AppIntentsPackage {
    static var includedPackages: [any AppIntentsPackage.Type] { [VaultKeepIntentsPackage.self] }
}

@main
struct VaultKeepApp: App {
    @State private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let model = AppModel()
        AppIntentBridge.shared.register(model: model)
        _model = State(initialValue: model)
    }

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
