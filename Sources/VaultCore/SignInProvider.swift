import Foundation

// A login without a password: the user signs in to its website with an account elsewhere ("Sign in with Google").

extension Credential {
    /// The name of the plain custom field that says with what.
    public static let providerFieldName = "Signs in with"

    /// "Google", for a login that says so and has no password. With one, the login is filled like any other.
    public var signInProvider: String? {
        guard kind == .login, password.value.isEmpty else { return nil }
        let field = customFields.value.first {
            !$0.isSecret && $0.name.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(Self.providerFieldName) == .orderedSame
        }
        let provider = field?.value.trimmingCharacters(in: .whitespacesAndNewlines)
        return provider?.isEmpty == false ? provider : nil
    }
}

extension CredentialDraft {
    /// A login for the website `origin` of `host`, where the user signs in with `provider`. `account` may be empty.
    public init(host: String, origin: String, signsInWith provider: String, account: String) {
        self.init(title: host, urls: [origin], username: account.trimmingCharacters(in: .whitespacesAndNewlines),
                  customFields: [CustomField(name: Credential.providerFieldName, value: provider.trimmingCharacters(in: .whitespacesAndNewlines))])
    }
}
