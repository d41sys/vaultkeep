import AppKit
import Foundation
import LocalAuthentication
import Synchronization
@testable import VaultCore
import VaultPlatform

/// The app's side of `vaultkeep`: the real coordinator and command service over a socket of their own, with a
/// temporary vault and temporary settings. What the system would provide is stood in for.
@MainActor
final class RunningApp {
    static let password = "correct horse"

    private let folder = FileManager.default.temporaryDirectory
        // Short: a socket path has room for about 100 characters.
        .appending(path: "vk-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    private let store: VaultStore
    let defaults: UserDefaults
    /// Stands in for the clipboard: no test touches what the developer has copied.
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("VaultCLITests-\(UUID().uuidString)"))

    var socket: String { folder.appending(path: "cli.sock").path(percentEncoded: false) }
    var socketExists: Bool { FileManager.default.fileExists(atPath: socket) }
    var vaultFile: URL { store.vaultURL }
    /// How often the app asked who sent a request.
    private(set) var lookups = 0

    private(set) var session: VaultSession
    private(set) var commands: CommandCoordinator!
    private(set) var searches: KeptSearches!

    /// What the person at the Mac does when a prompt comes up.
    enum User { case allows, refuses, ignores }

    var user = User.ignores
    /// Every prompt that was shown.
    private(set) var asked: [ApprovalRequest] = []
    /// Who the system says the next request comes from. Nil if it cannot tell.
    var caller: CallerIdentity? = RunningApp.terminal(1000)
    /// The real lookup, taking this for VaultKeep's own command, instead of `caller`.
    private let realCommand: String?
    /// How the system answers when it is asked who clicked Allow.
    let system = StandInAuthentication()
    private var elapsed: Duration = .zero
    private let start = ContinuousClock.now
    /// What sleeps until the clock is moved on.
    private var sleepers: [(until: ContinuousClock.Instant, wake: AsyncStream<Void>.Continuation)] = []
    private var userTask: Task<Void, Never>?

    static func terminal(_ leader: pid_t, started: Int = 1) -> CallerIdentity {
        CallerIdentity(session: .init(leader: leader, startSeconds: started, startMicroseconds: 0),
                       program: "/bin/zsh", app: "/Applications/Utilities/Terminal.app")
    }

    /// How many are waiting for the clock.
    var sleeping: Int { sleepers.count }

    private var now: ContinuousClock.Instant { start + elapsed }

    /// Moves the clock on.
    func wait(_ duration: Duration) {
        elapsed += duration
        for sleeper in sleepers where sleeper.until <= now { sleeper.wake.finish() }
        sleepers.removeAll { $0.until <= now }
    }

    private func sleep(until deadline: ContinuousClock.Instant) async {
        guard deadline > now else { return }
        let (woken, wake) = AsyncStream.makeStream(of: Void.self)
        sleepers.append((deadline, wake))
        // Ends when woken, and when the task is cancelled.
        for await _ in woken {}
    }

    /// Runs a command and returns once the app has seen it. While a prompt is open it then waits, or is refused.
    func startCommand(_ arguments: String...) async throws -> Task<CLIResult, Error> {
        let seen = lookups
        let command = Task { try await self.vaultkeep(arguments) }
        while lookups == seen { try await Task.sleep(for: .milliseconds(5)) }
        return command
    }

    /// The prompt that is up, once there is one.
    func prompt() async throws -> CommandCoordinator.PendingApproval {
        while true {
            if let pending = commands.pendingApproval { return pending }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func makeCommands() -> CommandCoordinator {
        let realCommand = realCommand
        let searches = KeptSearches(session: session, defaults: defaults)
        self.searches = searches
        let commands = CommandCoordinator(
            session: session, socketPath: socket, defaults: defaults, authentication: system.authentication,
            identify: { [weak self] peer in
                self?.lookups += 1
                return if let realCommand {
                    CallerIdentity.lookUp(peer, ownCommandPaths: [realCommand])
                } else {
                    self?.caller
                }
            },
            now: { [weak self] in self?.now ?? .now },
            sleep: { [weak self] in await self?.sleep(until: $0) },
            keptSearches: { searches.all }, configure: BreachStub.isolate)
        commands.start()
        return commands
    }

    private func actAsUser() {
        userTask = Task { [weak self] in
            var seen: UUID?
            while !Task.isCancelled {
                if let self, let pending = commands.pendingApproval, pending.id != seen {
                    seen = pending.id
                    asked.append(pending.request)
                    if user != .ignores { commands.answer(pending.id, allow: user == .allows) }
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    /// Command-line access is off, as in a new installation, until `turnOnAccess()`. There is no vault yet.
    init(identifyingCommandAt realCommand: String? = nil) throws {
        self.realCommand = realCommand
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        store = VaultStore(directory: folder.appending(path: "vault", directoryHint: .isDirectory))
        defaults = UserDefaults(suiteName: folder.appending(path: "settings").path(percentEncoded: false))!
        session = Self.makeSession(store: store, defaults: defaults, pasteboard: pasteboard)
        commands = makeCommands()
        actAsUser()
    }

    isolated deinit {
        pasteboard.releaseGlobally()
        userTask?.cancel()
        let folder = folder
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.appending(path: "vault").path)
        UserDefaults.standard.removePersistentDomain(forName: folder.appending(path: "settings").path(percentEncoded: false))
        try? FileManager.default.removeItem(at: folder)
    }

    private static func makeSession(store: VaultStore, defaults: UserDefaults,
                                    pasteboard: NSPasteboard) -> VaultSession {
        VaultSession(store: store, biometrics: NoBiometrics(),
                     clipboard: ClipboardService(pasteboard: pasteboard), defaults: defaults,
                     publishesAutoFillIdentities: false, observesSystemEvents: false)
    }

    func turnOnAccess() { commands.isAccessEnabled = true }

    /// Quits and starts again, with the same vault and settings.
    func restart() {
        commands.stop()
        session = Self.makeSession(store: store, defaults: defaults, pasteboard: pasteboard)
        commands = makeCommands()
    }

    func createVault() async throws {
        try await session.createVault(
            password: Self.password, enableBiometrics: false,
            kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16)))
    }

    /// While the vault folder cannot be written, every save fails.
    func setVaultWritable(_ writable: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500],
                                              ofItemAtPath: store.directory.path(percentEncoded: false))
    }

    func titlesOnDisk() throws -> [String] {
        try UnlockedVault.open(store.load(), password: Self.password).credentials.map(\.title.value)
    }

    func vaultkeep(_ arguments: String...) async throws -> CLIResult {
        try await vaultkeep(arguments)
    }

    func vaultkeep(_ arguments: [String], input: Data = Data(),
                   standardOutput: StandardOutput = .file) async throws -> CLIResult {
        try await VaultCLITests.vaultkeep(arguments, input: input, socket: socket, standardOutput: standardOutput)
    }
}

/// Stands in for the system's authentication: no test shows a real dialog.
final class StandInAuthentication: Sendable {
    enum Behaviour: Sendable {
        case confirms
        /// The account has no password, which the system says before showing anything.
        case hasNoPassword
        /// The user cancels the dialog, or anything else goes wrong.
        case fails(LAError.Code)
        /// The system cannot even ask.
        case cannotAsk(LAError.Code)
        /// The dialog stays up until it is taken down.
        case staysOpen
    }

    private struct State {
        var behaviour = Behaviour.confirms
        var dialogs = 0
        var dismissed = 0
    }

    private let state = Mutex(State())

    var behaviour: Behaviour {
        get { state.withLock(\.behaviour) }
        set { state.withLock { $0.behaviour = newValue } }
    }
    /// How often the user was asked to authenticate, and how often such a dialog was taken down.
    var dialogs: Int { state.withLock(\.dialogs) }
    var dismissed: Int { state.withLock(\.dismissed) }

    var authentication: DeviceOwnerAuthentication {
        DeviceOwnerAuthentication { Context(owner: self) }
    }

    private final class Context: AuthenticationContext, Sendable {
        let owner: StandInAuthentication
        let closed = AsyncStream.makeStream(of: Void.self)

        init(owner: StandInAuthentication) { self.owner = owner }

        func canEvaluatePolicy(_ policy: LAPolicy, error: NSErrorPointer) -> Bool {
            let code: LAError.Code
            switch owner.behaviour {
            case .hasNoPassword: code = .passcodeNotSet
            case .cannotAsk(let reason): code = reason
            default: return true
            }
            error?.pointee = NSError(domain: LAError.errorDomain, code: code.rawValue)
            return false
        }

        func evaluatePolicy(_ policy: LAPolicy, localizedReason: String) async throws -> Bool {
            owner.state.withLock { $0.dialogs += 1 }
            switch owner.behaviour {
            case .confirms: return true
            case .fails(let code): throw LAError(code)
            case .staysOpen:
                for await _ in closed.stream {}
                // As if the user had confirmed in the moment the dialog was taken down.
                return true
            case .hasNoPassword, .cannotAsk: return false
            }
        }

        func invalidate() {
            owner.state.withLock { $0.dismissed += 1 }
            closed.continuation.finish()
        }
    }
}

struct NoBiometrics: BiometricKeyStoring {
    func store(_ key: Data, for vaultID: UUID) throws(BiometricError) { throw .notAvailable }
    func load(for vaultID: UUID, reason: String) async throws(BiometricError) -> Data { throw .notAvailable }
    func delete(for vaultID: UUID) throws(BiometricError) {}
    func hasKey(for vaultID: UUID) -> Bool { false }
}
