import AppKit
import Testing
@testable import VaultPlatform

/// Copies go to a pasteboard of the test's own, so the tests never touch what the developer has copied.
@MainActor
@Suite final class ClipboardTests {
    let folder = TemporaryVaultFolder()
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("VaultPlatformTests-\(UUID().uuidString)"))

    isolated deinit { pasteboard.releaseGlobally() }

    private var copied: String? { pasteboard.string(forType: .string) }

    private func copyInAnotherApp(_ string: String) {
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }

    private func session() -> VaultSession {
        folder.session(clipboard: ClipboardService(pasteboard: pasteboard), observesSystemEvents: true)
    }

    private func quit() {
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
    }

    // MARK: Copying

    @Test func aCopiedSecretIsMarkedForClipboardManagers() {
        ClipboardService(pasteboard: pasteboard).copy("secret")

        #expect(copied == "secret")
        // The names clipboard managers look for, from nspasteboard.org.
        let types = pasteboard.types?.map(\.rawValue) ?? []
        #expect(types.contains("org.nspasteboard.ConcealedType"))
        #expect(types.contains("org.nspasteboard.TransientType"))
    }

    @Test func aSecretCopiedForTheBrowserIsProtectedTheSameWay() {
        let session = session()
        let browser = BrowserCoordinator(session: session, keychainAccessGroup: nil, onChange: {})

        #expect(browser.copy("secret"))
        #expect(copied == "secret")
        #expect(pasteboard.types?.map(\.rawValue).contains("org.nspasteboard.ConcealedType") == true)

        session.lock()
        #expect(copied == nil)
    }

    // MARK: Locking and quitting

    @Test func leavingTheAppLocksAndKeepsWhatWasCopiedToPasteIt() async throws {
        try folder.saveExampleVault()
        // Deaf to the system: the quit another test stages would lock this one while it unlocks.
        let session = folder.session(clipboard: ClipboardService(pasteboard: pasteboard))
        try await session.unlock(password: TemporaryVaultFolder.password)
        session.clipboard.copy("secret")

        session.lockInBackground()

        #expect(session.vault == nil)
        #expect(copied == "secret")
        session.lock()
        #expect(copied == nil)
    }

    @Test func lockingClearsACopiedSecret() {
        let session = session()
        session.clipboard.copy("secret")

        session.lock()

        #expect(copied == nil)
    }

    @Test func quittingClearsACopiedSecret() {
        let session = session()
        session.clipboard.copy("secret")

        quit()

        #expect(copied == nil)
    }

    @Test func quittingLeavesWhatTheUserCopiedLater() {
        let session = session()
        session.clipboard.copy("secret")
        copyInAnotherApp("shopping list")

        quit()

        #expect(copied == "shopping list")
    }

    // MARK: Timed clearing

    @Test func aCopiedSecretIsClearedAfterAWhile() async throws {
        let clipboard = ClipboardService(clearAfter: .milliseconds(50), pasteboard: pasteboard)
        clipboard.copy("secret")
        #expect(copied == "secret")

        // Counted in turns, not against a deadline: the clearing runs on the main actor, and when other tests keep
        // it busy for seconds, a deadline can pass before the clearing has had a turn.
        var turns = 1_000
        while copied != nil, turns > 0 {
            try await Task.sleep(for: .milliseconds(10))
            turns -= 1
        }

        #expect(copied == nil)
    }

    @Test func timedClearingLeavesWhatTheUserCopiedLater() async throws {
        let clipboard = ClipboardService(clearAfter: .milliseconds(50), pasteboard: pasteboard)
        clipboard.copy("secret")
        copyInAnotherApp("shopping list")

        try await Task.sleep(for: .milliseconds(300))

        #expect(copied == "shopping list")
    }

    @Test func aNewCopyRestartsTheClearing() async throws {
        let clipboard = ClipboardService(clearAfter: .milliseconds(50), pasteboard: pasteboard)
        clipboard.copy("first")
        clipboard.clearAfter = .seconds(60)
        clipboard.copy("second")

        try await Task.sleep(for: .milliseconds(300))

        #expect(copied == "second")
    }
}
