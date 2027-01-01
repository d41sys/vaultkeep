import ArgumentParser
import Foundation
import VaultCore

/// What git asks a credential helper, as lines of `name=value`. See `git help credential`.
struct GitQuestion: Equatable {
    /// The address whose logins fit. Git's path is left out: a login is for a website, not for one repository.
    var url: String
    /// Empty if the address in git has none.
    var username: String

    /// Nil for what gets no answer: another protocol than https, where a password would be readable on its way, and a
    /// host that is none.
    init?(_ text: String) {
        var values: [Substring: Substring] = [:]
        for line in text.split(separator: "\n") {
            guard let equals = line.firstIndex(of: "=") else { continue }
            values[line[..<equals]] = line[line.index(after: equals)...]
        }
        guard values["protocol"] == "https", let url = WebsiteLogin.address(of: values["host"] ?? "") else { return nil }
        self.url = url
        username = String(values["username"] ?? "")
    }
}

struct GitCredential: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "git-credential",
        abstract: "Give git the username and password of a website.",
        discussion: """
            For git's setting credential.helper; git starts it with get, store or erase. For get it reads which website \
            git means and prints the username and the password of the login that fits it, by the rules for filling in \
            Chrome. A custom field named "token" goes before the password. If no login fits, or more than one, it gives \
            none and git asks you. store and erase do nothing: git never changes the vault. Only https is answered. \
            Needs VaultKeep running and unlocked, with command-line access turned on, and your approval of the terminal.
            """)

    @Argument(help: "What git asks for: get, store or erase.")
    var operation: String

    func run() throws {
        // Others that git may have one day are to be passed over in silence.
        guard operation == "get", let question = GitQuestion(try SecretInput.standardInput("question from git")) else { return }
        let all = try WebsiteLogin.all(for: [question.url])
        let logins = question.username.isEmpty ? all : all.filter { $0.username == question.username }
        guard let login = logins.first else { return }
        guard logins.count == 1 else {
            throw AppConnection.fail("More than one login fits \(question.url). Put the username in the address, as in "
                                     + "https://<username>@example.com. They are:", candidates: logins, code: 14)
        }
        let secret = try WebsiteLogin.secret(of: login)
        // A line of its own in a value would be another answer, such as another host.
        guard [secret, login.username].allSatisfy({ !$0.utf8.contains { $0 == 0 || $0 == 10 || $0 == 13 } }) else {
            throw AppConnection.fail("The username or password of “\(login.title)” has more than one line, which git cannot take.", code: 13)
        }
        if !login.username.isEmpty { try Output.write("username=\(login.username)") }
        try Output.write("password=\(secret)")
    }
}
