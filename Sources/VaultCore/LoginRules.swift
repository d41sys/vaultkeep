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
        d.urls = d.urls.map(trim).filter { !$0.isEmpty }
        d.totpSecret = trim(d.totpSecret)
        var seen = Set<String>()
        d.tags = d.tags.map(trim).filter { !$0.isEmpty && seen.insert($0).inserted }
        d.customFields = d.customFields.filter { !trim($0.name).isEmpty || !$0.value.isEmpty }
        if !d.totpSecret.isEmpty, d.totpSecret != trim(savedSecret), TOTP(d.totpSecret) == nil { throw .invalidTOTP }
        if d.title.isEmpty, let host = d.urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first { d.title = host }
        guard !d.title.isEmpty || !d.username.isEmpty || !d.password.isEmpty else { throw .empty }
        return d
    }

    /// Adds the field unless the login has it, also under a numbered name. If another field has its name, it gets a
    /// number, so that each can be asked for by name.
    public mutating func add(_ field: CustomField) {
        let names = Set(customFields.map(\.name))
        func isNumbered(_ name: String) -> Bool { name.hasPrefix(field.name + " ") && Int(name.dropFirst(field.name.count + 1)) != nil }
        guard !customFields.contains(where: {
            $0.value == field.value && $0.isSecret == field.isSecret && ($0.name == field.name || isNumbered($0.name))
        }) else { return }
        var new = field
        var number = 2
        while names.contains(new.name) { new.name = "\(field.name) \(number)"; number += 1 }
        customFields.append(new)
    }
}

extension Credential {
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
