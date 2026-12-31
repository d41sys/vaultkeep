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

/// What a column of an import file holds.
public enum ImportField: CaseIterable, Sendable {
    case title, url, username, password, totp, notes
    /// Columns of VaultKeep's own file, which are not assigned by hand.
    case tags, favorite, otherURLs
    /// In VaultKeep's own file, the column of all custom fields. Elsewhere no column is assigned to this: it is the
    /// columns that have no field of their own.
    case customFields
}

/// A program VaultKeep can import from: which of its columns holds what.
public struct ImportSource: Equatable, Sendable {
    public let name: String
    /// The column names, in lower case.
    let columns: [ImportField: String]
    /// The fields whose column some versions of the program do not write.
    let optional: Set<ImportField>

    static let vaultKeep = ImportSource(
        name: "VaultKeep",
        columns: Dictionary(uniqueKeysWithValues: CSVExport.columns.map { ($0.field, $0.name.lowercased()) }),
        optional: [])

    static let chrome = ImportSource(
        name: "Chrome",
        columns: [.title: "name", .url: "url", .username: "username", .password: "password", .notes: "note"],
        optional: [.notes])

    public static let all = [vaultKeep, chrome]

    static func recognise(_ header: [String]) -> (source: ImportSource, positions: [ImportField: Int])? {
        all.lazy.compactMap { source in source.positions(in: header).map { (source, $0) } }.first
    }

    /// Where each field is, or nil if these are not this source's column names: all of them, each once, and no other.
    func positions(in header: [String]) -> [ImportField: Int]? {
        let names = header.map { $0.lowercased() }
        var positions: [ImportField: Int] = [:]
        for (field, name) in columns {
            if let position = names.firstIndex(of: name) {
                positions[field] = position
            } else if !optional.contains(field) {
                return nil
            }
        }
        return positions.count == names.count ? positions : nil
    }
}

/// The logins of a CSV file, read but not yet compared with a vault.
public struct CSVImport: Sendable {
    public static let byteLimit = 20 * 1024 * 1024
    public static let rowLimit = 20_000

    /// Nil if the columns were assigned by hand.
    public let source: ImportSource?
    let rows: [ImportPreview.Addition]
    /// The numbers of the rows that have more or fewer cells than there are columns.
    let unreadable: [Int]
    /// The numbers of the rows whose only values are in columns that are left out.
    let empty: [Int]
    /// The columns whose values are kept in secret custom fields, and those that are not imported.
    let keptColumns: [String], leftOut: [String]
    /// The numbers of the rows whose one-time-code value cannot be used.
    let unusableCodes: [Int]

    public var rowCount: Int { rows.count + unreadable.count + empty.count }

    public init(_ data: Data) throws(ImportError) {
        try self.init(CSVTable(data))
    }

    /// The logins of a file from a known source.
    public init(_ table: CSVTable) throws(ImportError) {
        guard let (source, positions) = ImportSource.recognise(table.columns) else { throw .unknownColumns }
        self.init(table, source: source, positions: positions, keeping: [], leftOut: [])
    }

    /// The logins of a file whose columns were assigned by hand.
    public init(_ table: CSVTable, assignment: ColumnAssignment) throws(ColumnAssignment.Problem) {
        if table.asksAboutFirstRow(assignment) { throw .unconfirmedNames }
        if let problem = assignment.problem { throw problem }
        var positions: [ImportField: Int] = [:], kept: [Int] = [], leftOut: [String] = []
        for (column, use) in assignment.uses.enumerated() {
            switch use {
            case .secretField, .field(.customFields): kept.append(column)
            case .field(let field): positions[field] = column
            case .leftOut: leftOut.append(table.columns[column])
            }
        }
        self.init(table, source: nil, positions: positions, keeping: kept, leftOut: leftOut)
    }

    private init(_ table: CSVTable, source: ImportSource?, positions: [ImportField: Int], keeping kept: [Int],
                 leftOut: [String]) {
        var rows: [ImportPreview.Addition] = [], unreadable: [Int] = [], empty: [Int] = [], unusableCodes: [Int] = []
        var filled: Set<Int> = []
        for record in table.records {
            guard record.cells.count == table.columns.count else {
                unreadable.append(record.number)
                continue
            }
            func value(_ field: ImportField) -> String { positions[field].map { record.cells[$0] } ?? "" }
            // VaultKeep's own file holds logins as they were saved: nothing is made up or judged.
            let isOwn = source == .vaultKeep
            let urls = [value(.url)].addresses
            var draft = CredentialDraft(title: value(.title), urls: urls, username: value(.username),
                                        password: value(.password), notes: value(.notes))
            if !isOwn, draft.title.isEmpty, let host = urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first {
                draft.title = host
            }
            func keep(_ column: Int) {
                draft.customFields.append(.init(name: table.columns[column], value: record.cells[column], isSecret: true))
            }
            for column in kept where !record.cells[column].isEmpty {
                keep(column)
                filled.insert(column)
            }
            if let column = positions[.totp], !record.cells[column].isEmpty {
                if !isOwn, TOTP(record.cells[column]) == nil {
                    keep(column)
                    unusableCodes.append(record.number)
                } else {
                    draft.totpSecret = record.cells[column]
                }
            }
            if isOwn {
                draft.urls += [value(.otherURLs)].addresses
                draft.tags = value(.tags).lines
                draft.favorite = value(.favorite) == "1"
                if let column = positions[.customFields], !record.cells[column].isEmpty {
                    if let fields = try? JSONDecoder().decode([CustomField].self, from: Data(record.cells[column].utf8)) {
                        draft.customFields = fields
                    } else {
                        keep(column)
                        filled.insert(column)
                    }
                }
            }
            guard draft != CredentialDraft() else {
                empty.append(record.number)
                continue
            }
            rows.append(.init(number: record.number, draft: draft))
        }
        self.source = source
        self.rows = rows
        self.unreadable = unreadable
        self.empty = empty
        self.unusableCodes = unusableCodes
        keptColumns = filled.sorted().map { table.columns[$0] }
        self.leftOut = leftOut
    }
}

/// What importing a file into a vault would do.
public struct ImportPreview: Sendable {
    public struct Addition: Sendable {
        public let number: Int
        public let draft: CredentialDraft
    }

    /// A row that the duplicate check matches with a saved login, which it is not the same as.
    public struct Conflict: Identifiable, Sendable {
        public let number: Int
        public let draft: CredentialDraft
        /// The login an update would change.
        public let existing: Credential
        /// What the row has that the login does not.
        public let differences: [ImportField]
        /// False if updating would take from the login what another row of the file has, if a row before this one
        /// already updates it, or if it would not give the login the row's title. The row can then only be added or
        /// skipped.
        public fileprivate(set) var canUpdate = true
        public var id: Int { number }
        /// Whether an update keeps the saved one-time code and adds the row's as a secret field.
        public var setsCodeAside: Bool {
            differences.contains(.totp) && !existing.totpSecret.value.isEmpty
        }

        public var choices: [ConflictChoice] { ConflictChoice.allCases.filter { canUpdate || $0 != .update } }

        /// What is done for `choice`: a row that cannot update is added instead.
        public func allowed(_ choice: ConflictChoice) -> ConflictChoice { choices.contains(choice) ? choice : .add }
    }

    /// Nil if the columns were assigned by hand.
    public let source: ImportSource?
    /// The columns whose values go into secret custom fields, and those that are not imported.
    public let keptColumns: [String], leftOut: [String]
    /// The numbers of the rows whose one-time-code value cannot be used and goes into a secret custom field.
    public let unusableCodes: [Int]
    /// The numbers of the rows whose only values are in columns that are left out.
    public let empty: [Int]
    public fileprivate(set) var added: [Addition] = []
    public fileprivate(set) var conflicts: [Conflict] = []
    /// The numbers of the rows that are skipped because nothing would be lost.
    public fileprivate(set) var alreadySaved: [Int] = []
    /// Of those, the ones that only repeat a row in conflict, by that row's number: they are lost if it is skipped.
    public fileprivate(set) var repeats: [Int: [Int]] = [:]
    public let unreadable: [Int]

    /// Conflicts without a choice are added as new logins.
    public func batch(choices: [Int: ConflictChoice]) -> LoginBatch {
        var batch = LoginBatch(added: added.map(\.draft))
        for conflict in conflicts {
            switch conflict.allowed(choices[conflict.number] ?? .add) {
            case .add: batch.added.append(conflict.draft)
            case .update: batch.updated.append(.init(id: conflict.existing.id, draft: conflict.draft))
            case .skip: break
            }
        }
        return batch
    }

    /// Whether every row would be treated as in `other`.
    public func saysTheSame(as other: ImportPreview) -> Bool {
        added.map(\.number) == other.added.map(\.number) && alreadySaved == other.alreadySaved
            && conflicts.elementsEqual(other.conflicts) {
                $0.number == $1.number && $0.existing.id == $1.existing.id && $0.canUpdate == $1.canUpdate
                    && $0.setsCodeAside == $1.setsCodeAside
            }
    }
}

public enum ConflictChoice: CaseIterable, Sendable {
    case add, update, skip
}

extension CSVImport {
    /// Compares with `logins`, the vault's. Takes them rather than the vault, so that it can run off the main actor.
    public func preview(against logins: [Credential]) -> ImportPreview {
        var preview = ImportPreview(source: source, keptColumns: keptColumns, leftOut: leftOut,
                                    unusableCodes: unusableCodes, empty: empty, unreadable: unreadable)
        var held = HeldValues(), candidates = DuplicateIndex()
        for login in logins {
            held.insert(CredentialDraft(comparing: login), as: .login(login.id))
            candidates.insert(login)
        }
        // The logins that rows of the file have as they are saved now.
        var kept: Set<UUID> = []
        var inConflict: Set<Int> = []
        for row in rows {
            if let holder = held.holder(of: row.draft) {
                preview.alreadySaved.append(row.number)
                switch holder {
                case .login(let id): kept.insert(id)
                case .row(let number):
                    if inConflict.contains(number) { preview.repeats[number, default: []].append(row.number) }
                }
                continue
            }
            // Two logins of VaultKeep's file that look alike were two logins of the vault it came from.
            if source != .vaultKeep { held.insert(row.draft, as: .row(row.number)) }
            // As `UnlockedVault.duplicates(of:)` looks at it; what gets saved stays as the file has it.
            let draft = (try? row.draft.cleaned()) ?? row.draft
            // The username decides before the website: an update writes the row's over the login's.
            let matches = UnlockedVault.byCloseness(
                UnlockedVault.duplicates(of: draft, among: candidates.candidates(for: draft)),
                to: row.draft.username).first?.sorted { $0.precedes($1) } ?? []
            let sameWebsite = matches.first { !Set($0.urls.value.addresses).isDisjoint(with: row.draft.urls) }
            guard let existing = sameWebsite ?? matches.first else {
                preview.added.append(.init(number: row.number, draft: row.draft))
                continue
            }
            inConflict.insert(row.number)
            preview.conflicts.append(.init(number: row.number, draft: row.draft, existing: existing,
                                           differences: CredentialDraft(comparing: existing).lacks(row.draft, titleCounts: false)))
        }
        for index in preview.conflicts.indices {
            let conflict = preview.conflicts[index]
            preview.conflicts[index].canUpdate = !conflict.differences.contains(.title)
                && kept.insert(conflict.existing.id).inserted
        }
        return preview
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
        if !row.urls.allSatisfy(urls.contains) { fields.append(.url) }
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

    private var entries: [(draft: CredentialDraft, holder: Holder)] = []
    private var byPassword: [String: [Int]] = [:], byUsername: [String: [Int]] = [:], byURL: [String: [Int]] = [:]
    private var byTitle: [String: [Int]] = [:]

    mutating func insert(_ draft: CredentialDraft, as holder: Holder) {
        let index = entries.count
        entries.append((draft, holder))
        byPassword[draft.password, default: []].append(index)
        byUsername[draft.username, default: []].append(index)
        byTitle[draft.title, default: []].append(index)
        for url in draft.urls { byURL[url, default: []].append(index) }
    }

    /// The first that has every value of `row`. The vault's logins were put in first.
    func holder(of row: CredentialDraft) -> Holder? {
        // Any of these lists has every entry that could hold the row. The shortest is taken: one password, username or
        // website can be shared by thousands.
        var lists: [[Int]] = row.urls.map { byURL[$0] ?? [] }
        if !row.password.isEmpty { lists.append(byPassword[row.password] ?? []) }
        if !row.username.isEmpty { lists.append(byUsername[row.username] ?? []) }
        // Without either of those the title counts, so that thousands of notes are not each compared with all.
        if row.password.isEmpty, row.username.isEmpty, !row.title.isEmpty { lists.append(byTitle[row.title] ?? []) }
        let indices = lists.min { $0.count < $1.count } ?? Array(entries.indices)
        for index in indices {
            var isFromFile = false
            if case .row = entries[index].holder { isFromFile = true }
            if entries[index].draft.lacks(row, titleCounts: isFromFile).isEmpty { return entries[index].holder }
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
