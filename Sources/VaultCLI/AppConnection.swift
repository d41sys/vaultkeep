import ArgumentParser
import Foundation
import LocalTransport
import VaultCore

/// The running app, asked over its socket. One request per exchange.
enum AppConnection {
    /// The app's answer. A request it could not carry out ends the program here, with the message on standard error
    /// and the exit code of that failure.
    static func send(_ request: CommandRequest) throws -> CommandResponse {
        let socket = SocketLocation.path(CommandProtocol.socketFileName, override: CommandProtocol.socketPathEnvironmentKey,
                                         appGroup: AppGroup.current())
        let client = LocalSocketClient(path: socket, maxMessageLength: CommandProtocol.maxMessageLength)
        let response: CommandResponse
        do {
            let reply = try client.exchange(CommandProtocol.encode(request)) { message in
                // It is tiny: the length spares a large answer from being read twice.
                guard message.count < 256,
                      case .waitingForApproval = try? CommandProtocol.decode(CommandResponse.self, from: message)
                else { return false }
                // Without standard error there is nobody to tell.
                try? Output.write("Waiting for approval in VaultKeep…", to: .standardError)
                return true
            }
            response = try CommandProtocol.decode(CommandResponse.self, from: reply)
        } catch CommandError.badRequest {
            // Here it is the answer that could not be read.
            throw unexpectedAnswer()
        } catch LocalSocketError.appNotRunning {
            // The socket is only there while access is on, so the two cannot be told apart.
            throw fail("VaultKeep is not running, or command-line access is off. Open VaultKeep and turn on "
                       + "command-line access in Settings, under Command Line.", code: 10)
        } catch LocalSocketError.folderRefused {
            throw fail("macOS refused access to VaultKeep's folder, \((socket as NSString).deletingLastPathComponent).",
                       code: 11)
        } catch LocalSocketError.pathTooLong {
            throw fail("The path of VaultKeep's socket is too long for macOS: \(socket)", code: 1)
        } catch let error as CommandError {
            throw fail(error)
        } catch FramingError.tooLarge {
            throw fail(.messageTooLarge)
        } catch {
            throw fail("VaultKeep could not be reached: \(error)", code: 1)
        }
        if case .failed(let error) = response { throw fail(error) }
        return response
    }

    /// For an answer that does not fit the request.
    static func unexpectedAnswer() -> ExitCode {
        fail("VaultKeep gave an unexpected answer. Update VaultKeep.", code: 1)
    }

    /// Says why on standard error, and gives the exit code of `error` to end the program with.
    static func fail(_ error: CommandError) -> ExitCode {
        switch error {
        case .unsupportedVersion:
            fail("The app and the vaultkeep command are different versions. Update VaultKeep. If you just did, quit "
                 + "VaultKeep and open it again.", code: 1)
        case .badRequest:
            fail("VaultKeep did not understand the request. Update VaultKeep.", code: 1)
        case .messageTooLarge:
            fail("The request or the answer is too large.", code: 1)
        case .notSaved:
            fail("The vault was not locked: changes in VaultKeep could not be saved. See the app.", code: 1)
        case .vaultLocked:
            fail("The vault is locked. Unlock it in VaultKeep and try again.", code: 11)
        case .needsRecovery:
            fail("The vault needs recovery. Finish it in VaultKeep, or read a backup with --vault.", code: 11)
        case .unreachable:
            fail("VaultKeep cannot reach its folder. See the app.", code: 11)
        case .noVault:
            fail("There is no vault yet. Create one in VaultKeep.", code: 11)
        case .refused:
            fail("Not approved in VaultKeep.", code: 12)
        case .approvalOpen:
            fail("VaultKeep is already asking about another command. Answer that first and try again.", code: 12)
        case .approvalTimedOut:
            fail("Not approved: nobody answered in VaultKeep in time.", code: 12)
        case .paused:
            fail("VaultKeep is not asking for approval for a minute, after a request was refused or left unanswered. "
                 + "Try again later, or end the pause in VaultKeep's Settings, under Command Line.", code: 12)
        case .unidentifiedCaller:
            fail("Refused: VaultKeep could not tell which terminal is asking.", code: 12)
        case .noSuchLogin:
            fail("No login matches. Name one by its full title or its identifier.", code: 13)
        case .noSuchItem:
            fail("No item matches. Name one by its full title or its identifier.", code: 13)
        case .needsKind:
            fail("No login matches, but a secure note or card does. Name it by its identifier, or "
                 + "with --kind note or --kind card where the command takes that.", code: 13)
        case .noSuchSearch(let names) where names.isEmpty:
            fail("No kept search has that name: none is kept in VaultKeep.", code: 13)
        case .noSuchSearch(let names):
            fail("No kept search has that name. Name one of these:", names: names, code: 13)
        case .noValue:
            fail("There is no such field, or it is empty.", code: 13)
        case .copyFailed:
            fail("VaultKeep could not write to the clipboard.", code: 1)
        case .saveFailed:
            // Also for a duplicate of a login that an earlier save left in memory, so not "this change".
            fail("VaultKeep could not save the vault. Changes are held in the app, but are not on disk yet. "
                 + "See the app.", code: 1)
        case .duplicate(let logins) where logins.allSatisfy(\.archived):
            fail("This \(word(logins)) is already saved, in the archive. Take it out of the archive in VaultKeep, or add another with "
                 + "--allow-duplicate:", candidates: logins, code: 15)
        case .duplicate(let logins):
            fail("This \(word(logins)) is already saved. Change it with vaultkeep edit, or add another with --allow-duplicate:",
                 candidates: logins, code: 15)
        case .titleTaken(let logins):
            fail("There is a login with this title already. Nothing was saved. Choose another title:", candidates: logins, code: 15)
        case .invalidTOTP:
            fail("The one-time-code secret cannot be used. Nothing was changed.", code: 64)
        case .tooManyWebsites:
            fail("The websites are too many or too long to show when VaultKeep asks for approval. Nothing was changed. "
                 + "Set them in the app.", code: 64)
        case .tooManyItems:
            fail("These are too many items to show when VaultKeep asks for approval. Nothing was changed. Name fewer at a time.",
                 code: 64)
        case .tooManyFields:
            fail("The names of the custom fields are too many or too long to show when VaultKeep asks for approval. "
                 + "Nothing was changed. Change fewer at a time.", code: 64)
        case .breachesUnknown(let isOffline):
            fail(isOffline ? "This Mac is not connected to the Internet, which --breaches needs. Without it the rest works."
                     : "haveibeenpwned.com did not answer as expected. Try again later, or leave out --breaches.", code: 1)
        case .emptyLogin:
            fail("The login would have no title, username or password. Nothing was changed.", code: 64)
        case .unusableTOTP:
            fail("The login's one-time-code secret cannot be used.", code: 13)
        case .severalFields:
            fail("More than one custom field has that name.", code: 14)
        case .severalLogins(let logins):
            fail("More than one \(logins.allSatisfy { $0.kind == .login } ? "login" : "item") matches. Name one by its identifier:",
                 candidates: logins, code: 14)
        }
    }

    /// What the matches of a new item are called.
    private static func word(_ items: [CommandLogin]) -> String {
        switch items.first?.kind {
        case .note: "secure note"
        case .card: "card"
        case .login, nil: "login"
        }
    }

    static func fail(_ message: String, names: [String] = [], candidates: [CommandLogin] = [], code: Int32) -> ExitCode {
        try? Output.write(message, to: .standardError)
        for name in names { try? Output.write(name, to: .standardError) }
        for login in candidates {
            try? Output.write([login.id.uuidString, login.title, login.lastDigits ?? login.username] + login.marks,
                              to: .standardError)
        }
        return ExitCode(code)
    }
}
