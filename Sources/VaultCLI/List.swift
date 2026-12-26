import ArgumentParser
import VaultCore

struct List: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List logins, without their secret fields.",
        discussion: """
            Prints one login per line: title, username and website, set apart by tabs. Needs VaultKeep running and \
            unlocked, with command-line access turned on, and asks you to approve a terminal the first time. With \
            --vault it reads that file instead, with the master password.
            """)

    @OptionGroup var source: SourceOptions

    @Argument(help: "Only logins with every word of this text in their title, username, websites or tags, with or without accents.")
    var text: String?

    @Option(help: "Only logins that Chrome would offer on this address.")
    var url: String?

    @Flag(help: "Print JSON.")
    var json = false

    func validate() throws {
        if let url, URLMatcher.site(url) == nil {
            throw ValidationError("--url needs a web address, such as example.com or https://example.com.")
        }
    }

    func run() throws {
        guard case .logins(let logins) = try source.send(.list(query: text, url: url))
        else { throw AppConnection.unexpectedAnswer() }
        if json {
            try Output.json(["logins": logins])
        } else {
            for login in logins { try Output.write([login.title, login.username, login.urls.first ?? ""]) }
        }
    }
}
