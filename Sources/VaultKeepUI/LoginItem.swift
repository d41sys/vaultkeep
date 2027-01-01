#if os(macOS)
import AppKit
import Carbon
import Observation
import ServiceManagement
import SwiftUI
import VaultBrowser

/// Whether macOS opens the app at login. The system keeps this, and the user can change it in System Settings too, so it
/// is asked each time and never stored.
@MainActor
@Observable
public final class LoginItem {
    /// The system's list, or a made-up one in a test.
    struct Service {
        var status: @MainActor () -> SMAppService.Status
        var register: @MainActor () throws -> Void
        var unregister: @MainActor () throws -> Void
        /// Throws if the app is not somewhere it will stay.
        var checkPlace: @MainActor () throws -> Void

        static var system: Service {
            Service(status: { SMAppService.mainApp.status }, register: { try SMAppService.mainApp.register() },
                    unregister: { try SMAppService.mainApp.unregister() },
                    checkPlace: { try NativeHostManifest.checkLasting(Bundle.main.bundleURL) })
        }
    }

    enum Problem: Error, Equatable {
        case temporaryPlace
    }

    private(set) var isOn = false
    /// The user has turned it off in System Settings, and only there it can be turned on again.
    private(set) var needsApproval = false
    @ObservationIgnored private let service: Service

    init(service: Service = .system) { self.service = service }

    func refresh() {
        let status = service.status()
        isOn = status == .enabled
        needsApproval = status == .requiresApproval
    }

    func set(_ on: Bool) throws {
        defer { refresh() }
        guard on else { return try service.unregister() }
        do { try service.checkPlace() } catch { throw Problem.temporaryPlace }
        do {
            try service.register()
        } catch {
            // In the list now, and waiting for the user: the section says so.
            guard service.status() == .requiresApproval else { throw error }
        }
    }

    /// Whether the system is opening the app right now because the user logged in. Only true until the app has
    /// finished launching.
    public static var isOpeningAtLogin: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent, event.eventID == AEEventID(kAEOpenApplication) else { return false }
        return event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }
}

struct LoginItemSection: View {
    let item: LoginItem
    @Binding var errorMessage: String?

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { item.isOn }, set: turn)) {
                Text("Open at login")
                Text("Only the menu bar icon appears, and the vault stays locked until you unlock it.")
            }
            if item.needsApproval {
                LabeledContent("VaultKeep is turned off in System Settings, under Login Items.") {
                    Button("Open Login Items…", action: SMAppService.openSystemSettingsLoginItems)
                }
            }
        }
        .onAppear(perform: item.refresh)
        // Back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in item.refresh() }
    }

    private func turn(_ on: Bool) {
        do {
            try item.set(on)
        } catch LoginItem.Problem.temporaryPlace {
            errorMessage = "VaultKeep is running from a temporary or read-only location, so macOS would lose it. Move VaultKeep to the Applications folder, open it from there and try again."
        } catch {
            errorMessage = ErrorText.message(for: error)
        }
    }
}
#endif
