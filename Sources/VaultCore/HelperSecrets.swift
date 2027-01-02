import Foundation

extension UnlockedVault {
    /// The logins for any of these websites, by the rules for filling in Chrome, and what to sign in with if it is one: the
    /// custom field "token", or the password.
    func loginSecret(for urls: [String], username: String?) throws(CommandError) -> CommandResponse {
        var found: [Credential] = []
        for url in urls {
            found += credentials(matching: url).filter { login in
                login.kind == .login && (username == nil || login.username.value == username)
                    && !found.contains { $0.id == login.id }
            }
        }
        var secret: String?
        if found.count == 1 {
            let login = found[0], token = "token"
            let field = login.customFields.value.contains { $0.name == token } ? LoginField.custom(token) : .password
            secret = try login.values(of: field).joined(separator: "\n")
        }
        return .loginSecret(found.map(CommandLogin.init), secret)
    }

    /// The access key for Amazon Web Services in a login: two custom fields, or the username and password.
    func accessKey(in name: LoginName) throws(CommandError) -> CommandResponse {
        let item = try self.item(name)
        let wanted: [(name: String, other: LoginField)] = [("accesskeyid", .username), ("secretaccesskey", .password)]
        var parts: [String] = []
        for (index, part) in wanted.enumerated() {
            // Also as AWS_ACCESS_KEY_ID and the like.
            let fields = item.customFields.value.map(\.name).filter { field in
                let plain = field.lowercased().filter { $0.isLetter || $0.isNumber }
                return plain == part.name || plain == "aws" + part.name
            }
            guard fields.count < 2 else { return .valueFailed(index, .severalFields) }
            do {
                parts.append(try item.values(of: fields.first.map(LoginField.custom) ?? part.other).joined(separator: "\n"))
            } catch {
                return .valueFailed(index, error)
            }
        }
        return .accessKey(id: parts[0], secret: parts[1])
    }
}
