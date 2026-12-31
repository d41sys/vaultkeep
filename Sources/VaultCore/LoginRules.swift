import Foundation

/// Why a draft cannot be saved.
public enum DraftError: Error {
    case empty
    case invalidTOTP
}

extension CredentialDraft {
    /// Trimmed (the password and notes are kept as they are), empty websites, tags and fields dropped, title
    /// defaulted from the website; throws if nothing to save or the one-time-code secret cannot be computed.
    /// `savedSecret` is the one the login being edited already has: an older version may have saved one that is refused
    /// now, and that must not keep the other fields from being edited.
    public func cleaned(savedSecret: String = "") throws(DraftError) -> CredentialDraft {
        var d = self
        let trim = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines) }
        d.title = trim(d.title)
        d.username = trim(d.username)
        // One tag or website per line, as the CSV export writes them. The command line can give several in one.
        d.urls = d.urls.addresses.map(trim)
        d.totpSecret = trim(d.totpSecret)
        var seen = Set<String>()
        d.tags = d.tags.flatMap(\.lines).map(trim).filter { !$0.isEmpty && seen.insert($0).inserted }
        d.customFields = d.customFields.filter { !trim($0.name).isEmpty || !$0.value.isEmpty }
        if !d.totpSecret.isEmpty, d.totpSecret != trim(savedSecret), TOTP(d.totpSecret) == nil { throw .invalidTOTP }
        if d.title.isEmpty, let host = d.urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first { d.title = host }
        guard !d.title.isEmpty || !d.username.isEmpty || !d.password.isEmpty else { throw .empty }
        return d
    }

    /// `existing` with this draft's non-empty values written over it; websites, tags, fields and notes are added.
    /// A saved one-time-code secret is never replaced, as no history is kept of it: another one is added as a secret
    /// field.
    public func applied(to existing: Credential) -> CredentialDraft {
        var d = CredentialDraft(existing)
        if d.title.isEmpty { d.title = title }
        if !username.isEmpty { d.username = username }
        if !password.isEmpty { d.password = password }
        if d.totpSecret.isEmpty { d.totpSecret = totpSecret }
        let saved = Set(d.urls.addresses)
        d.urls += urls.filter { !saved.contains($0) }
        d.tags += tags.filter { !d.tags.contains($0) }
        if favorite { d.favorite = true }
        for field in customFields { d.add(field) }
        if isOtherCode(than: existing.totpSecret.value), !CredentialDraft(existing).holdsSetAside(totpSecret) { d.add(secretAsField) }
        if !d.notes.holdsNotes(notes) { d.notes = d.notes.isEmpty ? notes : d.notes + "\n\n" + notes }
        return d
    }

    /// This saved login's values after an import completed or updated it with `row`. Nothing is cleared, and a value
    /// that the row replaces is kept in a secret custom field; a password goes to the history when it is saved.
    func taking(_ row: CredentialDraft) -> CredentialDraft {
        var d = self
        func setAside(_ name: String, _ value: String) {
            if !value.isEmpty { d.add(CustomField(name: name, value: value, isSecret: true)) }
        }
        if d.title.isEmpty { d.title = row.title }
        if !row.username.isEmpty, !row.username.hasSameBytes(as: d.username) {
            setAside("Previous username", d.username)
            d.username = row.username
        }
        if !row.password.isEmpty { d.password = row.password }
        if !row.totpSecret.isEmpty, !row.totpSecret.isSameCode(as: d.totpSecret) {
            setAside("Previous one-time code secret", d.totpSecret)
            d.totpSecret = row.totpSecret
        }
        if !d.notes.holdsNotes(row.notes) {
            setAside("Previous notes", d.notes)
            d.notes = row.notes
        }
        let saved = d.urls.addresses
        let held = CredentialDraft(urls: saved)
        d.urls += row.urls.filter { !saved.contains($0) && !held.mustNotRemember($0) }
        d.tags += row.tags.filter { !d.tags.contains($0) }
        if row.favorite { d.favorite = true }
        for field in row.customFields { d.add(field) }
        return d
    }

    /// The new login for a draft read from pasted text, where a word like "enabled" after "2fa:" also reads as a
    /// one-time-code secret: unless the user confirmed it, such a word is no code, and is kept as a secret field
    /// instead.
    public func pastedAsNew() -> CredentialDraft {
        var d = self
        d.isCodeConfirmed = false
        guard hasDoubtfulCode, !isCodeConfirmed else { return d }
        d.totpSecret = ""
        d.add(secretAsField)
        return d
    }

    /// What may have been saved of the same text before: a word is the code or a secret field, depending on what the
    /// user chose then, or both, if an update made the code of a login that had the field. The last one is without the
    /// confirmation.
    var pastedEitherWay: [CredentialDraft] {
        var asCode = self
        asCode.isCodeConfirmed = false
        guard hasDoubtfulCode else { return [asCode] }
        let asField = asCode.pastedAsNew()
        var asBoth = asField
        asBoth.totpSecret = totpSecret
        return [asCode, asBoth, asField]
    }

    /// `applied(to:)` for a draft read from pasted text: a login without a code gets none from a word either.
    public func pasted(over existing: Credential) -> CredentialDraft {
        var d = existing.totpSecret.value.isEmpty ? pastedAsNew() : self
        // Trimmed by `cleaned`, a username the login has with spaces around it must not lose them.
        if existing.username.value.trimmingCharacters(in: .whitespacesAndNewlines).hasSameBytes(as: d.username) { d.username = "" }
        return d.applied(to: existing)
    }

    /// Whether this draft's one-time-code secret, read from pasted text, may be a word that only happens to be base32.
    /// To be taken for a secret it has to be a link, or be as long as the shortest secrets services give out (80 bits)
    /// and have a digit, which all but a few real secrets of that length do and words do not.
    public var hasDoubtfulCode: Bool {
        guard !totpSecret.isEmpty else { return false }
        guard let code = TOTP(totpSecret) else { return true }
        let looksReal = code.secret.count >= 10 && totpSecret.contains(where: \.isNumber)
        return !(TOTP.isOTPAuthLink(totpSecret) || code.isSteam || looksReal)
    }

    /// Whether this draft has a one-time-code secret that gives other codes than `saved`, which is not empty.
    public func isOtherCode(than saved: String) -> Bool {
        !saved.isEmpty && !totpSecret.isEmpty && !totpSecret.isSameCode(as: saved)
    }

    /// Whether saving this draft over a login whose code is now `saved` would lose one that came into the login
    /// after a form opened with `opened`.
    public func losesACode(_ saved: String, arrivedAfter opened: String) -> Bool {
        !saved.isEmpty && !saved.isSameCode(as: opened) && !totpSecret.isSameCode(as: saved)
    }

    private var secretAsField: CustomField {
        CustomField(name: Self.setAsideName, value: totpSecret, isSecret: true)
    }

    /// `PasteParser` names its fields for a second secret the same.
    private static let setAsideName = "Unused one-time code secret"

    /// Whether a secret field made for a code that was set aside holds `secret`, however it is written.
    func holdsSetAside(_ secret: String) -> Bool {
        customFields.contains { $0.isSecret && $0.isNamed(Self.setAsideName) && $0.value.isSameCode(as: secret) }
    }

    /// Whether this draft holds anything else than `other`. Unlike `!=` it sees a username or password in another
    /// Unicode spelling.
    public func differs(from other: CredentialDraft) -> Bool {
        self != other || !username.hasSameBytes(as: other.username) || !password.hasSameBytes(as: other.password)
    }

    /// Adds the field unless the login has it, also under a numbered name. If another field has its name, it gets a
    /// number, so that each can be asked for by name.
    public mutating func add(_ field: CustomField) {
        guard !holds(field) else { return }
        let names = Set(customFields.map(\.name))
        var new = field
        var number = 2
        while names.contains(new.name) { new.name = "\(field.name) \(number)"; number += 1 }
        customFields.append(new)
    }

    /// Whether the login has this field, also under a numbered name. The value is compared by bytes.
    func holds(_ field: CustomField) -> Bool {
        customFields.contains {
            $0.value.hasSameBytes(as: field.value) && $0.isSecret == field.isSecret && $0.isNamed(field.name)
        }
    }
}

private extension CustomField {
    /// Whether this is named `base`, or `base` with a number.
    func isNamed(_ base: String) -> Bool {
        name == base || name.hasPrefix(base + " ") && Int(name.dropFirst(base.count + 1)) != nil
    }
}

extension [String] {
    /// The addresses these website values hold: one per line, none blank. An earlier import could save a cell of
    /// several lines as one value. Everything that compares or writes websites of an import or export asks here.
    var addresses: [String] {
        func isBreak(_ scalar: Unicode.Scalar) -> Bool { scalar == "\n" || scalar == "\r" }
        func isBlank(_ text: String) -> Bool { text.allSatisfy(\.isWhitespace) }
        // Nearly always so, and then nothing is copied.
        if allSatisfy({ !$0.unicodeScalars.contains(where: isBreak) && !isBlank($0) }) { return self }
        return flatMap { $0.unicodeScalars.split(whereSeparator: isBreak).map { String($0) } }.filter { !isBlank($0) }
    }
}

extension String {
    /// This address as a list shows it: whatever stands before an "@" in it, such as a password, is left out.
    public var hidingUserInfo: String {
        let start = range(of: "://")?.upperBound ?? startIndex
        let end = self[start...].firstIndex { "/?#".contains($0) } ?? endIndex
        guard let at = self[start..<end].lastIndex(of: "@") else { return self }
        return String(self[..<start]) + "…" + String(self[at...])
    }

    /// The non-empty parts between line feeds, and no other kind of line break. By scalars: CR and LF together are one
    /// character to Swift.
    var lines: [String] { unicodeScalars.split(separator: "\n").map { String($0) } }

    /// Whether both are the same bytes. `==` also takes two Unicode spellings of a text for the same, but a website
    /// gets the bytes of a username or password.
    public func hasSameBytes(as other: String) -> Bool { utf8.elementsEqual(other.utf8) }

    /// Whether both one-time-code secrets give the same codes. The same secret can be written in several ways.
    func isSameCode(as other: String) -> Bool {
        hasSameBytes(as: other) || TOTP(self).map { $0 == TOTP(other) } == true
    }

    /// Whether these notes are `other`, or contain it as a paragraph of its own, as `applied(to:)` adds it.
    func holdsNotes(_ other: String) -> Bool {
        other.isEmpty || self == other || "\n\n\(self)\n\n".contains("\n\n\(other)\n\n")
    }
}

/// The order of a list of logins: by title, or by a date with the newest first.
public enum LoginOrder: String, CaseIterable, Sendable {
    case title, dateChanged, dateAdded
}

extension [Credential] {
    /// The logins, which come by title, in `order`. The title also settles equal dates.
    public func ordered(by order: LoginOrder) -> [Credential] {
        let date: (Credential) -> Stamp
        switch order {
        case .title: return self
        case .dateChanged: date = \.lastModified
        // A record gets its deletion flag when it is created, and keeps that stamp until it is deleted.
        case .dateAdded: date = \.deleted.stamp
        }
        // The node of a stamp says nothing about time.
        return map { (login: $0, date: date($0)) }
            .sorted { a, b in
                if a.date.millis != b.date.millis { return a.date.millis > b.date.millis }
                if a.date.counter != b.date.counter { return a.date.counter > b.date.counter }
                return a.login.precedes(b.login)
            }
            .map(\.login)
    }
}

extension Credential {
    /// The title, or what stands for one where there is none.
    public var displayTitle: String {
        if !title.value.isEmpty { return title.value }
        if let host = urls.value.lazy.compactMap({ URLMatcher.site($0)?.host }).first { return host }
        return username.value.isEmpty ? "Untitled" : username.value
    }

    /// By title, then username. The identifier settles the rest, or two processes could list the same logins in
    /// different orders.
    func precedes(_ other: Credential) -> Bool {
        for (mine, theirs) in [(title.value, other.title.value), (username.value, other.username.value)] {
            let order = mine.localizedStandardCompare(theirs)
            if order != .orderedSame { return order == .orderedAscending }
        }
        return id.uuidString < other.id.uuidString
    }

    /// Whether every word is in the title, username, websites or tags, whatever the case and accents. A blank query
    /// matches every login.
    public func matches(_ query: SearchQuery) -> Bool {
        query.matches([title.value, username.value] + urls.value + tags.value)
    }

    public func matches(_ query: String) -> Bool { matches(SearchQuery(query)) }
}
