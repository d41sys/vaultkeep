import ArgumentParser
import Darwin
import Foundation
import VaultCore

struct AWSCredential: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "aws-credential",
        abstract: "Give the AWS command line its access key.",
        discussion: """
            For the setting credential_process in ~/.aws/config:

              [profile work]
              credential_process = vaultkeep aws-credential "AWS Work"

            The identifier of the key is the custom field "access key id" of the login, or its username. The secret is the \
            custom field "secret access key", or the password. Needs VaultKeep running and unlocked, with command-line access \
            turned on, and your approval of the terminal.
            """)

    @OptionGroup var target: LoginArguments

    /// What AWS reads. The names are its own.
    private struct Answer: Encodable {
        var Version = 1
        var AccessKeyId: String
        var SecretAccessKey: String
    }

    func run() throws {
        guard isatty(STDOUT_FILENO) == 0 else {
            throw ValidationError("This prints a secret for the AWS command line, and not on a terminal. Put it in ~/.aws/config: "
                                  + "credential_process = vaultkeep aws-credential \"\(target.login)\"")
        }
        let parts = [("access key id", "username"), ("secret access key", "password")]
        switch try AppConnection.send(.accessKey(target.name)) {
        case .accessKey(let id, let secret):
            try Output.json(Answer(AccessKeyId: id, SecretAccessKey: secret))
        case .valueFailed(let index, .noValue) where parts.indices.contains(index):
            throw AppConnection.fail("The login “\(target.login)” has no \(parts[index].0): neither a custom field of that name nor "
                                     + "a \(parts[index].1).", code: 13)
        case .valueFailed(let index, .severalFields) where parts.indices.contains(index):
            throw AppConnection.fail("The login “\(target.login)” has more than one field for the \(parts[index].0).", code: 14)
        case .valueFailed(_, let error): throw AppConnection.fail(error)
        default: throw AppConnection.unexpectedAnswer()
        }
    }
}
