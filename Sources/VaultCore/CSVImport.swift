import Foundation

/// What a column of an import file holds.
public enum ImportField: CaseIterable, Sendable {
    case title, url, username, password, totp, notes
    /// Columns of VaultKeep's own file, which are not assigned by hand.
    case tags, favorite, otherURLs, kind, archived, cardHolder, cardNumber, cardExpiry, cardCode, cardPIN
    /// In VaultKeep's own file, the column of all custom fields. Elsewhere no column is assigned to this: it is the
    /// columns that have no field of their own.
    case customFields

    /// Where a card has the value of this field; nil for what is no value of a card.
    var ofCard: WritableKeyPath<CardDetails, String>? {
        switch self {
        case .cardHolder: \.holder
        case .cardNumber: \.number
        case .cardExpiry: \.expiry
        case .cardCode: \.code
        case .cardPIN: \.pin
        case .title, .url, .username, .password, .totp, .notes, .tags, .favorite, .otherURLs, .kind, .archived,
             .customFields: nil
        }
    }

    static let ofCard = allCases.filter { $0.ofCard != nil }
}

/// A program VaultKeep can import from: which of its columns holds what.
public struct ImportSource: Equatable, Sendable {
    public let name: String
    /// The column names, in lower case.
    let columns: [ImportField: String]
    /// The fields whose column some versions of the program do not write.
    let optional: Set<ImportField>
    /// Columns without a field of their own, in lower case: those whose values are kept in a custom field, and those with
    /// what the program notes for itself, which are left out. The program always writes them.
    var kept: Set<String> = [], ignored: Set<String> = []

    static let vaultKeep = ImportSource(
        name: "VaultKeep",
        columns: Dictionary(uniqueKeysWithValues: (CSVExport.columns + CSVExport.itemColumns).map {
            ($0.field, $0.name.lowercased())
        }),
        optional: Set(CSVExport.itemColumns.map(\.field)))

    static let chrome = ImportSource(
        name: "Chrome",
        columns: [.title: "name", .url: "url", .username: "username", .password: "password", .notes: "note"],
        optional: [.notes])

    /// Also what Safari exports. Apple describes the columns at
    /// https://developer.apple.com/documentation/SafariServices/importing-data-exported-from-safari
    public static let apple = ImportSource(
        name: "Apple Passwords",
        columns: [.title: "title", .url: "url", .username: "username", .password: "password", .notes: "notes",
                  .totp: "otpauth"],
        optional: [.notes])

    static let firefox = ImportSource(
        name: "Firefox",
        columns: [.url: "url", .username: "username", .password: "password"], optional: [],
        kept: ["httprealm"],
        ignored: ["formactionorigin", "guid", "timecreated", "timelastused", "timepasswordchanged"])

    public static let lastPass = ImportSource(
        name: "LastPass",
        columns: [.url: "url", .username: "username", .password: "password", .totp: "totp", .notes: "extra",
                  .title: "name", .tags: "grouping", .favorite: "fav"],
        optional: [.totp])
    /// What a LastPass file has as the website of a secure note, of a folder with nothing in it, and of a login without
    /// one; and as the folder of an item in none.
    static let lastPassNote = "http://sn", lastPassFolder = "http://group", lastPassNoWebsite = "http://"
    static let lastPassNoFolder = "(none)"
    /// Some exports of LastPass write these for "&", "<", ">" and quotation marks, and others do not. A value can also
    /// have them by itself, so nothing is changed.
    static let htmlEscapes = ["&amp;", "&lt;", "&gt;", "&quot;", "&#39;", "&#039;"]

    public static let all = [vaultKeep, chrome, apple, firefox, lastPass]

    static func recognise(_ header: [String]) -> (source: ImportSource, positions: [ImportField: Int])? {
        all.lazy.compactMap { source in source.positions(in: header).map { (source, $0) } }.first
    }

    /// The places in `header` of the columns called `names`.
    func columns(_ names: Set<String>, in header: [String]) -> [Int] {
        header.indices.filter { names.contains(header[$0].lowercased()) }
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
        let others = kept.union(ignored)
        return others.isSubset(of: names) && positions.count + others.count == names.count ? positions : nil
    }
}

/// The reader of CSV files.
extension LoginImport {
    public static let byteLimit = 20 * 1024 * 1024

    public init(_ data: Data) throws(ImportError) {
        try self.init(CSVTable(data))
    }

    /// The logins of a file from a known source.
    public init(_ table: CSVTable) throws(ImportError) {
        guard let (source, positions) = ImportSource.recognise(table.columns) else { throw .unknownColumns }
        self.init(table, source: source, positions: positions, keeping: source.columns(source.kept, in: table.columns),
                  leftOut: source.columns(source.ignored, in: table.columns).map { table.columns[$0] })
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
        var wrongKind: Set<Int> = [], unknown: [Omission] = []
        var filled: Set<Int> = []
        for record in table.records {
            guard record.cells.count == table.columns.count else {
                unreadable.append(record.number)
                continue
            }
            func value(_ field: ImportField) -> String { positions[field].map { record.cells[$0] } ?? "" }
            // VaultKeep's own file holds logins as they were saved: nothing is made up or judged.
            let isOwn = source == .vaultKeep
            let isLastPass = source == .lastPass
            let isNote = isLastPass && value(.url) == ImportSource.lastPassNote
            // A folder in a folder is written `Work\Servers`. A KeePass file gives such a path as one tag too.
            let folder = !isLastPass || value(.tags) == ImportSource.lastPassNoFolder
                ? "" : value(.tags).replacing("\\", with: "/")
            let hasLogin = [.username, .password, .totp].contains { !value($0).isEmpty }
            if isLastPass, value(.url) == ImportSource.lastPassFolder, !hasLogin, value(.notes).isEmpty {
                unknown.append(.init(record.number, .folder(folder.isEmpty ? value(.title) : folder, trashed: false)))
                continue
            }
            let hasNoWebsite = isLastPass && [ImportSource.lastPassNote, ImportSource.lastPassFolder,
                                              ImportSource.lastPassNoWebsite].contains(value(.url))
            let (urls, longURLs) = isOwn ? ([value(.url)].addresses, []) : hasNoWebsite ? ([], []) : [value(.url)].importedAddresses
            var draft = CredentialDraft(title: value(.title), urls: urls, username: value(.username),
                                        password: value(.password), notes: value(.notes))
            draft.customFields = longURLs.map { CustomField(name: "Website", value: $0) }
            var madeUpTitle = false
            if !isOwn, draft.title.isEmpty, let host = urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first {
                (draft.title, madeUpTitle) = (host, true)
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
            // A folder or a mark alone is no item.
            if isLastPass, draft != CredentialDraft() {
                if !folder.isEmpty { draft.tags = [folder] }
                draft.favorite = value(.favorite) == "1"
                // With a password or a code it is more than a note can hold.
                if isNote, !hasLogin { madeUpTitle = draft.become(.note) }
                if record.cells.contains(where: { cell in ImportSource.htmlEscapes.contains { cell.contains($0) } }) {
                    unknown.append(.init(record.number, .htmlEscape))
                }
            }
            if isOwn {
                // A kind that a later version may write is not guessed at.
                guard let kind = value(.kind).isEmpty ? .login : ItemKind(rawValue: value(.kind)) else {
                    unreadable.append(record.number)
                    wrongKind.insert(record.number)
                    continue
                }
                draft.archived = value(.archived) == "1"
                var card = CardDetails()
                for field in ImportField.ofCard { if let path = field.ofCard { card[keyPath: path] = value(field) } }
                guard kind == .card || card.isEmpty else {
                    unreadable.append(record.number)
                    wrongKind.insert(record.number)
                    continue
                }
                draft.card = card
                if draft != CredentialDraft(archived: draft.archived) { madeUpTitle = draft.become(kind) }
            }
            guard draft != CredentialDraft(archived: draft.archived) else {
                empty.append(record.number)
                continue
            }
            rows.append(.init(number: record.number, draft: draft, madeUpTitle: madeUpTitle))
        }
        self.init(sourceName: source?.name, isOwnFile: source == .vaultKeep, rows: rows, unreadable: unreadable,
                  empty: empty, keptColumns: filled.sorted().map { table.columns[$0] }, leftOut: leftOut,
                  unusableCodes: unusableCodes)
        (self.wrongKind, self.unknown) = (wrongKind, unknown)
    }
}
