#if os(macOS)
import Foundation
import LocalTransport
import Observation
import VaultCore

/// Mac only: serves the `vaultkeep` tool through a `LocalSocketServer` for as long as the user has command-line
/// access turned on. While it is off there is no socket.
@MainActor
@Observable
public final class CommandCoordinator {
    private static let accessKey = "VaultKeepCommandLineAccess"

    /// Off until the user turns it on. Kept in `defaults`.
    public var isAccessEnabled: Bool {
        didSet {
            defaults.set(isAccessEnabled, forKey: Self.accessKey)
            if isAccessEnabled { start() } else { stop() }
        }
    }
    public private(set) var serverError: String?

    @ObservationIgnored private let service: CommandService
    @ObservationIgnored private let socketPath: String
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var server: LocalSocketServer?

    public init(session: VaultSession, socketPath: String, defaults: UserDefaults = .standard) {
        service = CommandService(session: session)
        self.socketPath = socketPath
        self.defaults = defaults
        isAccessEnabled = defaults.bool(forKey: Self.accessKey)
    }

    /// Listens if access is on. Call again to retry after `serverError`.
    public func start() {
        guard isAccessEnabled, server == nil else { return }
        let service = service
        let server = LocalSocketServer(
            path: socketPath, maxMessageLength: CommandProtocol.maxMessageLength,
            tooLargeReply: CommandProtocol.encode(CommandResponse.failed(.messageTooLarge))
        ) { message, _ in await service.handle(message) }
        do {
            try server.start()
            self.server = server
            serverError = nil
        } catch {
            serverError = "\(error)"
        }
    }

    public func stop() {
        server?.stop()
        server = nil
        serverError = nil
    }
}
#endif
