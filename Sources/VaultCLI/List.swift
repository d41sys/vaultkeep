import ArgumentParser
import VaultCore

struct List: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List logins, secure notes and cards, without their secret fields.",
        discussion: """
            Prints one login per line: title, username and website, set apart by tabs. A secure note or card has its \
            kind as a fourth value, and a card the last digits of its number as the second. Needs VaultKeep running and \
            unlocked, with command-line access turned on, and asks you to approve a terminal the first time. With \
            --vault it reads that file instead, with the master password.
            """)

    @OptionGroup var source: SourceOptions

    @Argument(help: "Only items with every word of this text in their title, username, websites or tags, the text of a secure note, or the name on a card and its last digits, with or without accents.")
    var text: String?

    @Option(help: "Only logins that Chrome would offer on this address.")
    var url: String?

    @Option(help: ArgumentHelp("Only items that this kept search of the app finds, by its name. Not with --vault.", valueName: "name"))
    var search: String?

    @Option(help: "Only items of this kind: login, note or card.")
    var kind: ItemKind?

    @Flag(help: "List the archive instead.")
    var archived = false

    @Flag(help: "Print JSON.")
    var json = false

    /// Each kind under a key of its own, so that what reads `logins` gets nothing else.
    private struct Listing: Encodable {
        var logins: [CommandLogin], notes: [CommandLogin], cards: [CommandLogin]
    }

    func validate() throws {
        if let url, URLMatcher.site(url) == nil {
            throw ValidationError("--url needs a web address, such as example.com or https://example.com.")
        }
        if search != nil, source.vault != nil {
            throw ValidationError("--search does not work with --vault: kept searches are in the app and not in the file.")
        }
        if url != nil, let kind, kind != .login { throw ValidationError("--url finds only logins.") }
    }

    func run() throws {
        guard case .logins(let items) = try source.send(.list(query: text, url: url, kind: kind, archived: archived,
                                                              search: search))
        else { throw AppConnection.unexpectedAnswer() }
        if json {
            func all(_ kind: ItemKind) -> [CommandLogin] { items.filter { $0.kind == kind } }
            try Output.json(Listing(logins: all(.login), notes: all(.note), cards: all(.card)))
        } else {
            for item in items {
                try Output.write([item.title, item.lastDigits ?? item.username, item.urls.first ?? ""]
                                 + (item.kind == .login ? [] : [item.kind.rawValue]))
            }
        }
    }
}

extension CommandLogin {
    /// What tells this from a login in use.
    var marks: [String] { (kind == .login ? [] : [kind.rawValue]) + (archived ? ["archived"] : []) }
}
