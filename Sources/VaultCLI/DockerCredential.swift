import ArgumentParser
import Foundation
import VaultCore

struct DockerCredential: ParsableCommand {
    /// Under this name Docker looks for the program that its setting calls "vaultkeep".
    static let programName = "docker-credential-vaultkeep"

    static let configuration = CommandConfiguration(
        commandName: "docker-credential",
        abstract: "Give Docker the username and password of a registry.",
        discussion: """
            For Docker's setting credHelpers. Docker starts \(programName), which is a link to this program, with get, \
            store, erase or list. For get it reads the address of a registry and prints the login that fits it, by the \
            rules for filling in Chrome. A custom field named "token" goes before the password. If no login fits, or more \
            than one, it gives none. store and erase change nothing in the vault. Needs VaultKeep running and unlocked, \
            with command-line access turned on, and your approval of the terminal.
            """)

    @Argument(help: "What Docker asks for: get, store, erase or list.")
    var operation: String

    /// The names are Docker's.
    private struct Answer: Encodable {
        var ServerURL: String
        var Username: String
        var Secret: String
    }

    func run() throws {
        switch operation {
        case "get": try get(try SecretInput.standardInput("address from Docker"))
        // Docker has nobody to ask: without this it would say that the login is saved.
        case "store": throw Self.refuse("VaultKeep does not save logins for Docker. Add the registry as a login in VaultKeep.")
        case "erase": throw Self.refuse("VaultKeep does not remove logins for Docker. Delete the login in VaultKeep.")
        // Docker asks without saying for which registry, and would show what else is in the vault.
        case "list": try Output.write("{}")
        default: throw ValidationError("Docker asks for get, store, erase or list.")
        }
    }

    private func get(_ server: String) throws {
        let addresses = Self.addresses(of: server.trimmingCharacters(in: .whitespaces))
        guard !addresses.isEmpty else { throw Self.notFound("This is not the address of a registry with https.") }
        let logins = try WebsiteLogin.all(for: addresses)
        guard let login = logins.first else { throw Self.notFound("No login in VaultKeep fits \(addresses[0]).") }
        guard logins.count == 1 else {
            throw Self.notFound("More than one login in VaultKeep fits \(addresses[0]), so none was given: "
                                + logins.map(\.username).joined(separator: ", "))
        }
        // Without one Docker would quietly go on as if there were no login.
        guard !login.username.isEmpty else { throw Self.refuse("The login “\(login.title)” has no username, which Docker needs.") }
        try Output.json(Answer(ServerURL: server, Username: login.username, Secret: try WebsiteLogin.secret(of: login)))
    }

    /// The websites whose login is for the registry at `server`, which Docker names with or without https:// and a path.
    private static func addresses(of server: String) -> [String] {
        var rest = server[...]
        if let scheme = server.range(of: "://") {
            guard server[..<scheme.lowerBound].lowercased() == "https" else { return [] }
            rest = server[scheme.upperBound...]
        }
        let host = rest.prefix { $0 != "/" }.lowercased()
        guard let address = WebsiteLogin.address(of: host) else { return [] }
        // Docker Hub still goes by the name of its first registry, where nobody has signed in with a browser.
        guard ["index.docker.io", "registry-1.docker.io", "docker.io"].contains(host) else { return [address] }
        return [address, "https://hub.docker.com", "https://login.docker.com", "https://docker.com"]
    }

    /// Docker reads why on standard output.
    private static func refuse(_ reason: String) -> ExitCode {
        try? Output.write(reason)
        return ExitCode(1)
    }

    /// Docker knows these words, and then goes on without a login, as for a registry that needs none.
    private static func notFound(_ reason: String) -> ExitCode {
        try? Output.write(reason, to: .standardError)
        return refuse("credentials not found in native keychain")
    }
}
