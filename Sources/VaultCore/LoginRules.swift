import Foundation

/// Why a draft cannot be saved.
public enum DraftError: Error {
    case empty
    case invalidTOTP
}

extension CredentialDraft {
    /// The title of a secure note saved without one. Never words of its text: titles are in every list, and the text may
    /// be a recovery phrase.
    public static let untitledNote = "Secure Note"

    /// A new item that starts with the values of `item`. A one-time code belongs to one account, so it stays behind, as
    /// the old passwords do.
    public static func copy(of item: Credential) -> CredentialDraft {
        var draft = CredentialDraft(item)
        if !draft.title.isEmpty { draft.title += " copy" }
        draft.totpSecret = ""
        draft.archived = false
        return draft
    }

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
        if d.kind != .login { d.moveLoginValuesToFields() }
        d.customFields = d.customFields.filter { !trim($0.name).isEmpty || !$0.value.isEmpty }
        if !d.totpSecret.isEmpty, d.totpSecret != trim(savedSecret), TOTP(d.totpSecret) == nil { throw .invalidTOTP }
        if d.title.isEmpty, let host = d.urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first { d.title = host }
        switch d.kind {
        case .login:
            d.card = CardDetails()
            guard !d.title.isEmpty || !d.username.isEmpty || !d.password.isEmpty else { throw .empty }
        case .note:
            d.card = CardDetails()
            if d.title.isEmpty, !trim(d.notes).isEmpty { d.title = Self.untitledNote }
            guard !d.title.isEmpty else { throw .empty }
        case .card:
            d.card = CardDetails(holder: trim(d.card.holder), number: trim(d.card.number), expiry: trim(d.card.expiry),
                                 code: trim(d.card.code), pin: trim(d.card.pin))
            if d.title.isEmpty, !d.card.number.isEmpty { d.title = CardNumber(d.card.number).brand?.name ?? "Card" }
            guard !d.title.isEmpty || !d.card.isEmpty else { throw .empty }
        }
        return d
    }

    /// A secure note or card shows no username, website, password or one-time code, so one that comes with them, from a
    /// file, keeps them as fields.
    private mutating func moveLoginValuesToFields() {
        if !username.isEmpty { add(CustomField(name: "Username", value: username)) }
        for url in urls { add(CustomField(name: "Website", value: url)) }
        if !password.isEmpty { add(CustomField(name: "Password", value: password, isSecret: true)) }
        if !totpSecret.isEmpty { add(CustomField(name: "One-time code secret", value: totpSecret, isSecret: true)) }
        username = ""; urls = []; password = ""; totpSecret = ""
    }

    /// `existing` with this draft's non-empty values written over it; websites, tags, fields and notes are added.
    /// A saved one-time-code secret is never replaced, as no history is kept of it: another one is added as a secret
    /// field. A value of a card that is replaced is kept in one.
    public func applied(to existing: Credential) -> CredentialDraft {
        var d = CredentialDraft(existing)
        if d.title.isEmpty { d.title = title }
        if !username.isEmpty { d.username = username }
        if !password.isEmpty { d.password = password }
        if d.totpSecret.isEmpty { d.totpSecret = totpSecret }
        let saved = Set(d.urls.addresses.map(ExactText.init))
        d.urls += urls.filter { !saved.contains(ExactText($0)) }
        d.tags += tags.filter { !d.tags.contains($0) }
        if favorite { d.favorite = true }
        for field in customFields { d.add(field) }
        if kind == .card {
            for field in ImportField.ofCard where !d.card.holds(field, of: card) {
                guard let path = field.ofCard else { continue }
                let old = d.card[keyPath: path]
                if !old.isEmpty { d.add(CustomField(name: "Previous \(CardDetails.names[field] ?? "")", value: old, isSecret: true)) }
                d.card[keyPath: path] = card[keyPath: path]
            }
        }
        if isOtherCode(than: existing.totpSecret.value), !CredentialDraft(existing).holdsSetAside(totpSecret) { d.add(secretAsField) }
        if !d.notes.holdsNotes(notes) { d.notes = d.notes.isEmpty ? notes : d.notes + "\n\n" + notes }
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

    var secretAsField: CustomField {
        CustomField(name: Self.setAsideName, value: totpSecret, isSecret: true)
    }

    /// `PasteParser` names its fields for a second secret the same.
    private static let setAsideName = "Unused one-time code secret"

    /// Whether a secret field made for a code that was set aside holds `secret`, however it is written.
    func holdsSetAside(_ secret: String) -> Bool {
        codesSetAside.contains { $0.isSameCode(as: secret) }
    }

    var codesSetAside: [String] {
        customFields.filter { $0.isSecret && $0.isNamed(Self.setAsideName) }.map(\.value)
    }

    /// Whether this draft holds anything else than `other`. Unlike `!=` it sees a text in another Unicode spelling.
    public func differs(from other: CredentialDraft) -> Bool {
        self != other || !zip(texts, other.texts).allSatisfy { $0.hasSameBytes(as: $1) }
    }

    /// As many as another draft that is `==` has.
    private var texts: [String] {
        [title, username, password, notes, totpSecret, card.holder, card.number, card.expiry, card.code, card.pin]
            + urls + tags + customFields.flatMap { [$0.name, $0.value] }
    }

    /// Adds the field unless the login has it, also under a numbered name. If another field has its name, it gets a
    /// number, so that each can be asked for by name.
    public mutating func add(_ field: CustomField) {
        var index = FieldIndex(customFields)
        if let new = index.insert(field) { customFields.append(new) }
    }

    /// Whether the login has this field, also under a numbered name. The value is compared by bytes.
    func holds(_ field: CustomField) -> Bool {
        customFields.contains { $0.isSame(as: field) }
    }
}

/// The custom fields of a login that gets many more, one after the other: each would else look at all before it.
struct FieldIndex {
    private var names: Set<String>, byValue: [String: [CustomField]]
    /// The number to try first for a name that is taken. Names are never given back, so all below it stay taken.
    private var numbers: [String: Int] = [:]

    init(_ fields: [CustomField]) {
        names = Set(fields.map(\.name))
        byValue = Dictionary(grouping: fields, by: \.value)
    }

    func hasName(_ name: String) -> Bool { names.contains(name) }

    /// Whether `field` is there, also under a numbered name.
    func holds(_ field: CustomField) -> Bool { byValue[field.value]?.contains { $0.isSame(as: field) } == true }

    /// Whether `field` is one of these as an export had to name it: with a number for the second of one name, and "Field"
    /// for one without a name.
    func holdsOriginal(of field: CustomField) -> Bool {
        byValue[field.value]?.contains { original in
            var original = original
            if original.name.isEmpty { original.name = LoginImport.unnamedField }
            return field.isSame(as: original)
        } == true
    }

    /// The field as the login gets it: with a number if its name is taken. Nil if the login has it.
    mutating func insert(_ field: CustomField) -> CustomField? {
        guard !holds(field) else { return nil }
        var new = field
        if names.contains(field.name) {
            var number = numbers[field.name] ?? 2
            repeat {
                new.name = "\(field.name) \(number)"
                number += 1
            } while names.contains(new.name)
            numbers[field.name] = number
        }
        names.insert(new.name)
        byValue[new.value, default: []].append(new)
        return new
    }
}

extension CustomField {
    /// Whether this is `field`, also under a numbered name. The value comes last: it can be long.
    func isSame(as field: CustomField) -> Bool {
        isSecret == field.isSecret && isNamed(field.name) && value.hasSameBytes(as: field.value)
    }

    /// Whether this is named `base`, or `base` with a number, or with several: "PIN 2" becomes "PIN 2 2" where taken.
    fileprivate func isNamed(_ base: String) -> Bool {
        name == base || name.hasPrefix(base + " ")
            && name.dropFirst(base.count + 1).split(separator: " ", omittingEmptySubsequences: false).allSatisfy { Int($0) != nil }
    }
}

/// A text that only the same bytes are equal to, for sets. Swift takes two Unicode spellings of an accented letter for
/// the same, and a server can have another page at each.
struct ExactText: Hashable {
    let text: String

    init(_ text: String) { self.text = text }

    static func == (a: Self, b: Self) -> Bool { a.text.hasSameBytes(as: b.text) }

    func hash(into hasher: inout Hasher) {
        var text = text
        text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }
}

extension [CustomField] {
    /// Whether both are the same fields in the same order, byte for byte.
    public func hasSameBytes(as other: [CustomField]) -> Bool {
        elementsEqual(other) {
            $0.isSecret == $1.isSecret && $0.name.hasSameBytes(as: $1.name) && $0.value.hasSameBytes(as: $1.value)
        }
    }
}

extension [String] {
    /// Whether both are the same texts in the same order, byte for byte.
    public func hasSameBytes(as other: [String]) -> Bool { elementsEqual(other) { $0.hasSameBytes(as: $1) } }

    /// Adds an address unless it is there, byte for byte.
    mutating func add(address: String) {
        if !contains(where: { $0.hasSameBytes(as: address) }) { append(address) }
    }

    /// The addresses these website values hold: one per line, none blank. An earlier import could save a cell of
    /// several lines as one value. Everything that compares or writes websites of an import or export asks here.
    var addresses: [String] {
        func isBreak(_ scalar: Unicode.Scalar) -> Bool { scalar == "\n" || scalar == "\r" }
        func isBlank(_ text: String) -> Bool { text.allSatisfy(\.isWhitespace) }
        // Nearly always so, and then nothing is copied.
        if allSatisfy({ !$0.unicodeScalars.contains(where: isBreak) && !isBlank($0) }) { return self }
        return flatMap { $0.unicodeScalars.split(whereSeparator: isBreak).map { String($0) } }.filter { !isBlank($0) }
    }

    /// The `addresses` of a file that another program wrote. What is longer than any real one is apart, to be kept as
    /// a field: each is taken apart many times while the file is compared with the vault.
    var importedAddresses: (websites: [String], tooLong: [String]) {
        let all = addresses
        func isTooLong(_ address: String) -> Bool { address.utf8.count > 10_000 }
        // Nearly always so.
        guard all.contains(where: isTooLong) else { return (all, []) }
        return (all.filter { !isTooLong($0) }, all.filter(isTooLong))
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
    /// gets the bytes of a username, password or address.
    public func hasSameBytes(as other: String) -> Bool { utf8.elementsEqual(other.utf8) }

    /// Whether both one-time-code secrets give the same codes. The same secret can be written in several ways.
    func isSameCode(as other: String) -> Bool {
        hasSameBytes(as: other) || TOTP(self).map { $0 == TOTP(other) } == true
    }

    /// Whether these notes are `other`, or contain it as a paragraph of its own, as `applied(to:)` adds it.
    func holdsNotes(_ other: String) -> Bool {
        if other.isEmpty || self == other { return true }
        // Two Unicode spellings of a letter are the same here, as they are to `==`.
        func bytes(_ text: String) -> [UInt8] {
            let isASCII = text.utf8.allSatisfy { $0 < 0x80 }
            return Array("\n\n\(isASCII ? text : text.precomposedStringWithCanonicalMapping)\n\n".utf8)
        }
        return bytes(self).holds(bytes(other))
    }
}

extension [UInt8] {
    /// Whether `part` is in these bytes, each of which is looked at twice at most. `contains` of a string starts over at
    /// every place: with two notes of one letter, 40 KB long, that takes half a minute.
    func holds(_ part: [UInt8]) -> Bool {
        guard !part.isEmpty, part.count <= count else { return part.isEmpty }
        // How much of the start of `part` also ends at each of its places: where to go on after a difference.
        var starts = [Int32](repeating: 0, count: part.count), length = 0
        for index in part.indices.dropFirst() {
            while length > 0, part[index] != part[length] { length = Int(starts[length - 1]) }
            if part[index] == part[length] { length += 1 }
            starts[index] = Int32(length)
        }
        length = 0
        for byte in self {
            while length > 0, byte != part[length] { length = Int(starts[length - 1]) }
            if byte == part[length] { length += 1 }
            if length == part.count { return true }
        }
        return false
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
        // A record gets this flag when it is created, and keeps that stamp until it is removed for good.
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
        if let brand = card.flatMap({ CardNumber($0.number.value).brand }) { return brand.name }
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

    /// Where words are looked for: the title, username, websites and tags, the text of a secure note, and the holder and last
    /// digits of a card.
    var searchedTexts: [String] {
        var texts = [title.value, username.value] + urls.value + tags.value
        if let signInProvider { texts.append(signInProvider) }
        if kind == .note { texts.append(notes.value) }
        if let card { texts += [card.holder.value, CardNumber(card.number.value).lastDigits] }
        return texts
    }

    /// Whether the search finds the item, whatever the case and accents. A blank one finds everything.
    public func matches(_ search: ItemSearch) -> Bool { search.matches(self) }

    public func matches(_ search: String) -> Bool { matches(ItemSearch(search)) }
}
