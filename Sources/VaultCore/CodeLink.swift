import Foundation

/// What VaultKeep shows and saves of a set-up link. Any web page can send one, so its names are only ever plain text of
/// a limited length.
extension CodeSetup {
    public var shownIssuer: String? { issuer.flatMap(Self.plain) }
    public var shownAccount: String? { account.flatMap(Self.plain) }

    /// The login made for this code, when it belongs to none that is saved.
    public var newLogin: CredentialDraft {
        CredentialDraft(title: shownIssuer ?? shownAccount ?? "One-time code", username: shownAccount ?? "",
                        totpSecret: link)
    }

    private static let shownLength = 80

    /// Without line breaks and without the characters that turn the order of the text around.
    private static func plain(_ name: String) -> String? {
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: scalars.append(" ")
            default: scalars.append(scalar.properties.isBidiControl ? " " : scalar)
            }
        }
        let text = String(scalars).trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return text.count > shownLength ? text.prefix(shownLength) + "…" : text
    }
}

extension [Credential] {
    /// The logins the code may belong to: those of its service, with its account ahead, or, if none is of the service,
    /// those with its account.
    public func suggested(for code: CodeSetup) -> [Credential] {
        let service = code.shownIssuer.map(SearchQuery.init)
        func isOfService(_ login: Credential) -> Bool {
            guard let service, let issuer = code.shownIssuer else { return false }
            let title = login.title.value
            return service.matches(title)
                || login.urls.value.contains { URLMatcher.site($0).map { service.matches($0.host) } ?? false }
                // "Dropbox Business" is the Dropbox login; a title of a letter or two is in every name.
                || title.count > 2 && SearchQuery(title).matches(issuer)
        }
        func hasAccount(_ login: Credential) -> Bool {
            guard let account = code.shownAccount else { return false }
            return login.username.value.compare(account, options: [.caseInsensitive, .diacriticInsensitive])
                == .orderedSame
        }
        let ofService = filter(isOfService)
        guard !ofService.isEmpty else { return filter(hasAccount) }
        return ofService.filter(hasAccount) + ofService.filter { !hasAccount($0) }
    }
}
