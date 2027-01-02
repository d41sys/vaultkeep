import Foundation

/// A login while rows of a file are put into it, one after the other. What it holds at the end is what gets saved, and
/// what a row has that it then lacks is what the user is told. Nothing is ever cleared. Also one that nothing is put
/// into, to look values up in.
struct FilledLogin {
    private(set) var draft: CredentialDraft
    /// The old passwords that rows added, newest first.
    private(set) var addedPasswords: [PasswordHistoryEntry] = []
    /// The title is one a reader made, and gives way to one the file gives.
    private(set) var hasMadeUpTitle = false

    // Kept from row to row: thousands can go into one login, and each would look at all that the others brought.
    private var urls: Set<ExactText>, tags: Set<String>
    private var fields: FieldIndex
    /// Made when first asked for: few logins are.
    private var sites: Sites?
    private(set) var history: [PasswordHistoryEntry]

    /// A saved login.
    init(_ login: Credential) { self.init(CredentialDraft(login), history: login.passwordHistory) }

    /// A new login, made of `row`.
    init(new row: ImportPreview.Addition) {
        self.init(row.draft, history: [])
        hasMadeUpTitle = row.madeUpTitle
    }

    init(_ draft: CredentialDraft, history: [PasswordHistoryEntry]) {
        self.draft = draft
        urls = Set(draft.urls.addresses.map(ExactText.init))
        tags = Set(draft.tags)
        fields = FieldIndex(draft.customFields)
        self.history = history
    }

    /// The fields of `row` whose value this login does not have. Skipping the row loses nothing if there are none.
    /// Another title alone does not count, unless the title is what tells such a row apart: `titleCounts`, or
    /// `isKnownByTitle`.
    func lacks(_ row: CredentialDraft, titleCounts: Bool = false) -> [ImportField] {
        missing(row, titleCounts: titleCounts, isURLHeld: holds(address:), areFieldsHeld: { $0.allSatisfy(holds) })
    }

    /// Whether this login has all of `row` but for what it refuses: http addresses, and what is over a limit.
    mutating func lacksOnlyRefused(of row: ImportPreview.Addition) -> Bool {
        let new = row.compared
        var refused: Set<String> = []
        for url in new.urls where !holds(address: url) && bars(url) { refused.insert(url) }
        return missing(new, titleCounts: false, isURLHeld: { holds(address: $0) || refused.contains($0) },
                       areFieldsHeld: { draft.customFields.count >= LoginImport.fieldLimit || $0.allSatisfy(holds) }).isEmpty
            && (history.count >= Credential.historyLimit || holds(row.history))
    }

    private func missing(_ row: CredentialDraft, titleCounts: Bool, isURLHeld: (String) -> Bool,
                         areFieldsHeld: ([CustomField]) -> Bool) -> [ImportField] {
        var list: [ImportField] = []
        if titleCounts || row.isKnownByTitle, !row.title.isEmpty, row.title != draft.title {
            list.append(.title)
        }
        if !row.urls.allSatisfy(isURLHeld) { list.append(.url) }
        // By bytes: Swift takes two spellings of an accented letter for the same, a website does not.
        if !row.username.isEmpty, !row.username.hasSameBytes(as: draft.username) { list.append(.username) }
        if !row.password.isEmpty, !row.password.hasSameBytes(as: draft.password) { list.append(.password) }
        // An update that kept the saved code added the row's as a secret field.
        if !row.totpSecret.isEmpty, !row.totpSecret.isSameCode(as: draft.totpSecret),
           draft.totpSecret.isEmpty || !draft.holdsSetAside(row.totpSecret) {
            list.append(.totp)
        }
        if !draft.notes.holdsNotes(row.notes) { list.append(.notes) }
        if row.kind == .card { list += ImportField.ofCard.filter { !draft.card.holds($0, of: row.card) } }
        if !areFieldsHeld(row.customFields) { list.append(.customFields) }
        if !row.tags.allSatisfy(tags.contains) { list.append(.tags) }
        if row.favorite, !draft.favorite { list.append(.favorite) }
        return list
    }

    func hasAny(of urls: [String]) -> Bool { urls.contains(where: holds(address:)) }

    private func holds(address: String) -> Bool { urls.contains(ExactText(address)) }

    /// Whether these passwords are the login's: its own or one of its history.
    func holds(_ old: [PasswordHistoryEntry]) -> Bool { old.allSatisfy(holds) }

    private func holds(_ old: PasswordHistoryEntry) -> Bool {
        old.password.hasSameBytes(as: draft.password) || history.contains { $0.password.hasSameBytes(as: old.password) }
    }

    /// Whether `row` only adds to this login: nothing that both have differs.
    func agrees(with row: ImportPreview.Addition) -> Bool {
        let row = row.compared, isCard = row.isCard
        guard row.username.isEmpty || draft.username.isEmpty || row.username.hasSameBytes(as: draft.username),
              row.password.isEmpty || draft.password.isEmpty || row.password.hasSameBytes(as: draft.password),
              !row.isOtherCode(than: draft.totpSecret) || draft.holdsSetAside(row.totpSecret),
              draft.notes.isEmpty || draft.notes.holdsNotes(row.notes),
              row.kind != .card || ImportField.ofCard.allSatisfy({ $0.ofCard.map { draft.card[keyPath: $0].isEmpty } == true || draft.card.holds($0, of: row.card) })
        else { return false }
        // The title counts where it is what tells the row apart.
        if row.isKnownByTitle, !row.title.isEmpty, !draft.title.isEmpty, !hasMadeUpTitle, row.title != draft.title {
            return false
        }
        // So do the custom fields of two items that have no username and password.
        return !isCard || row.customFields.allSatisfy { !fields.hasName($0.name) || holds($0) }
    }

    /// Fills empty fields and adds what is missing. With `replacing`, the username, password, notes and one-time code of
    /// `row` take the place of others, which are kept in secret custom fields; a password goes to the history when the
    /// login is saved. Without it they stand beside them.
    mutating func take(_ row: ImportPreview.Addition, replacing: Bool = false) {
        let new = row.draft
        if draft.title.isEmpty {
            (draft.title, hasMadeUpTitle) = (new.title, row.madeUpTitle)
        } else if hasMadeUpTitle, let title = row.title {
            (draft.title, hasMadeUpTitle) = (title, false)
        }
        if !new.username.isEmpty, !new.username.hasSameBytes(as: draft.username) {
            setAside("Previous username", draft.username)
            draft.username = new.username
        }
        if !new.password.isEmpty { draft.password = new.password }
        if draft.totpSecret.isEmpty {
            draft.totpSecret = new.totpSecret
        } else if new.isOtherCode(than: draft.totpSecret) {
            if replacing {
                setAside("Previous one-time code secret", draft.totpSecret)
                draft.totpSecret = new.totpSecret
            } else if !draft.holdsSetAside(new.totpSecret) {
                add(new.secretAsField)
            }
        }
        if !draft.notes.holdsNotes(new.notes) {
            if replacing {
                setAside("Previous notes", draft.notes)
                draft.notes = new.notes
            } else {
                draft.notes = draft.notes.isEmpty ? new.notes : draft.notes + "\n\n" + new.notes
            }
        }
        for field in ImportField.ofCard where new.kind == .card && !draft.card.holds(field, of: new.card) {
            guard let path = field.ofCard else { continue }
            if replacing { setAside("Previous \(CardDetails.names[field] ?? "")", draft.card[keyPath: path]) }
            draft.card[keyPath: path] = new.card[keyPath: path]
        }
        // All of a row's addresses are looked at as one: its https one does not bar its http one.
        var urlsToAdd: [String] = []
        for url in new.urls where !holds(address: url) && !bars(url) { urlsToAdd.append(url) }
        for url in urlsToAdd where urls.insert(ExactText(url)).inserted {
            draft.urls.append(url)
            sites?.insert(url)
        }
        for tag in new.tags where tags.insert(tag).inserted { draft.tags.append(tag) }
        if new.favorite { draft.favorite = true }
        for field in new.customFields where draft.customFields.count < LoginImport.fieldLimit { add(field) }
    }

    /// Adds old passwords to the free places of the history, those of the first row first. Called once every row is
    /// taken: the login's own password needs no place.
    mutating func remember(_ rows: [ImportPreview.Addition], replacingPasswordOf login: Credential? = nil,
                           check: () throws -> Void) rethrows {
        if let login, !login.password.value.isEmpty, !login.password.value.hasSameBytes(as: draft.password) {
            history = login.historyAfterReplacingPassword()
        }
        for row in rows {
            try check()
            for old in row.history where history.count < Credential.historyLimit && !holds(old) {
                history.append(old)
                addedPasswords.append(old)
            }
        }
        addedPasswords.sort { $0.stamp > $1.stamp }
    }

    /// What this login does not have of `row`, which it took, but for the title.
    func leftOut(of row: ImportPreview.Addition) -> [Omission.What] {
        var list = row.draft.urls.filter { !holds(address: $0) }.map { Omission.What.address($0) }
        let old = row.history.count { !holds($0) }
        if old > 0 { list.append(.oldPasswords(old)) }
        var fields = row.draft.customFields.count { !holds($0) }
        if let joined = row.joinedFields, !holds(joined.field) { fields += joined.count - 1 }
        if fields > 0 { list.append(.fields(fields)) }
        return list
    }

    /// The old passwords of `rows` that this login does not have.
    func missingPasswords(of rows: [ImportPreview.Addition], check: () throws -> Void) rethrows -> Set<[UInt8]> {
        var missing: Set<[UInt8]> = []
        for row in rows {
            try check()
            for old in row.history where !holds(old) { missing.insert(Array(old.password.utf8)) }
        }
        return missing
    }

    private func holds(_ field: CustomField) -> Bool { fields.holds(field) || fields.holdsOriginal(of: field) }

    private mutating func setAside(_ name: String, _ value: String) {
        if !value.isEmpty { add(CustomField(name: name, value: value, isSecret: true)) }
    }

    private mutating func add(_ field: CustomField) {
        if !fields.holdsOriginal(of: field), let new = fields.insert(field) { draft.customFields.append(new) }
    }

    /// `CredentialDraft.mustNotRemember`, for a login of any size: an http address, if there is an https one and no saved
    /// address covers it.
    private mutating func bars(_ url: String) -> Bool {
        guard let site = URLMatcher.site(url), !site.isSecure else { return false }
        if sites == nil {
            sites = Sites()
            for url in urls { sites?.insert(url.text) }
        }
        return sites?.bars(site) == true
    }

    /// The addresses, by what decides which others are kept out.
    private struct Sites {
        private var hasSecure = false
        /// The ports of the http addresses of each host. An address covers those of its host, and of the hosts under
        /// it, with the same port: `URLMatcher.match`.
        private var openPorts: [String: Set<Int?>] = [:]

        mutating func insert(_ url: String) {
            guard let site = URLMatcher.site(url) else { return }
            if site.isSecure { hasSecure = true } else { openPorts[site.host, default: []].insert(site.port) }
        }

        func bars(_ site: URLMatcher.Site) -> Bool {
            hasSecure && !([site.host] + URLMatcher.parents(of: site.host)).contains { openPorts[$0]?.contains(site.port) == true }
        }
    }
}

extension CredentialDraft {
    /// Without a username and password it is the other values that tell two logins apart. So it is for every secure note
    /// and card.
    var isCard: Bool { username.isEmpty && password.isEmpty }

    /// Whether the title tells this from others: it has no website, or `isCard`. The number of a card does so better.
    var isKnownByTitle: Bool { (urls.isEmpty || isCard) && !hasCardNumber }

    var hasCardNumber: Bool { kind == .card && !CardNumber(card.number).digits.isEmpty }

    /// Makes these values of a file an item of `kind`, as the editor would save it. Returns whether that gave it a title,
    /// which it then always has.
    mutating func become(_ kind: ItemKind) -> Bool {
        self.kind = kind
        guard kind != .login else { return false }
        let isUntitled = title.allSatisfy(\.isWhitespace)
        if isUntitled, kind == .note { title = Self.untitledNote }
        if let clean = try? cleaned(), !clean.title.isEmpty { self = clean } else {
            title = "Card"
            if let clean = try? cleaned() { self = clean }
        }
        return isUntitled
    }
}

extension CardDetails {
    /// Whether this has the value that `other` has for `field`, if that has one. A number is the same however it is
    /// spaced, and an expiry date with two or four digits for the year.
    func holds(_ field: ImportField, of other: CardDetails) -> Bool {
        guard let path = field.ofCard, !other[keyPath: path].isEmpty else { return true }
        if other[keyPath: path].hasSameBytes(as: self[keyPath: path]) { return true }
        return switch field {
        case .cardNumber: CardNumber(other.number) == CardNumber(number)
        case .cardExpiry: other.month != nil && other.month == month
        default: false
        }
    }

    /// The month and the last two digits of the year it expires in, if `expiry` is a date.
    private var month: String? { Self.expiry(expiry).map { "\($0.prefix(3))\($0.suffix(2))" } }

    /// What the values are called in the name of the field that keeps an earlier one.
    static let names: [ImportField: String] = [
        .cardHolder: "name on the card", .cardNumber: "card number", .cardExpiry: "expiry date",
        .cardCode: "security code", .cardPIN: "PIN",
    ]

    /// The expiry date of `text` as a card has it: of `2027-08`, which other programs write, or of `8/27`,
    /// `8/2027` or `8-2027`, also with spaces in it. Nil for what is no month.
    public static func expiry(_ text: String) -> String? {
        let month: Int?, year: Substring, text = text.filter { !$0.isWhitespace }
        if let match = text.wholeMatch(of: /(\d{4})-(\d{2})/) {
            (month, year) = (Int(match.2), match.1)
        } else if let match = text.wholeMatch(of: /(\d{1,2})[\/\-](\d{4}|\d{2})/) {
            (month, year) = (Int(match.1), match.2)
        } else {
            return nil
        }
        guard let month, (1...12).contains(month) else { return nil }
        return String(format: "%02d/", month) + year
    }
}
