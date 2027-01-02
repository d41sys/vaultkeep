#if os(macOS)
import Foundation
import LocalTransport
import Observation
import VaultCore

/// Mac only: serves the `vaultkeep` tool through a `LocalSocketServer` for as long as the user has command-line
/// access turned on, and holds the prompt the UI shows for it. While access is off there is no socket.
@MainActor
@Observable
public final class CommandCoordinator {
    private static let accessKey = "VaultKeepCommandLineAccess"

    public struct PendingApproval: Identifiable {
        public let id: UUID
        public let request: ApprovalRequest
        /// Allow was clicked, and the system is asking who did.
        public fileprivate(set) var isAuthenticating = false
        fileprivate let reply: @MainActor (Bool) -> Void
    }

    /// Off until the user turns it on. Kept in `defaults`.
    public var isAccessEnabled: Bool {
        didSet {
            defaults.set(isAccessEnabled, forKey: Self.accessKey)
            if isAccessEnabled { start() } else { stop() }
        }
    }
    public private(set) var serverError: String?
    /// The terminal waiting for the user's answer.
    public private(set) var pendingApproval: PendingApproval?

    @ObservationIgnored private(set) var service: CommandService!
    @ObservationIgnored private let socketPath: String
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let authentication: DeviceOwnerAuthentication
    @ObservationIgnored private var authenticating: Task<Void, Never>?
    @ObservationIgnored private var server: LocalSocketServer?

    public init(session: VaultSession, socketPath: String, defaults: UserDefaults = .standard,
                authentication: DeviceOwnerAuthentication = DeviceOwnerAuthentication(),
                identify: @escaping @MainActor (LocalPeer) -> CallerIdentity? = {
                    CallerIdentity.lookUp($0, ownCommandPaths: CallerIdentity.ownCommandPaths)
                },
                now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
                sleep: @escaping @MainActor (ContinuousClock.Instant) async -> Void = {
                    try? await Task.sleep(until: $0, clock: .continuous)
                },
                keptSearches: @escaping @MainActor () -> [KeptSearch] = { [] },
                configure: @escaping @Sendable (URLSessionConfiguration) -> Void = { _ in }) {
        self.socketPath = socketPath
        self.defaults = defaults
        self.authentication = authentication
        isAccessEnabled = defaults.bool(forKey: Self.accessKey)
        service = CommandService(
            session: session, identify: identify,
            approve: { [weak self] request, answer in
                guard let self else {
                    answer(false)
                    return {}
                }
                return ask(request, answer)
            },
            now: now, sleep: sleep, codesElsewhere: { defaults.codesElsewhere },
            keptSearches: keptSearches, configure: configure)
    }

    /// Listens if access is on. Call again to retry after `serverError`.
    public func start() {
        guard isAccessEnabled, server == nil else { return }
        let service = service!
        let server = LocalSocketServer(
            path: socketPath, maxMessageLength: CommandProtocol.maxMessageLength,
            tooLargeReply: CommandProtocol.encode(CommandResponse.failed(.messageTooLarge))
        ) { message, peer in await service.handle(message, from: peer) }
        do {
            try server.start()
            self.server = server
            serverError = nil
        } catch {
            serverError = "\(error)"
        }
    }

    public func stop() {
        service.endAllGrants()
        server?.stop()
        server = nil
        serverError = nil
    }

    // MARK: Grants

    public var grants: [CommandGrant] { service.activeGrants }
    public func revoke(_ id: CommandGrant.ID) { service.revoke(id) }
    public func dropExpired() { service.dropExpired() }

    // MARK: Pause

    public var pausedUntil: Date? { service.pausedUntil }
    public func endPause() { service.endPause() }

    // MARK: Prompt

    /// The user's answer to the prompt `id`. Allowing still needs the system to confirm who they are. An answer to a
    /// prompt that has closed does nothing.
    public func answer(_ id: PendingApproval.ID, allow: Bool) {
        guard let pending = pendingApproval, pending.id == id else { return }
        guard allow else { return finish(id, allowed: false) }
        guard !pending.isAuthenticating else { return }
        pendingApproval?.isAuthenticating = true
        let reason = pending.request.coversSession
            ? "let this terminal session read your items, including notes and cards, and change them"
            : "answer one vaultkeep command"
        authenticating = Task { [authentication] in
            let allowed = await authentication.confirm(reason)
            finish(id, allowed: allowed)
        }
    }

    private func ask(_ request: ApprovalRequest,
                     _ answer: @escaping @MainActor (Bool) -> Void) -> @MainActor () -> Void {
        let id = UUID()
        pendingApproval = PendingApproval(id: id, request: request, reply: answer)
        return { [weak self] in self?.dismiss(id) }
    }

    /// Takes the prompt down, and the system's dialog with it.
    private func dismiss(_ id: PendingApproval.ID) {
        guard pendingApproval?.id == id else { return }
        authenticating?.cancel()
        authenticating = nil
        pendingApproval = nil
    }

    private func finish(_ id: PendingApproval.ID, allowed: Bool) {
        guard let pending = pendingApproval, pending.id == id else { return }
        dismiss(id)
        pending.reply(allowed)
    }
}
#endif
