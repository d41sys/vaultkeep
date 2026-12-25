import ArgumentParser
import Foundation
import VaultCore

/// The options of `add` and `edit` that bring a secret or notes in. None of them takes one as an argument, and at most
/// one of them reads standard input.
struct SecretOptions: ParsableArguments {
    @Flag(help: "Read the password from standard input.")
    var passwordStdin = false

    @Flag(help: "Make a new password or passphrase.")
    var generate = false

    @OptionGroup var generator: GeneratorOptions

    @Flag(help: "Read the one-time-code secret or otpauth:// link from standard input.")
    var totpStdin = false

    @Flag(help: "Read the notes from standard input.")
    var notesStdin = false

    func validate() throws {
        if generate, passwordStdin { throw ValidationError("--generate cannot be combined with --password-stdin.") }
        if !generate, generator.isGiven {
            throw ValidationError("--length, --no-symbols, --no-ambiguous and --words need --generate.")
        }
        if [passwordStdin, totpStdin, notesStdin].count(where: \.self) > 1 {
            throw ValidationError("Only one of --password-stdin, --totp-stdin and --notes-stdin can be given.")
        }
    }

    /// Puts what was asked for into `changes`. With `askPassword` and no other source of one, it is typed.
    func read(into changes: inout LoginChanges, askPassword: Bool, noTerminal: String) throws {
        // Standard input first: if it fails, nobody has typed a password in vain.
        if totpStdin {
            // Not shown if it is typed.
            let secret = try SecretInput.read("One-time-code secret: ", fromStandardInput: true,
                                              what: "one-time-code secret")
            // Spaces alone would be trimmed to nothing, which removes the secret.
            guard !secret.allSatisfy(\.isWhitespace) else {
                throw ValidationError("There is no one-time-code secret on standard input.")
            }
            changes.totpSecret = secret
        }
        // Notes are not a secret field, and may have more lines than a prompt takes.
        if notesStdin { changes.notes = try SecretInput.standardInput("note") }
        if generate {
            changes.password = try generator.generate()
        } else if passwordStdin {
            changes.password = try SecretInput.read("Password: ", fromStandardInput: true, noTerminal: noTerminal)
            guard changes.password?.isEmpty == false else {
                throw ValidationError("No password was typed. Nothing was changed.")
            }
        } else if askPassword {
            changes.password = try SecretInput.newPassword(noTerminal: noTerminal)
        }
    }
}

/// Says which login was written, without anything secret.
private func report(_ response: CommandResponse) throws {
    guard case .saved(let id, let changed) = response else { throw AppConnection.unexpectedAnswer() }
    do {
        try Output.write(id.uuidString)
    } catch {
        // Exit code 1 alone would read as "not saved".
        throw AppConnection.fail("The login is saved, but its identifier could not be written: \(id.uuidString)", code: 1)
    }
    // Without standard error there is nobody to tell.
    try? Output.write(changed ? "Saved. To copy the password: vaultkeep copy \(id.uuidString)"
                          : "Nothing was changed: the login already has these values.",
                      to: .standardError)
}

private let writeDiscussion = """
    Only the identifier of the login is printed. No option takes a secret. Needs VaultKeep running and unlocked, with \
    command-line access turned on, and your approval of the terminal.
    """

struct Add: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Save a new login.",
        discussion: "The password is asked for twice, unless --password-stdin or --generate is given. "
            + writeDiscussion)

    @Option(help: "The title of the login.")
    var title: String

    @Option(help: "The username.")
    var username: String?

    @Option(help: "A website. Can be repeated.")
    var url: [String] = []

    @Option(help: "A tag. Can be repeated.")
    var tag: [String] = []

    @OptionGroup var secrets: SecretOptions

    @Flag(help: "Save it even if the login is already saved.")
    var allowDuplicate = false

    func validate() throws {
        if title.allSatisfy(\.isWhitespace) { throw ValidationError("--title is empty.") }
    }

    func run() throws {
        var changes = LoginChanges(title: title, username: username, urls: url, tags: tag)
        try secrets.read(into: &changes, askPassword: true,
                         noTerminal: "Pass it with --password-stdin, or use --generate.")
        try report(try AppConnection.send(.add(changes, allowDuplicate: allowDuplicate)))
    }
}

struct Edit: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Change fields of a login.",
        discussion: "Only the given fields change, and a replaced password stays in the login's history. "
            + writeDiscussion)

    @OptionGroup var target: LoginArguments

    @Option(help: "A new title.")
    var newTitle: String?

    @Option(help: "A new username. An empty one clears it.")
    var newUsername: String?

    @Option(help: "A website. Can be repeated, and replaces them all. An empty one alone clears them.")
    var url: [String] = []

    @Option(help: "A tag. Can be repeated, and replaces them all. An empty one alone clears them.")
    var tag: [String] = []

    @Flag(help: "Type a new password, which is not shown.")
    var passwordPrompt = false

    @OptionGroup var secrets: SecretOptions

    @Flag(help: "Remove the notes.")
    var clearNotes = false

    @Flag(help: "Remove the one-time-code secret.")
    var clearTotp = false

    func validate() throws {
        if newTitle?.allSatisfy(\.isWhitespace) == true {
            throw ValidationError("--new-title is empty: a title cannot be cleared.")
        }
        if passwordPrompt, secrets.generate || secrets.passwordStdin {
            throw ValidationError("Only one of --password-prompt, --password-stdin and --generate can be given.")
        }
        if clearNotes, secrets.notesStdin {
            throw ValidationError("--clear-notes cannot be combined with --notes-stdin.")
        }
        if clearTotp, secrets.totpStdin {
            throw ValidationError("--clear-totp cannot be combined with --totp-stdin.")
        }
        if newTitle == nil, newUsername == nil, url.isEmpty, tag.isEmpty, !passwordPrompt, !secrets.passwordStdin,
           !secrets.generate, !secrets.totpStdin, !secrets.notesStdin, !clearNotes, !clearTotp {
            throw ValidationError("Nothing to change.")
        }
    }

    func run() throws {
        var changes = LoginChanges(
            title: newTitle, username: newUsername, urls: url.isEmpty ? nil : url, tags: tag.isEmpty ? nil : tag,
            notes: clearNotes ? "" : nil, totpSecret: clearTotp ? "" : nil)
        try secrets.read(into: &changes, askPassword: passwordPrompt,
                         noTerminal: "Pass it with --password-stdin, or use --generate.")
        try report(try AppConnection.send(.edit(target.name, changes)))
    }
}
