import Foundation

/// What VaultKeep shows and saves of a set-up link. Any web page can send one, so its names are only ever plain text of
/// a limited length.
extension CodeSetup {
    public var shownIssuer: String? { Self.shown(issuer) }
    public var shownAccount: String? { Self.shown(account) }

    /// The whole account, as a new login saves it. None if it is too long to be a username.
    var savedAccount: String? {
        account.flatMap(Self.plain).flatMap { $0.unicodeScalars.count > Self.savedLength ? nil : $0 }
    }

    /// The login made for this code, when it belongs to none that is saved.
    public var newLogin: CredentialDraft {
        CredentialDraft(title: shownIssuer ?? shownAccount ?? "One-time code", username: savedAccount ?? "",
                        totpSecret: link)
    }

    static func shown(_ name: String?) -> String? { name.flatMap(plain).map(shortened) }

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
        let ofService = filter(code.isOfService)
        guard !ofService.isEmpty else { return filter(code.hasAccount) }
        return ofService.filter(code.hasAccount) + ofService.filter { !code.hasAccount($0) }
    }
}

extension CodeSetup {
    func isOfService(_ login: Credential) -> Bool {
        guard let issuer = shownIssuer else { return false }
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

    /// Unlike `isOfService` by whole words, for a choice nobody is asked about: "Box" is not in "Dropbox".
    func isNamedAfterService(_ login: Credential) -> Bool {
        guard let issuer = shownIssuer else { return false }
        func words(_ text: String) -> [String] {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        func has(_ part: [String], in all: [String]) -> Bool {
            !part.isEmpty && part.count <= all.count
                && (0...all.count - part.count).contains { all[$0..<$0 + part.count].elementsEqual(part) }
        }
        let service = words(issuer), title = words(login.title.value)
        // A letter or two can be a word of any title.
        if issuer.count > 2 ? has(service, in: title) || has(title, in: service) : title == service { return true }
        return login.urls.value.compactMap { URLMatcher.site($0)?.host }.contains { host in
            let parts = words(host)
            // Not the last part alone: "ai" is no sign of every address that ends in ".ai".
            return has(service, in: service.count == 1 ? Array(parts.dropLast()) : parts)
        }
    }

    func hasAccount(_ login: Credential) -> Bool {
        savedAccount.map { isSame(login.username.value, $0) } ?? false
    }

    private func isSame(_ a: String, _ b: String) -> Bool {
        a.compare(b, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }
}
