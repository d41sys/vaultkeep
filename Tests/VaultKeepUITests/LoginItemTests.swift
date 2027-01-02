#if os(macOS)
import ServiceManagement
import Testing
@testable import VaultKeepUI

@MainActor
@Suite struct LoginItemTests {
    /// The system's list. `isBlocked`: the user turned the app off in System Settings.
    @MainActor private final class List {
        var status = SMAppService.Status.notFound
        var isBlocked = false
        var isPlaceTemporary = false

        var service: LoginItem.Service {
            LoginItem.Service(status: { self.status }, register: {
                self.status = self.isBlocked ? .requiresApproval : .enabled
                if self.isBlocked { throw CocoaError(.featureUnsupported) }
            }, unregister: { self.status = .notRegistered }, checkPlace: {
                if self.isPlaceTemporary { throw CocoaError(.fileNoSuchFile) }
            })
        }
    }

    @Test func theSwitchSaysWhatTheSystemSays() throws {
        let list = List(), item = LoginItem(service: list.service)
        item.refresh()
        #expect(!item.isOn && !item.needsApproval)
        try item.set(true)
        #expect(item.isOn)
        // Turned off in System Settings.
        list.status = .requiresApproval
        list.isBlocked = true
        item.refresh()
        #expect(!item.isOn && item.needsApproval)
        try item.set(true)
        #expect(!item.isOn && item.needsApproval)
        try item.set(false)
        #expect(!item.isOn && !item.needsApproval)
    }

    @Test func anAppThatWillNotStayIsNotAdded() {
        let list = List(), item = LoginItem(service: list.service)
        list.isPlaceTemporary = true
        #expect(throws: LoginItem.Problem.temporaryPlace) { try item.set(true) }
        #expect(list.status == .notFound && !item.isOn)
    }
}
#endif
