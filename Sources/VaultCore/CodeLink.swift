import Foundation

/// What VaultKeep shows and saves of a set-up link. Any web page can send one, so its names are only ever plain text of
/// a limited length.
extension CodeSetup {
    public var shownIssuer: String? { issuer.flatMap(Self.plain).map(Self.shortened) }
    public var shownAccount: String? { account.flatMap(Self.plain).map(Self.shortened) }

    /// The whole account, as a new login saves it. None if it is too long to be a username.
    var savedAccount: String? {
        account.flatMap(Self.plain).flatMap { $0.unicodeScalars.count > Self.savedLength ? nil : $0 }
    }

    /// The login made for this code, when it belongs to none that is saved.
    public var newLogin: CredentialDraft {
        CredentialDraft(title: shownIssuer ?? shownAccount ?? "One-time code", username: savedAccount ?? "",
                        totpSecret: link)
    }

    private static let shownLength = 80
    /// One character can be made of any number of scalars, so they are limited too.
    private static let shownScalars = 240
    private static let savedLength = 320

    /// Without line breaks, and without the invisible characters that join text or turn its order around.
    private static func plain(_ name: String) -> String? {
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            if !scalar.breaksAName { scalars.append(scalar) }
            else if scalar.properties.generalCategory != .format { scalars.append(" ") }
        }
        let text = String(scalars).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    private static func shortened(_ name: String) -> String {
        let cut = String(String.UnicodeScalarView(name.prefix(shownLength).unicodeScalars.prefix(shownScalars)))
        return cut.unicodeScalars.count < name.unicodeScalars.count ? cut + "…" : name
    }
}

extension Unicode.Scalar {
    /// A control, a line break or an invisible formatting character, such as a direction override: none of them belongs
    /// in a name shown on a line of its own.
    public var breaksAName: Bool {
        switch properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }
}

extension [Credential] {
    /// The logins the code may belong to: those of its service, with its account ahead, or, if none is of the service,
    /// those with its account.
    public func suggested(for code: CodeSetup) -> [Credential] {
        func isOfService(_ login: Credential) -> Bool {
            guard let issuer = code.shownIssuer else { return false }
            let title = login.title.value
            let hosts = login.urls.value.compactMap { URLMatcher.site($0)?.host }
            // A letter or two are in every other name, so they must be all of a title or of a part of an address.
            guard issuer.count > 2 else {
                return isSame(title, issuer)
                    // Not the last part: "ai" is no sign of every address that ends in ".ai".
                    || hosts.contains { $0.split(separator: ".").dropLast().contains { isSame(String($0), issuer) } }
            }
            let service = SearchQuery(issuer)
            return service.matches(title) || hosts.contains { service.matches($0) }
                // "Dropbox Business" is the Dropbox login.
                || title.count > 2 && SearchQuery(title).matches(issuer)
        }
        func hasAccount(_ login: Credential) -> Bool {
            code.savedAccount.map { isSame(login.username.value, $0) } ?? false
        }
        func isSame(_ a: String, _ b: String) -> Bool {
            a.compare(b, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        let ofService = filter(isOfService)
        guard !ofService.isEmpty else { return filter(hasAccount) }
        return ofService.filter(hasAccount) + ofService.filter { !hasAccount($0) }
    }
}
