#if os(macOS)
import Foundation
import VaultCore

/// Answers the requests of the `vaultkeep` tool, one at a time. It has nothing in common with the service for the
/// browser: no actions, clients or approvals.
///
/// Nothing it does counts as user activity, so a script cannot keep the vault from locking itself.
@MainActor
public final class CommandService {
    private let session: VaultSession

    public init(session: VaultSession) {
        self.session = session
    }

    /// One request as it came over the socket, and the reply to send back.
    public func handle(_ message: Data) -> Data {
        CommandProtocol.encode(response(to: message))
    }

    private func response(to message: Data) -> CommandResponse {
        do {
            switch try CommandProtocol.decode(CommandRequest.self, from: message) {
            case .status:
                return .status(status)
            case .lock:
                return lock()
            }
        } catch {
            return .failed(error)
        }
    }

    private var status: CommandStatus {
        let vault: CommandStatus.Vault = switch session.state {
        case .noVault: .noVault
        // There is a vault, and it is not open.
        case .locked, .recovery: .locked
        case .unlocked: .unlocked
        }
        return CommandStatus(vault: vault, grant: false)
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
