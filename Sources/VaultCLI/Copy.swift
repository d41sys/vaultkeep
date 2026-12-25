import ArgumentParser
import VaultCore

struct Copy: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Copy a password or another field of a login without printing it.",
        discussion: """
            VaultKeep puts the value on the clipboard and clears it like one copied in the app; the value does not \
            pass through this command. Needs VaultKeep running and unlocked, with command-line access turned on, and \
            your approval of the terminal.
            """)

    @OptionGroup var target: LoginArguments

    @Option(help: """
        Copy this field instead: title, username, password, urls, notes, tags, totp (the current code), totp-secret \
        or custom:<name>.
        """)
    var field = LoginField.password

    func run() throws {
        guard case .copied = try AppConnection.send(.copy(target.name, field))
        else { throw AppConnection.unexpectedAnswer() }
        // Nothing is a result here. Without standard error there is nobody to tell.
        try? Output.write("Copied to the clipboard. VaultKeep clears it after a while, and when it locks.",
                          to: .standardError)
    }
}
