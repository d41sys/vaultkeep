import Foundation

/// Why a file is refused as a whole.
public enum ImportError: Error, Equatable, Sendable {
    case tooLarge
    case tooManyRows
    /// Not UTF-8 text.
    case notText
    /// A quote that is never closed, or text after a closing quote.
    case badQuotes(row: Int)
    case empty
    /// Column names and nothing else.
    case noLogins
    /// The column names are not those of a known source, so they have to be assigned by hand.
    case unknownColumns
    /// The first row does not name the columns of a comma-separated file.
    case noHeader
}

/// An attached file of an item, which is not imported.
public struct ImportAttachment: Sendable, Equatable {
    /// The number of the item.
    public let number: Int
    public let file: String
}

/// The logins of a file, read but not yet compared with a vault. Every reader makes one.
public struct LoginImport: Sendable {
    public static let rowLimit = 20_000

    /// The program the file is from; nil if the columns were assigned by hand.
    public let sourceName: String?
    /// VaultKeep's own file, which holds logins as they were saved.
    let isOwnFile: Bool
    let rows: [ImportPreview.Addition]
    /// The numbers of the rows or items that could not be read.
    let unreadable: [Int]
    /// The numbers of the rows whose only values are in columns that are left out, or that have no values at all.
    let empty: [Int]
    /// The columns whose values are kept in secret custom fields, and those that are not imported.
    let keptColumns: [String], leftOut: [String]
    /// The numbers of the rows with a one-time-code value that is kept in a secret custom field, not as the code.
    let unusableCodes: [Int]
    /// What each item is called, by its number. Empty where rows are told apart by their numbers.
    var names: [Int: String] = [:]
    /// The items in the trash, which are left out.
    var trashed = 0
    var attachments: [ImportAttachment] = []
    var isFromOnePassword = false

    public var rowCount: Int { rows.count + unreadable.count + empty.count }
}

/// What importing a file into a vault would do.
public struct ImportPreview: Sendable {
    public struct Addition: Sendable {
        public let number: Int
        public let draft: CredentialDraft
        /// The passwords the login had before, newest first.
        public var history: [PasswordHistoryEntry] = []
    }

    /// A row that the duplicate check matches with a saved login, which it is not the same as.
    public struct Match: Identifiable, Sendable {
        public let number: Int
        public let draft: CredentialDraft
        public var history: [PasswordHistoryEntry] = []
        /// The login an update would change.
        public let existing: Credential
        /// The fields in which the row has what the login does not, and whether it has older passwords besides.
        public let differences: [ImportField]
        public let addsOldPasswords: Bool
        /// The row only adds to the login: nothing that both have differs.
        public let completes: Bool
        /// False if updating would take from the login what another row of the file has, if a row before this one
        /// already updates it, or if it would not give the login the row's title. The row can then only be added or
        /// skipped.
        public fileprivate(set) var canUpdate = true
        public var id: Int { number }
        /// The values of the login that an update moves to secret custom fields.
        public var replaced: [ImportField] {
            var fields: [ImportField] = []
            let username = existing.username.value
            if !username.isEmpty, !draft.username.isEmpty, !draft.username.hasSameBytes(as: username) {
                fields.append(.username)
            }
            if draft.isOtherCode(than: existing.totpSecret.value) { fields.append(.totp) }
            if !existing.notes.value.isEmpty, !existing.notes.value.holdsNotes(draft.notes) { fields.append(.notes) }
            return fields
        }

        public var choices: [ConflictChoice] { ConflictChoice.allCases.filter { canUpdate || $0 != .update } }
        public var defaultChoice: ConflictChoice { completes ? .update : .add }

        /// What is done for `choice`: a row that cannot update is added instead.
        public func allowed(_ choice: ConflictChoice) -> ConflictChoice { choices.contains(choice) ? choice : .add }
    }

    /// The program the file is from; nil if the columns were assigned by hand.
    public let sourceName: String?
    public let isFromOnePassword: Bool
    /// The columns whose values go into secret custom fields, and those that are not imported.
    public let keptColumns: [String], leftOut: [String]
    /// The numbers of the rows with a one-time-code value that goes into a secret custom field.
    public let unusableCodes: [Int]
    /// The numbers of the rows that have nothing to import.
    public let empty: [Int]
    public fileprivate(set) var added: [Addition] = []
    /// The rows that add to a saved login.
    public fileprivate(set) var completions: [Match] = []
    public fileprivate(set) var conflicts: [Match] = []
    /// The numbers of the rows that are skipped because nothing would be lost.
    public fileprivate(set) var alreadySaved: [Int] = []
    /// Of those, the ones that only repeat a row in conflict, by that row's number: they are lost if it is skipped.
    public fileprivate(set) var repeats: [Int: [Int]] = [:]
    /// The numbers of the rows whose http address is not added to a login that has the site with https.
    public fileprivate(set) var insecureAddresses: [Int] = []
    public let unreadable: [Int]
    /// What each item is called, by its number. Empty where rows are told apart by their numbers.
    public let names: [Int: String]
    public let trashed: Int
    public let attachments: [ImportAttachment]

    /// Completions without a choice complete the login; conflicts without one are added as new logins.
    public func batch(choices: [Int: ConflictChoice]) -> LoginBatch {
        var batch = LoginBatch()
        batch.added = added.map { .init(draft: $0.draft, oldPasswords: $0.history) }
        for match in completions + conflicts {
            var update = match.draft
            // A completion replaces nothing: the login can have another code and hold the row's as a secret field.
            if match.completes, update.isOtherCode(than: match.existing.totpSecret.value) { update.totpSecret = "" }
            switch match.allowed(choices[match.number] ?? match.defaultChoice) {
            case .add: batch.added.append(.init(draft: match.draft, oldPasswords: match.history))
            case .update:
                batch.updated.append(.init(id: match.existing.id, draft: update, oldPasswords: match.history))
            case .skip: break
            }
        }
        return batch
    }

    /// Whether every row would be treated as in `other`.
    public func saysTheSame(as other: ImportPreview) -> Bool {
        func same(_ a: Match, _ b: Match) -> Bool {
            a.number == b.number && a.existing.id == b.existing.id && a.canUpdate == b.canUpdate
                && a.differences == b.differences && a.addsOldPasswords == b.addsOldPasswords && a.replaced == b.replaced
        }
        return added.map(\.number) == other.added.map(\.number) && alreadySaved == other.alreadySaved
            && completions.elementsEqual(other.completions, by: same) && conflicts.elementsEqual(other.conflicts, by: same)
    }
}

public enum ConflictChoice: CaseIterable, Sendable {
    case add, update, skip
}

extension LoginImport {
    /// Compares with `logins`, the vault's. Takes them rather than the vault, so that it can run off the main actor.
    public func preview(against logins: [Credential]) -> ImportPreview {
        var preview = ImportPreview(sourceName: sourceName, isFromOnePassword: isFromOnePassword,
                                    keptColumns: keptColumns, leftOut: leftOut, unusableCodes: unusableCodes,
                                    empty: empty, unreadable: unreadable, names: names, trashed: trashed,
                                    attachments: attachments)
        var held = HeldValues(), candidates = DuplicateIndex()
        for login in logins {
            held.insert(CredentialDraft(comparing: login), history: login.passwordHistory, as: .login(login.id))
            candidates.insert(login)
        }
        // The logins that rows of the file have as they are saved now, and those a row completes.
        var kept: Set<UUID> = [], completed: Set<UUID> = []
        var inConflict: Set<Int> = []
        for row in rows {
            if let (holder, saved) = held.holder(of: row) {
                preview.alreadySaved.append(row.number)
                if saved.urls.leavesOut(row.draft.urls) { preview.insecureAddresses.append(row.number) }
                switch holder {
                case .login(let id): kept.insert(id)
                case .row(let number):
                    if inConflict.contains(number) { preview.repeats[number, default: []].append(row.number) }
                }
                continue
            }
            // Two logins of VaultKeep's file that look alike were two logins of the vault it came from.
            if !isOwnFile { held.insert(row.draft, history: row.history, as: .row(row.number)) }
            // As `UnlockedVault.duplicates(of:)` looks at it; what gets saved stays as the file has it.
            let draft = (try? row.draft.cleaned()) ?? row.draft
            // The username decides before the website: an update writes the row's over the login's.
            let matches = UnlockedVault.byCloseness(
                UnlockedVault.duplicates(of: draft, among: candidates.candidates(for: draft)),
                to: row.draft.username).first?.sorted { $0.precedes($1) } ?? []
            let sameWebsite = matches.first { !Set($0.urls.value.addresses).isDisjoint(with: row.draft.urls) }
            guard let existing = sameWebsite ?? matches.first else {
                preview.added.append(row)
                continue
            }
            inConflict.insert(row.number)
            let saved = CredentialDraft(comparing: existing)
            if saved.urls.leavesOut(row.draft.urls) { preview.insecureAddresses.append(row.number) }
            // A login is completed by one row. Which of several logins a row means, only the user can say.
            let completes = matches.count == 1 && saved.isCompleted(by: row.draft) && completed.insert(existing.id).inserted
            let match = ImportPreview.Match(number: row.number, draft: row.draft, history: row.history,
                                            existing: existing,
                                            differences: saved.lacks(row.draft, titleCounts: false),
                                            addsOldPasswords: !saved.holds(row.history, history: existing.passwordHistory),
                                            completes: completes)
            if completes { preview.completions.append(match) } else { preview.conflicts.append(match) }
        }
        for index in preview.conflicts.indices {
            let conflict = preview.conflicts[index]
            preview.conflicts[index].canUpdate = !conflict.differences.contains(.title)
                && !completed.contains(conflict.existing.id) && kept.insert(conflict.existing.id).inserted
        }
        return preview
    }
}

private extension CredentialDraft {
    /// Whether `row` only adds to this saved login: nothing both have differs, and once added the login holds the row.
    func isCompleted(by row: CredentialDraft) -> Bool {
        guard row.username.isEmpty || username.isEmpty || row.username.hasSameBytes(as: username),
              row.password.isEmpty || password.isEmpty || row.password.hasSameBytes(as: password),
              row.totpSecret.isEmpty || totpSecret.isEmpty || row.totpSecret.isSameCode(as: totpSecret)
                || holdsSetAside(row.totpSecret),
              notes.isEmpty || notes.holdsNotes(row.notes)
        else { return false }
        // Without a username and password it is the other values that tell two cards apart.
        if row.username.isEmpty, row.password.isEmpty {
            let fields = Dictionary(grouping: customFields, by: \.name)
            guard row.customFields.allSatisfy({ fields[$0.name] == nil || holds($0) }) else { return false }
        }
        return taking(row).lacks(row, titleCounts: false).isEmpty
    }

    /// Whether these passwords are the login's: its password, one of `history`, or too old for a full history.
    func holds(_ old: [PasswordHistoryEntry], history: [PasswordHistoryEntry]) -> Bool {
        old.allSatisfy { entry in
            entry.password.hasSameBytes(as: password)
                || history.contains { $0.password.hasSameBytes(as: entry.password) }
                || history.count >= Credential.historyLimit && history.last.map { entry.stamp <= $0.stamp } == true
        }
    }
}

private extension CredentialDraft {
    /// The values of a saved login as a row is compared with them.
    init(comparing login: Credential) {
        self.init(login)
        urls = urls.addresses
    }

    /// The fields of `row` whose value this login does not have. Skipping the row loses nothing if there are none.
    /// Another title alone does not count, unless the title is what tells such a row apart: `titleCounts`, or the row
    /// has no website, or neither a username nor a password.
    func lacks(_ row: CredentialDraft, titleCounts: Bool) -> [ImportField] {
        var fields: [ImportField] = []
        if titleCounts || row.urls.isEmpty || row.username.isEmpty && row.password.isEmpty, !row.title.isEmpty,
           row.title != title {
            fields.append(.title)
        }
        if !row.urls.allSatisfy({ urls.contains($0) || urls.hasSecurely($0) }) { fields.append(.url) }
        if !row.username.isEmpty, !row.username.utf8.elementsEqual(username.utf8) { fields.append(.username) }
        // By bytes: Swift takes two spellings of an accented letter for the same, a website does not.
        if !row.password.isEmpty, !row.password.utf8.elementsEqual(password.utf8) { fields.append(.password) }
        // An update that kept the saved code added the row's as a secret field.
        if !row.totpSecret.isEmpty, !row.totpSecret.isSameCode(as: totpSecret),
           totpSecret.isEmpty || !holdsSetAside(row.totpSecret) {
            fields.append(.totp)
        }
        if !notes.holdsNotes(row.notes) { fields.append(.notes) }
        if !row.customFields.allSatisfy(holds) { fields.append(.customFields) }
        if !row.tags.allSatisfy(tags.contains) { fields.append(.tags) }
        if row.favorite, !favorite { fields.append(.favorite) }
        return fields
    }
}

/// The values of the vault's logins and of the rows read so far, found by one of them.
private struct HeldValues {
    enum Holder {
        case login(UUID)
        case row(Int)
    }

    private var entries: [(draft: CredentialDraft, history: [PasswordHistoryEntry], holder: Holder)] = []
    private var byPassword: [String: [Int]] = [:], byUsername: [String: [Int]] = [:], byURL: [String: [Int]] = [:]
    private var byTitle: [String: [Int]] = [:]

    mutating func insert(_ draft: CredentialDraft, history: [PasswordHistoryEntry], as holder: Holder) {
        let index = entries.count
        entries.append((draft, history, holder))
        byPassword[draft.password, default: []].append(index)
        byUsername[draft.username, default: []].append(index)
        byTitle[draft.title, default: []].append(index)
        for url in draft.urls { byURL[url, default: []].append(index) }
    }

    /// The first that has every value of `row`, with what it has. The vault's logins were put in first.
    func holder(of row: ImportPreview.Addition) -> (Holder, CredentialDraft)? {
        let draft = row.draft
        // Any of these lists has every entry that could hold the row. The shortest is taken: one password, username or
        // website can be shared by thousands. An http address can be held by the https one.
        var lists: [[Int]] = draft.urls.filter { !$0.lowercased().hasPrefix("http:") }.map { byURL[$0] ?? [] }
        if !draft.password.isEmpty { lists.append(byPassword[draft.password] ?? []) }
        if !draft.username.isEmpty { lists.append(byUsername[draft.username] ?? []) }
        // Without either of those the title counts, so that thousands of notes are not each compared with all.
        if draft.password.isEmpty, draft.username.isEmpty, !draft.title.isEmpty { lists.append(byTitle[draft.title] ?? []) }
        let indices = lists.min { $0.count < $1.count } ?? Array(entries.indices)
        for index in indices {
            var isFromFile = false
            if case .row = entries[index].holder { isFromFile = true }
            let entry = entries[index]
            if entry.draft.lacks(draft, titleCounts: isFromFile).isEmpty,
               entry.draft.holds(row.history, history: entry.history) {
                return (entry.holder, entry.draft)
            }
        }
        return nil
    }
}

/// Narrows the logins the duplicate check has to look at. It must leave out none the check could match, which compares
/// the username, and then the websites, or without a website the title with the title and the parts of the host.
private struct DuplicateIndex {
    /// By host, and by every domain the host is a subdomain of.
    private var byHost: [String: [Credential]] = [:], bySubdomain: [String: [Credential]] = [:]
    private var byName: [String: [Credential]] = [:]

    mutating func insert(_ login: Credential) {
        let user = login.username.value.usernameKey
        var names: Set<String> = [login.title.value.lowercased()]
        let hosts = Set(login.urls.value.addresses.compactMap { URLMatcher.site($0)?.host })
        var domains: Set<String> = []
        for host in hosts {
            byHost["\(user)\n\(host)", default: []].append(login)
            domains.formUnion(Self.parents(of: host))
            names.insert(host)
            names.formUnion(host.split(separator: ".").dropLast().map(String.init))
        }
        for domain in domains { bySubdomain["\(user)\n\(domain)", default: []].append(login) }
        for name in names { byName["\(user)\n\(name)", default: []].append(login) }
    }

    func candidates(for draft: CredentialDraft) -> [Credential] {
        let user = draft.username.usernameKey
        let hosts = draft.urls.compactMap { URLMatcher.site($0)?.host }
        var found: [UUID: Credential] = [:]
        if hosts.isEmpty {
            let title = draft.title.lowercased()
            let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
            for key in [title, name, URLMatcher.withoutWWW(name)] {
                for login in byName["\(user)\n\(key)"] ?? [] { found[login.id] = login }
            }
        }
        for host in hosts {
            let same = "\(user)\n\(host)"
            var logins = (byHost[same] ?? []) + (bySubdomain[same] ?? [])
            for domain in Self.parents(of: host) { logins += byHost["\(user)\n\(domain)"] ?? [] }
            for login in logins { found[login.id] = login }
        }
        return Array(found.values)
    }

    /// The domains `host` is a subdomain of: "a.b.c" has "b.c" and "c".
    private static func parents(of host: String) -> [String] {
        var labels = host.split(separator: ".")[...], parents: [String] = []
        while labels.count > 1 {
            labels.removeFirst()
            parents.append(labels.joined(separator: "."))
        }
        return parents
    }
}
