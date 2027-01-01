import ArgumentParser
import VaultCore

struct Copy: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Copy a password or another field without printing it.",
        discussion: """
            VaultKeep puts the value on the clipboard and clears it like one copied in the app; the value does not \
            pass through this command. Needs VaultKeep running and unlocked, with command-line access turned on, and \
            your approval of the terminal.
            """)

    @OptionGroup var target: ItemArguments

    @Option(help: "Copy this field: \(LoginField.names). Without it, the password of a login, the number of a card or the text of a secure note.")
    var field: LoginField?

    func run() throws {
        guard case .copied = try AppConnection.send(.copy(target.name, field))
        else { throw AppConnection.unexpectedAnswer() }
        // Nothing is a result here. Without standard error there is nobody to tell.
        try? Output.write("Copied to the clipboard. VaultKeep clears it after a while, and when it locks.",
                          to: .standardError)
    }
}
