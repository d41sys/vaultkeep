import ArgumentParser
import Foundation
import VaultCore

/// The one login of a website, for another program that asks for it: git or Docker.
enum WebsiteLogin {
    static let token = "token"

    /// The https address of `host`, which another program names. Nil if it is no host.
    static func address(of host: some StringProtocol) -> String? {
        guard !host.isEmpty,
              // Anything else could end the host early for one reader of the address and not for another.
              host.allSatisfy({ $0.isLetter || $0.isNumber || ".-:[]".contains($0) }),
              URLMatcher.site("https://\(host)") != nil else { return nil }
        return "https://\(host)"
    }

    /// Every login that fits one of `addresses`, by the rules for filling in Chrome.
    static func all(for addresses: [String]) throws -> [CommandLogin] {
        var found: [CommandLogin] = []
        for address in addresses {
            guard case .logins(let logins) = try AppConnection.send(.list(query: nil, url: address, kind: .login))
            else { throw AppConnection.unexpectedAnswer() }
            found += logins.filter { login in !found.contains { $0.id == login.id } }
        }
        return found
    }

    /// The custom field "token" of `login`, or its password if it has none.
    static func secret(of login: CommandLogin) throws -> String {
        // By its identifier, so that another of the same title cannot come in between.
        let name = LoginName(login.id.uuidString)
        guard case .login(let details) = try AppConnection.send(.get(name, reveal: false))
        else { throw AppConnection.unexpectedAnswer() }
        let field = details.custom.contains { $0.name == token } ? LoginField.custom(token) : .password
        switch try AppConnection.send(.values([NamedValue(name, field)])) {
        case .eachValue(let values) where values.count == 1: return values[0]
        case .valueFailed(_, let error): throw AppConnection.fail(error)
        default: throw AppConnection.unexpectedAnswer()
        }
    }
}
