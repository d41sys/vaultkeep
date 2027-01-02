#if os(macOS)
import AppKit
import Testing
@testable import VaultCore
@testable import VaultKeepUI
import VaultPlatform

/// What the actions in the Shortcuts app do and say. Each test has a vault, settings and a clipboard of its own, and no
/// window.
@MainActor
@Suite final class ShortcutActionsTests {
    /// The four actions, run with values they accept.
    enum Action: CaseIterable {
        case lock, generate, openQuickSearch, showItem

        static let needingTheVault: [Action] = [.generate, .openQuickSearch, .showItem]

        @MainActor func run(_ actions: ShortcutActions) throws(ShortcutActions.Problem) {
            switch self {
            case .lock: _ = try actions.lock()
            case .generate: _ = try actions.generate(.characters(20))
            case .openQuickSearch: try actions.openQuickSearch()
            case .showItem: try actions.showItem("example")
            }
        }
    }

    private static let password = "correct horse"

    private let folder = FileManager.default.temporaryDirectory
        .appending(path: "ShortcutActionsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    private let pasteboard = NSPasteboard(name: NSPasteboard.Name("ShortcutActionsTests-\(UUID().uuidString)"))
    private let defaultsName = "ShortcutActionsTests-\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let store: VaultStore
    private let session: VaultSession
    private let windowRequests: MainWindowRequests
    private let quickSearch: QuickSearchPanel
    private let actions: ShortcutActions

    init() throws {
        defaults = try #require(UserDefaults(suiteName: defaultsName))
        store = VaultStore(directory: folder)
        session = VaultSession(store: store, biometrics: NoBiometricKeys(),
                               clipboard: ClipboardService(pasteboard: pasteboard), defaults: defaults,
                               publishesAutoFillIdentities: false, observesSystemEvents: false)
        windowRequests = MainWindowRequests(session: session)
        quickSearch = QuickSearchPanel(defaults: defaults) { _ in }
        actions = ShortcutActions(session: session, defaults: defaults, windowRequests: windowRequests, quickSearch: quickSearch)
    }

    isolated deinit {
        try? setWritable(true)
        try? FileManager.default.removeItem(at: folder)
        defaults.removePersistentDomain(forName: defaultsName)
        pasteboard.releaseGlobally()
    }

    private var copied: String? { pasteboard.string(forType: .string) }

    private var isLocked: Bool { if case .locked = session.state { true } else { false } }

    private func setWritable(_ writable: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500],
                                              ofItemAtPath: folder.path(percentEncoded: false))
    }

    private func createVault() async throws {
        let kdf = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16))
        try await session.createVault(password: Self.password, enableBiometrics: false, kdf: kdf)
    }

    private func onDisk() throws -> UnlockedVault { try UnlockedVault.open(store.load(), password: Self.password) }

    // MARK: Lock

    @Test func lockingFirstSavesWhatIsNotOnDisk() async throws {
        try await createVault()
        try setWritable(false)
        try session.add(CredentialDraft(title: "Not on disk"))
        try setWritable(true)
        #expect(session.failedSave != nil)

        let said = try actions.lock()

        #expect(said == "VaultKeep is locked.")
        #expect(isLocked && session.lostChanges == nil)
        #expect(try onDisk().credentials.map(\.title.value) == ["Not on disk"])
        // It needs no window and opens none.
        #expect(!windowRequests.takeWindow())
    }

    @Test func aLockThatWouldLoseChangesIsRefusedAndOpensTheWindow() async throws {
        try await createVault()
        try setWritable(false)
        try session.add(CredentialDraft(title: "Not on disk"))

        #expect(throws: ShortcutActions.Problem.notSaved) { try actions.lock() }

        #expect(session.vault?.credentials.map(\.title.value) == ["Not on disk"])
        #expect(windowRequests.takeWindow())
    }

    @Test func aLockedVaultIsNoProblemForLocking() async throws {
        try await createVault()
        session.lock()

        #expect(throws: Never.self) { try actions.lock() }

        #expect(isLocked && !windowRequests.takeWindow())
    }

    // MARK: Generate a Password

    @Test(arguments: [ShortcutActions.NewPassword.characters(8), .characters(64), .words(3), .words(12), .digits(4), .digits(12)])
    func aNewPasswordIsCopiedAndListedButNotSaid(_ password: ShortcutActions.NewPassword) async throws {
        try await createVault()

        let said = try actions.generate(password)

        let copied = try #require(copied)
        switch password {
        case .characters(let count): #expect(copied.count == count)
        case .words(let count): #expect(copied.split(separator: "-").count >= count)
        case .digits(let count): #expect(copied.count == count && copied.allSatisfy(\.isNumber))
        }
        #expect(!said.contains(copied))
        #expect(try onDisk().generatedPasswords.map(\.password) == [copied])
        // As every secret the app copies: marked for clipboard managers, and gone with the lock.
        #expect(pasteboard.types?.map(\.rawValue).contains("org.nspasteboard.ConcealedType") == true)
        session.lock()
        #expect(self.copied == nil)
    }

    @Test func aPasswordThatCannotBeListedIsSaidToBe() async throws {
        try await createVault()
        try setWritable(false)

        let said = try actions.generate(.characters(20))

        let copied = try #require(copied)
        #expect(said.contains("could not be listed") && !said.contains(copied))
        #expect(session.vault?.generatedPasswords.isEmpty == true)
    }

    @Test(arguments: [(ShortcutActions.NewPassword.characters(7), "8 to 64"), (.characters(65), "8 to 64"), (.words(2), "3 to 12"),
                      (.words(13), "3 to 12"), (.digits(3), "4 to 12"), (.digits(13), "4 to 12")])
    func theLimitsAreThoseOfTheGenerator(_ password: ShortcutActions.NewPassword, limits: String) async throws {
        try await createVault()

        #expect(throws: ShortcutActions.Problem.wrongLength(password)) { try actions.generate(password) }

        #expect(ShortcutActions.Problem.wrongLength(password).message.contains(limits))
        #expect(copied == nil && session.vault?.generatedPasswords.isEmpty == true)
    }

    /// Nobody sees the password, so nobody would notice that it has only digits.
    @Test func theChoicesOfTheGeneratorsWindowDoNotCount() async throws {
        try await createVault()
        var choices = PasswordChoices()
        (choices.lowercase, choices.uppercase, choices.symbols) = (false, false, false)
        defaults.passwordChoices = choices

        _ = try actions.generate(.characters(20))

        #expect(try #require(copied).contains { $0.isLetter })
    }

    // MARK: The windows

    @Test func theQuickSearchIsAskedForOnce() async throws {
        try await createVault()

        try actions.openQuickSearch()

        #expect(quickSearch.pressCount == 1)
        #expect(!windowRequests.takeWindow())
    }

    @Test(arguments: [("tag:work bank", "tag:work bank"), ("made-up\nbank\r\n", "made-up bank")])
    func theWordsGoToTheSearchOfTheMainWindow(words: String, searched: String) async throws {
        try await createVault()

        try actions.showItem(words)

        #expect(windowRequests.takeWindow())
        #expect(windowRequests.take() == .search(searched))
    }

    // MARK: Locked and turned off

    @Test(arguments: Action.needingTheVault)
    func withALockedVaultTheWindowOpensAndNothingElseHappens(_ action: Action) async throws {
        try await createVault()
        session.lock()

        #expect(throws: ShortcutActions.Problem.locked) { try action.run(actions) }

        #expect(ShortcutActions.Problem.locked.message.contains("Unlock it"))
        #expect(windowRequests.takeWindow())
        try await session.unlock(password: Self.password)
        #expect(copied == nil && quickSearch.pressCount == 0 && windowRequests.take() == nil)
        #expect(session.vault?.generatedPasswords.isEmpty == true)
    }

    @Test(arguments: Action.needingTheVault) func withoutAVaultTheWindowOpensToMakeOne(_ action: Action) {
        #expect(throws: ShortcutActions.Problem.noVault) { try action.run(actions) }
        #expect(windowRequests.takeWindow())
    }

    /// Idle for long enough counts as locked, also when the timer is late, as after sleep.
    @Test func anActionDoesNotUseAVaultThatShouldBeLocked() async throws {
        try await createVault()
        session.autoLockInterval = .zero

        #expect(throws: ShortcutActions.Problem.locked) { try actions.generate(.characters(20)) }
        #expect(isLocked && copied == nil)
    }

    @Test(arguments: Action.allCases) func turnedOffAnActionDoesNothingAndSaysWhereToTurnItOn(_ action: Action) async throws {
        try await createVault()
        actions.isOn = false

        #expect(throws: ShortcutActions.Problem.turnedOff) { try action.run(actions) }

        let message = ShortcutActions.Problem.turnedOff.message
        #expect(message.contains("Settings") && message.contains("General") && message.contains("Allow actions in Shortcuts"))
        #expect(session.vault?.generatedPasswords.isEmpty == true)
        #expect(copied == nil && quickSearch.pressCount == 0 && windowRequests.count == 0)
    }

    @Test func theSwitchIsOnAtFirstAndIsKept() {
        func afterRestart() -> Bool {
            ShortcutActions(session: session, defaults: defaults, windowRequests: windowRequests, quickSearch: quickSearch).isOn
        }
        #expect(actions.isOn)
        actions.isOn = false
        #expect(!afterRestart())
        actions.isOn = true
        #expect(afterRestart())
    }

    /// Shortcuts shows this text, not that of the error itself.
    @Test func whatIsSaidIsWhatShortcutsShows() {
        let problem = ShortcutActions.Problem.locked
        #expect(String(localized: problem.localizedStringResource) == problem.message)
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
