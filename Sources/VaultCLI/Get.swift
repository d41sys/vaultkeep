import ArgumentParser
import Foundation
import VaultCore

/// The arguments that name one login.
struct LoginArguments: ParsableArguments {
    @Argument(help: "The full title of the login, ignoring case, or its identifier.")
    var login: String

    @Option(help: "Only the login with this username.")
    var username: String?

    var name: LoginName { LoginName(login, username: username) }

    func validate() throws {
        if login.isEmpty { throw ValidationError("<login> is empty.") }
    }
}

extension LoginField: ExpressibleByArgument {
    public init?(argument: String) { self.init(argument) }

    /// The names `--field` takes.
    static let names = "title, username, password, urls, notes, tags, totp (the current code), totp-secret "
        + "or custom:<name>"
}

struct Get: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show one login, or print one of its fields.",
        discussion: """
            Secret fields and the current one-time code are hidden unless --reveal is given. --field prints the \
            value alone, secret or not; a list prints one value per line. Needs VaultKeep running and unlocked, \
            with command-line access turned on, and your approval of the terminal. With --vault it reads that file \
            instead, with the master password.
            """)

    @OptionGroup var target: LoginArguments

    @OptionGroup var source: SourceOptions

    @Option(help: "Print only this field: \(LoginField.names).")
    var field: LoginField?

    @Flag(help: "Show secret fields and the current one-time code.")
    var reveal = false

    @Flag(help: "Print JSON.")
    var json = false

    func validate() throws {
        if json, field != nil { throw ValidationError("--json cannot be combined with --field.") }
    }

    func run() throws {
        if let field {
            guard case .values(let values) = try source.send(.field(target.name, field))
            else { throw AppConnection.unexpectedAnswer() }
            for value in values { try Output.value(value) }
        } else {
            guard case .login(let login) = try source.send(.get(target.name, reveal: reveal))
            else { throw AppConnection.unexpectedAnswer() }
            try Self.show(login, json: json)
        }
    }

    static func show(_ login: LoginDetails, json: Bool) throws {
        if json { return try Output.json(login) }

        /// Nothing for a field the login does not have.
        func line(_ name: String, _ value: String?) throws {
            if login.hidden.contains(name) {
                try Output.write("\(name): (hidden)")
            } else if let value, !value.isEmpty {
                try Output.write("\(name): \(value)")
            }
        }
        try line("id", login.id.uuidString)
        try line("title", login.title)
        try line("username", login.username)
        for url in login.urls { try line("urls", url) }
        for tag in login.tags { try line("tags", tag) }
        try line("password", login.password)
        try line("totp", login.totp)
        try line("totp-secret", login.totpSecret)
        for field in login.custom { try Output.write("custom:\(field.name): \(field.value ?? "(hidden)")") }
        // Last, so that no line of them can pass for another field.
        if !login.notes.isEmpty {
            try Output.write("notes:")
            try Output.value(login.notes)
        }
    }
}

struct Totp: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Print the current one-time code of a login.",
        discussion: """
            The code goes to standard output, and how long it is still valid to standard error. Needs VaultKeep \
            running and unlocked, with command-line access turned on, and your approval of the terminal. With \
            --vault it reads that file instead, with the master password.
            """)

    @OptionGroup var target: LoginArguments

    @OptionGroup var source: SourceOptions

    @Flag(help: "Print JSON.")
    var json = false

    func run() throws {
        guard case .code(let code) = try source.send(.totp(target.name))
        else { throw AppConnection.unexpectedAnswer() }
        try Self.show(code, json: json)
    }

    static func show(_ code: LoginCode, json: Bool) throws {
        if json { return try Output.json(code) }
        try Output.write(code.code)
        // Without standard error there is nobody to tell.
        try? Output.write("Seconds left: \(code.remaining)", to: .standardError)
    }
}
