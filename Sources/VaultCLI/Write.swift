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

    /// What only a login has.
    var isForLogin: Bool { passwordStdin || generate || totpStdin }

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
    func read(into changes: inout LoginChanges, askPassword: Bool) throws {
        // Standard input first: if it fails, nobody has typed a password in vain.
        if totpStdin {
            // Not shown if it is typed.
            let secret = try SecretInput.read("One-time-code secret: ", fromStandardInput: true,
                                              what: "one-time-code secret", noTerminal: "Pipe it to the command.")
            // Trimmed to nothing, it would remove the secret.
            guard !isBlank(secret) else {
                throw ValidationError("No one-time-code secret was given. Nothing was changed.")
            }
            changes.totpSecret = secret
        }
        // Notes are not a secret field, and may have more lines than a prompt takes.
        if notesStdin { changes.notes = try SecretInput.standardInput("note", capacity: 1 << 20) }
        if generate {
            changes.password = try generator.generate()
        } else if passwordStdin, isatty(STDIN_FILENO) == 0 {
            changes.password = try SecretInput.standardInput("password")
        } else if passwordStdin || askPassword {
            // Also `--password-stdin` at a terminal: what is typed there is asked for twice.
            changes.password = try SecretInput.newPassword(
                noTerminal: "Pass it with --password-stdin, or use --generate.")
        }
    }
}

/// The options of `add` and `edit` for a card. Its number, security code and PIN are never arguments: other programs can
/// read those.
struct CardOptions: ParsableArguments {
    @Option(help: "The name on the card. An empty one clears it.")
    var nameOnCard: String?

    @Option(help: "When the card expires, as 08/2027 or 08/27. An empty one clears it.")
    var expiry: String?

    @Flag(help: "Read the number, security code and PIN from standard input, as JSON: {\"number\": \"…\", \"code\": \"…\", \"pin\": \"…\"}.")
    var cardStdin = false

    var isGiven: Bool { nameOnCard != nil || expiry != nil || cardStdin }

    func validate() throws {
        if let expiry, !isBlank(expiry), date == nil {
            throw ValidationError("--expiry is not a month and year, such as 08/2027.")
        }
    }

    private var date: String? { expiry.flatMap { CardDetails.expiry($0.filter { !$0.isWhitespace }) } }

    /// The values that were asked for. With `asks` and nothing on standard input, the secret ones are typed.
    func read(asks: Bool) throws -> CardChanges {
        var changes = CardChanges(holder: nameOnCard, expiry: expiry.map { _ in date ?? "" })
        if cardStdin {
            let wrong = "Standard input is not a JSON object with the texts number, code and pin, of which one is enough."
            let text = try SecretInput.standardInput("card")
            guard let values = try? JSONDecoder().decode([String: String].self, from: Data(text.utf8)), !values.isEmpty
            else { throw ValidationError(wrong) }
            for (name, value) in values {
                switch name {
                case "number": changes.number = value
                case "code": changes.code = value
                case "pin": changes.pin = value
                default: throw ValidationError(wrong)
                }
            }
        } else if asks {
            changes.number = try SecretInput.cardValue("Card number: ", what: "card number")
            changes.code = try SecretInput.cardValue("Security code: ", what: "security code")
            changes.pin = try SecretInput.cardValue("PIN: ", what: "PIN")
        }
        return changes
    }
}

/// Refuses options that do not belong to an item of `kind`.
private func check(_ kind: ItemKind, hasLoginOptions: Bool, hasCardOptions: Bool) throws {
    if kind != .login, hasLoginOptions {
        throw ValidationError("A \(kind == .note ? "secure note" : "card") has no username, website, password or one-time code.")
    }
    if kind != .card, hasCardOptions { throw ValidationError("The options of a card need --kind card.") }
}

/// Whether saving would trim `text` to nothing.
private func isBlank(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

/// Says which item was written, without anything secret.
private func report(_ response: CommandResponse, of kind: ItemKind, _ changes: LoginChanges) throws {
    guard case .saved(let id, let changed) = response else { throw AppConnection.unexpectedAnswer() }
    // A reader that left must not end the program before it says that the login is saved.
    signal(SIGPIPE, SIG_IGN)
    do {
        try Output.write(id.uuidString)
    } catch {
        // Exit code 1 alone would read as "not saved".
        throw AppConnection.fail("The \(kind == .login ? "login" : "item") is saved, but its identifier could not be written: \(id.uuidString)", code: 1)
    }
    let main = switch kind {
    case .login: "password"
    case .note: "text"
    case .card: "number"
    }
    // Without standard error there is nobody to tell.
    try? Output.write(changed ? "Saved. To copy the \(main): vaultkeep copy \(id.uuidString)"
                          : "Nothing was changed: the \(kind == .login ? "login" : "item") already has these values.",
                      to: .standardError)
    if let number = changes.card?.number.map(CardNumber.init), !number.digits.isEmpty, !number.isPlausible {
        try? Output.write("This does not look like a card number. Check it for a typo. It was saved as it is.", to: .standardError)
    }
}

private let writeDiscussion = """
    Only the identifier of the item is printed. No option takes a secret. Needs VaultKeep running and unlocked, with \
    command-line access turned on, and your approval of the terminal.
    """

struct Add: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Save a new login, secure note or card.",
        discussion: "The password of a login is asked for twice, unless --password-stdin or --generate is given. The text of "
            + "a secure note comes from --notes-stdin. The number, security code and PIN of a card are asked for, unless "
            + "--card-stdin is given. " + writeDiscussion)

    @Option(help: "What to save: login, note or card.")
    var kind = ItemKind.login

    @Option(help: "The title of the item.")
    var title: String

    @Option(help: "The username.")
    var username: String?

    @Option(help: "A website. Can be repeated.")
    var url: [String] = []

    @Option(help: "A tag. Can be repeated.")
    var tag: [String] = []

    @OptionGroup var secrets: SecretOptions

    @OptionGroup var card: CardOptions

    @Flag(help: "Save it even if it is already saved.")
    var allowDuplicate = false

    func validate() throws {
        if isBlank(title) { throw ValidationError("--title is empty.") }
        try check(kind, hasLoginOptions: username != nil || !url.isEmpty || secrets.isForLogin, hasCardOptions: card.isGiven)
        if kind == .note, !secrets.notesStdin { throw ValidationError("A secure note needs --notes-stdin.") }
        if card.cardStdin, secrets.notesStdin {
            throw ValidationError("Only one of --card-stdin and --notes-stdin can be given.")
        }
    }

    func run() throws {
        var changes = LoginChanges(title: title, username: username, urls: url.isEmpty ? nil : url, tags: tag)
        try secrets.read(into: &changes, askPassword: kind == .login)
        if kind == .card { changes.card = try card.read(asks: true) }
        try report(try AppConnection.send(.add(changes, kind: kind, allowDuplicate: allowDuplicate)), of: kind, changes)
    }
}

struct Edit: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Change fields of a login, secure note or card.",
        discussion: "Only the given fields change, and a replaced password stays in the login's history. "
            + writeDiscussion)

    @OptionGroup var target: LoginArguments

    @Option(help: "What it is: login, note or card. Without it only a login is found.")
    var kind = ItemKind.login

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

    @OptionGroup var card: CardOptions

    @Flag(help: "Type a new number, security code and PIN of a card, which are not shown. Return alone leaves one as it is.")
    var cardPrompt = false

    @Flag(help: "Remove the notes.")
    var clearNotes = false

    @Flag(help: "Remove the one-time-code secret.")
    var clearTotp = false

    func validate() throws {
        if let newTitle, isBlank(newTitle) {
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
           !secrets.generate, !secrets.totpStdin, !secrets.notesStdin, !clearNotes, !clearTotp, !card.isGiven, !cardPrompt {
            throw ValidationError("Nothing to change.")
        }
        try check(kind, hasLoginOptions: target.username != nil || newUsername != nil || !url.isEmpty || passwordPrompt
                  || clearTotp || secrets.isForLogin, hasCardOptions: card.isGiven || cardPrompt)
        if kind == .note, clearNotes { throw ValidationError("The text of a secure note cannot be cleared.") }
        if card.cardStdin, secrets.notesStdin || cardPrompt {
            throw ValidationError("Only one of --card-stdin, --card-prompt and --notes-stdin can be given.")
        }
    }

    func run() throws {
        var changes = LoginChanges(
            title: newTitle, username: newUsername, urls: url.isEmpty ? nil : url, tags: tag.isEmpty ? nil : tag,
            notes: clearNotes ? "" : nil, totpSecret: clearTotp ? "" : nil)
        try secrets.read(into: &changes, askPassword: passwordPrompt)
        if kind == .card {
            changes.card = try card.read(asks: cardPrompt)
            guard !changes.fields.isEmpty else { throw ValidationError("Nothing was typed. Nothing was changed.") }
        }
        var name = target.name
        name.kind = kind
        try report(try AppConnection.send(.edit(name, changes)), of: kind, changes)
    }
}
