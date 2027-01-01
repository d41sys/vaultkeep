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
        guard case .login(let details) = try AppConnection.send(.get(target.name, reveal: false))
        else { throw AppConnection.unexpectedAnswer() }
        let wanted = [
            ("access key id", try field("access key id", in: details) ?? .username, "username"),
            ("secret access key", try field("secret access key", in: details) ?? .password, "password"),
        ]
        // By its identifier, so that another of the same title cannot come in between.
        let name = LoginName(details.id.uuidString)
        switch try AppConnection.send(.values(wanted.map { NamedValue(name, $0.1) })) {
        case .eachValue(let values) where values.count == 2:
            try Output.json(Answer(AccessKeyId: values[0], SecretAccessKey: values[1]))
        case .valueFailed(let index, .noValue) where wanted.indices.contains(index):
            throw AppConnection.fail("The login “\(details.title)” has no \(wanted[index].0): neither a custom field of that name nor "
                                     + "a \(wanted[index].2).", code: 13)
        case .valueFailed(_, let error): throw AppConnection.fail(error)
        default: throw AppConnection.unexpectedAnswer()
        }
    }

    /// The custom field called `name`, also as AWS_ACCESS_KEY_ID and the like. Nil if there is none.
    private func field(_ name: String, in details: LoginDetails) throws -> LoginField? {
        func plain(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        let wanted = plain(name)
        let found = details.custom.filter { [wanted, "aws" + wanted].contains(plain($0.name)) }
        guard found.count < 2 else {
            throw AppConnection.fail("The login “\(details.title)” has more than one field for the \(name).", code: 14)
        }
        return found.first.map { .custom($0.name) }
    }
}
