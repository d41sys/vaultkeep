#if os(macOS)
import AppKit
import Testing
@testable import VaultCore
@testable import VaultKeepUI
@testable import VaultPlatform

/// What becomes of an open editor when the vault locks.
@MainActor
@Suite final class UnsavedFormTests {
    private static let password = "correct horse"
    private let folder = FileManager.default.temporaryDirectory
        .appending(path: "UnsavedFormTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    private let pasteboard = NSPasteboard(name: NSPasteboard.Name("UnsavedFormTests-\(UUID().uuidString)"))
    private let defaultsName = "UnsavedFormTests-\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let session: VaultSession
    private let form: UnsavedForm

    init() async throws {
        defaults = try #require(UserDefaults(suiteName: defaultsName))
        session = VaultSession(store: VaultStore(directory: folder), biometrics: NoBiometricKeys(),
                               clipboard: ClipboardService(pasteboard: pasteboard), defaults: defaults,
                               publishesAutoFillIdentities: false, observesSystemEvents: false)
        form = UnsavedForm(session: session)
        try await session.createVault(password: Self.password, enableBiometrics: false,
                                      kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16)))
    }

    isolated deinit {
        try? FileManager.default.removeItem(at: folder)
        defaults.removePersistentDomain(forName: defaultsName)
        pasteboard.releaseGlobally()
    }

    private func typed(in item: UUID? = nil) -> UnsavedForm.Contents {
        var draft = CredentialDraft(title: "Shop", username: "ada", password: "new one")
        draft.customFields = [CustomField(name: "PIN", value: "1", isSecret: true)]
        return .init(itemID: item, original: CredentialDraft(title: "Shop"), draft: draft, newTag: "wor")
    }

    @Test func whatWasTypedComesBackOnceAfterTheUnlock() async throws {
        let item = try session.add(CredentialDraft(title: "Shop")).id, contents = typed(in: item)
        form.contents = contents

        session.lock()

        #expect(form.contents == nil && form.isHolding)
        #expect(form.takeBack() == nil)
        try await session.unlock(password: Self.password)
        #expect(form.takeBack() == contents)
        #expect(form.takeBack() == nil && !form.isHolding)
    }

    @Test func aLockTheUserAskedForKeepsItToo() async throws {
        form.contents = typed()
        try session.lockAfterSaving()
        try await session.unlock(password: Self.password)
        #expect(form.takeBack() == typed())
    }

    @Test func aFormWithNothingNewIsNotOpenedAgain() async throws {
        session.lock()
        try await session.unlock(password: Self.password)
        #expect(form.takeBack() == nil)
    }

    @Test func whatWasTypedIntoAnItemThatIsGoneIsANewOne() async throws {
        form.contents = typed(in: UUID())
        session.lock()
        try await session.unlock(password: Self.password)
        #expect(form.takeBack() == typed())
    }
}

/// Stands in for the Keychain of a user without Touch ID.
private struct NoBiometricKeys: BiometricKeyStoring {
    func store(_ key: Data, for vaultID: UUID) {}
    func hasKey(for vaultID: UUID) -> Bool { false }
    func delete(for vaultID: UUID) {}
    func load(for vaultID: UUID, reason: String) async throws(BiometricError) -> Data { throw .keyInvalidated }
}
#endif
