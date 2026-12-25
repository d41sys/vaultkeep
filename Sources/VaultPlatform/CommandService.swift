#if os(macOS)
import Foundation
import LocalTransport
import Observation
import VaultCore

/// What the user is asked to approve, worded for showing: control characters in it are escaped.
public struct ApprovalRequest: Equatable, Sendable {
    /// The path of the program that asks.
    public let program: String
    /// The path of the app it runs in, if it runs in one.
    public let app: String?
    /// What the app does if the user allows it.
    public let action: String
    /// Whether approving lets the whole terminal session in until the approval ends, or only this one command.
    public let coversSession: Bool

    init(_ caller: CallerIdentity, action: String) {
        program = TerminalText.escaped(caller.program)
        app = caller.app.map { TerminalText.escaped($0) }
        coversSession = !caller.session.isLaunchd
        self.action = action
    }

    static func listing(query: String?, url: String?) -> String {
        var action = "List your logins"
        if let query { action += " matching \(quoted(query))" }
        if let url { action += " for the website \(quoted(url))" }
        return action
    }

    static func showing(_ name: LoginName, reveal: Bool) -> String {
        "Show \(naming(name)), \(reveal ? "with its password and other secrets" : "without its secrets")"
    }

    static func reading(_ field: LoginField, of name: LoginName) -> String {
        let what = switch field {
        case .title: "title"
        case .username: "username"
        case .password: "password"
        case .urls: "websites"
        case .notes: "notes"
        case .tags: "tags"
        case .totp: "one-time code"
        case .totpSecret: "one-time-code secret"
        case .custom(let field): "custom field \(quoted(field))"
        }
        return "Read the \(what) of \(naming(name))"
    }

    private static func naming(_ name: LoginName) -> String {
        var words = "the login \(quoted(name.login))"
        if let username = name.username { words += " with the username \(quoted(username))" }
        return words
    }

    /// Words the caller chose: short enough to leave the rest of the prompt in view, and unable to close the quotes
    /// around them.
    private static func quoted(_ text: String) -> String {
        // Counted in scalars: one character can carry any number of combining marks.
        var shown = String(String.UnicodeScalarView(text.unicodeScalars.prefix(100)))
        if shown.unicodeScalars.count < text.unicodeScalars.count { shown += "…" }
        // By scalar, so that a mark combined with a quote does not hide it.
        shown = TerminalText.escaped(shown).unicodeScalars.reduce(into: "") { result, scalar in
            // Also the dingbats that only look like quotation marks.
            if scalar.properties.isQuotationMark || (0x275B...0x2760).contains(scalar.value) {
                result += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return "“\(shown)”"
    }
}

/// An approval the user gave a terminal session, as Settings shows it.
public struct CommandGrant: Identifiable, Sendable {
    public let id = UUID()
    /// As in `ApprovalRequest`.
    public let program: String
    public let app: String?
    public let approvedAt = Date.now
    fileprivate let approved: ContinuousClock.Instant
    fileprivate var lastUsed: ContinuousClock.Instant
}

/// Answers the requests of the `vaultkeep` tool. It has nothing in common with the service for the browser: no
/// actions, clients or approvals.
///
/// Nothing a request does counts as user activity, so a script cannot keep the vault from locking itself. Only the
/// user approving does.
@MainActor
@Observable
public final class CommandService {
    /// A grant ends this long after the last request that needed it.
    public static let idleLimit: Duration = .seconds(10 * 60)
    /// And this long after the user approved, however much it is used.
    public static let ageLimit: Duration = .seconds(12 * 60 * 60)

    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let identify: @MainActor (LocalPeer) -> CallerIdentity?
    /// Asks the user. Cancelling the task takes the prompt down.
    @ObservationIgnored private let approve: @MainActor (ApprovalRequest) async -> Bool
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant
    @ObservationIgnored private var prompt: Task<Bool, Never>?
    private var grants: [CallerIdentity.Session: CommandGrant] = [:]

    public init(session: VaultSession, identify: @escaping @MainActor (LocalPeer) -> CallerIdentity?,
                approve: @escaping @MainActor (ApprovalRequest) async -> Bool,
                now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }) {
        self.session = session
        self.identify = identify
        self.approve = approve
        self.now = now
        session.didLock = { [weak self] in self?.endAllGrants() }
    }

    /// One request as it came over the socket, and the reply to send back.
    public func handle(_ message: Data, from peer: LocalPeer) async -> Data {
        CommandProtocol.encode(await response(to: message, from: peer))
    }

    // MARK: Grants

    public var activeGrants: [CommandGrant] {
        let now = now()
        return grants.values.filter { !Self.hasEnded($0, now) }.sorted { $0.approved < $1.approved }
    }

    /// Forgets the grants that time has ended, so that what shows them updates.
    public func dropEndedGrants() {
        let now = now()
        let live = grants.filter { !Self.hasEnded($0.value, now) }
        if live.count != grants.count { grants = live }
    }

    public func revoke(_ id: CommandGrant.ID) {
        grants = grants.filter { $0.value.id != id }
    }

    /// Ends every grant, and takes down the prompt, whose answer then grants nothing.
    public func endAllGrants() {
        prompt?.cancel()
        if !grants.isEmpty { grants = [:] }
    }

    private static func hasEnded(_ grant: CommandGrant, _ now: ContinuousClock.Instant) -> Bool {
        grant.lastUsed.duration(to: now) >= idleLimit || grant.approved.duration(to: now) >= ageLimit
    }

    /// Returns if the caller may read the vault, after asking the user if need be.
    private func authorize(_ action: String, from peer: LocalPeer) async throws(CommandError) {
        // A locked vault is never a reason to ask for anything.
        try requireUnlocked()
        guard let caller = identify(peer) else { throw .unidentifiedCaller }
        if var grant = grants[caller.session], !Self.hasEnded(grant, now()) {
            grant.lastUsed = now()
            grants[caller.session] = grant
            return
        }
        guard prompt == nil else { throw .approvalOpen }

        let request = ApprovalRequest(caller, action: action)
        let prompt = Task { [approve] in
            await peer.notify(CommandProtocol.encode(CommandResponse.waitingForApproval))
            return await approve(request)
        }
        self.prompt = prompt
        let allowed = await withTaskCancellationHandler { await prompt.value } onCancel: { prompt.cancel() }
        self.prompt = nil

        // Everything is read again: meanwhile the vault may have locked, access been turned off, or the caller or
        // its session gone.
        try requireUnlocked()
        guard allowed, !prompt.isCancelled, identify(peer)?.session == caller.session else { throw .refused }
        session.noteActivity()
        // Everything started from the Dock or Finder shares launchd's session, so an approval there is for this
        // request only.
        if caller.session.isLaunchd { return }
        let instant = now()
        grants[caller.session] = CommandGrant(program: request.program, app: request.app,
                                              approved: instant, lastUsed: instant)
    }

    private func requireUnlocked() throws(CommandError) {
        switch session.state {
        case .unlocked: return
        case .noVault: throw .noVault
        case .locked, .recovery: throw .vaultLocked
        }
    }

    // MARK: Requests

    private func response(to message: Data, from peer: LocalPeer) async -> CommandResponse {
        do {
            let request = try CommandProtocol.decode(CommandRequest.self, from: message)
            switch request {
            case .status:
                return .status(status(for: peer))
            case .lock:
                return lock()
            case .list(let query, let url):
                try await authorize(ApprovalRequest.listing(query: query, url: url), from: peer)
                return try list(query: query, url: url)
            case .get(let name, let reveal):
                try await authorize(ApprovalRequest.showing(name, reveal: reveal), from: peer)
                return .login(try login(name).details(reveal: reveal))
            case .field(let name, let field):
                try await authorize(ApprovalRequest.reading(field, of: name), from: peer)
                return .values(try login(name).values(of: field))
            case .totp(let name):
                try await authorize(ApprovalRequest.reading(.totp, of: name), from: peer)
                return .code(try login(name).currentCode())
            }
        } catch let error as CommandError {
            return .failed(error)
        } catch {
            return .failed(.badRequest)
        }
    }

    private func login(_ name: LoginName) throws(CommandError) -> Credential {
        guard let vault = session.vault else { throw .vaultLocked }
        return try vault.credentials.login(name)
    }

    private func list(query: String?, url: String?) throws(CommandError) -> CommandResponse {
        guard let vault = session.vault else { throw .vaultLocked }
        var logins = url.map { vault.credentials(matching: $0) } ?? vault.credentials
        if let query { logins = logins.filter { $0.matches(query) } }
        return .logins(logins.map(CommandLogin.init))
    }

    private func status(for peer: LocalPeer) -> CommandStatus {
        let vault: CommandStatus.Vault = switch session.state {
        case .noVault: .noVault
        // There is a vault, and it is not open.
        case .locked, .recovery: .locked
        case .unlocked: .unlocked
        }
        let grant = identify(peer).flatMap { grants[$0.session] }
        return CommandStatus(vault: vault, grant: grant.map { !Self.hasEnded($0, now()) } ?? false)
    }

    private func lock() -> CommandResponse {
        do {
            try session.lockAfterSaving()
            return .locked
        } catch {
            return .failed(.notSaved)
        }
    }
}
#endif
