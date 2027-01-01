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

/// The reader of CSV files.
extension LoginImport {
    public static let byteLimit = 20 * 1024 * 1024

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
        var wrongKind: Set<Int> = []
        var filled: Set<Int> = []
        for record in table.records {
            guard record.cells.count == table.columns.count else {
                unreadable.append(record.number)
                continue
            }
            func value(_ field: ImportField) -> String { positions[field].map { record.cells[$0] } ?? "" }
            // VaultKeep's own file holds logins as they were saved: nothing is made up or judged.
            let isOwn = source == .vaultKeep
            let (urls, longURLs) = isOwn ? ([value(.url)].addresses, []) : [value(.url)].importedAddresses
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
        self.wrongKind = wrongKind
    }
}
