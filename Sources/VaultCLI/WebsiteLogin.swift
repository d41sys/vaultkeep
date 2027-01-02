import ArgumentParser
import Foundation
import VaultCore

/// The one login of a website, for another program that asks for it: git or Docker.
enum WebsiteLogin {
    /// The https address of `host`, which another program names. Nil if it is no host.
    static func address(of host: some StringProtocol) -> String? {
        guard !host.isEmpty,
              // Anything else could end the host early for one reader of the address and not for another.
              host.allSatisfy({ $0.isLetter || $0.isNumber || ".-:[]".contains($0) }),
              URLMatcher.site("https://\(host)") != nil else { return nil }
        return "https://\(host)"
    }

    /// Every login that fits one of `addresses`, and has `username` if one is given. With the secret if that is one login.
    static func find(for addresses: [String], username: String? = nil) throws -> (logins: [CommandLogin], secret: String?) {
        guard case .loginSecret(let logins, let secret) = try AppConnection.send(.loginSecret(urls: addresses, username: username))
        else { throw AppConnection.unexpectedAnswer() }
        return (logins, secret)
    }
}
