import Foundation

/// A comma-separated file with a row of column names, read and not yet given a meaning.
public struct CSVTable: Sendable {
    /// The names of the columns, each one different: a repeated name gets a number, an empty one its position.
    public let columns: [String]
    /// Whether enough of the names are ones VaultKeep knows: all of them, or three. Two can turn up in a login, as in
    /// "Router,user,password".
    /// If not, the first row may be a login, and only the user can tell.
    public let namesAreKnown: Bool
    /// The rows below the names.
    let records: [CSV.Record]

    public init(_ data: Data) throws(ImportError) {
        guard data.count <= LoginImport.byteLimit else { throw .tooLarge }
        // The first row is looked at before the rest, so that a file of another kind is called that, and not one with
        // a broken row.
        var records = try CSV.records(of: data, limit: LoginImport.rowLimit + 1) { header throws(ImportError) in
            guard Self.canBeColumnNames(header) else { throw .noHeader }
        }[...]
        guard let header = records.popFirst()?.cells else { throw .empty }
        guard !records.isEmpty else { throw .noLogins }
        let known = header.count(where: { ColumnAssignment.field(named: $0) != nil })
        namesAreKnown = known >= 3 || known == header.count
        var taken: Set<String> = [], numbers: [String: Int] = [:]
        columns = header.enumerated().map { index, cell in
            let blank = cell.allSatisfy(\.isWhitespace)
            let base = blank ? "Column \(index + 1)" : cell
            var name = base, number = numbers[base] ?? 2
            while !taken.insert(name).inserted {
                name = "\(base) \(number)"
                number += 1
            }
            numbers[base] = number
            return name
        }
        self.records = Array(records)
    }

    /// Whether the user still has to say that the first row names the columns.
    public func asksAboutFirstRow(_ assignment: ColumnAssignment) -> Bool {
        !namesAreKnown && !assignment.firstRowIsNames
    }

    /// The source whose column names these are. Nil if the columns have to be assigned by hand.
    public var source: ImportSource? { ImportSource.recognise(columns)?.source }

    /// What the first rows have in `column`, each on one line and cut short. Rows of another length are not looked at:
    /// their cells may belong to other columns.
    public func samples(of column: Int) -> [String] {
        records.lazy.filter { $0.cells.count == columns.count }.prefix(3).map { record in
            let cell = record.cells[column]
            let line = cell.prefix(60).split(whereSeparator: \.isNewline).joined(separator: " ")
            return cell.dropFirst(60).isEmpty ? line : line + "…"
        }
    }

    /// Whether this first row can name the columns: there is more than one, as a password and a title or website
    /// take two, not more than any program writes, and no cell is a website or an address of a person, which only a login has.
    private static func canBeColumnNames(_ row: [String]) -> Bool {
        (2...1000).contains(row.count) && !row.contains { cell in
            let cell = cell.trimmingCharacters(in: .whitespaces).lowercased()
            return cell.contains("://") || cell.hasPrefix("www.") || cell.wholeMatch(of: /\S+@\S+\.\S+/) != nil
        }
    }
}

/// What is done with one column of a file.
public enum ColumnUse: Hashable, Sendable {
    /// Its values are kept in a secret custom field with the column's name.
    case secretField
    case leftOut
    case field(ImportField)

    /// Whether the screen shows the column's first values. Any value may be a password until the user has said
    /// otherwise.
    public enum Samples: Sendable { case shown, onRequest, hidden }

    public var samples: Samples {
        switch self {
        case .field(.title), .field(.url), .field(.username): .shown
        case .secretField, .leftOut, .field(.notes), .field(.customFields), .field(.tags), .field(.favorite),
             .field(.otherURLs), .field(.kind), .field(.archived), .field(.cardHolder), .field(.cardExpiry): .onRequest
        case .field(.password), .field(.totp), .field(.cardNumber), .field(.cardCode), .field(.cardPIN): .hidden
        }
    }
}

/// What is done with each column of a file, in the order of the columns.
public struct ColumnAssignment: Equatable, Sendable {
    public enum Problem: Error, Equatable, Sendable {
        case twice(ImportField)
        case noPassword
        case noTitleOrWebsite
        /// The user has not said that the first row names the columns, and VaultKeep cannot tell.
        case unconfirmedNames
    }

    public var uses: [ColumnUse]
    /// The user's word for a first row whose names VaultKeep does not know.
    public var firstRowIsNames = false

    public init(uses: [ColumnUse] = []) { self.uses = uses }

    /// Why nothing can be imported with these columns.
    public var problem: Problem? {
        var fields: Set<ImportField> = []
        for case .field(let field) in uses where !fields.insert(field).inserted { return .twice(field) }
        if !fields.contains(.password) { return .noPassword }
        return fields.contains(.title) || fields.contains(.url) ? nil : .noTitleOrWebsite
    }

    /// The names a column of each field often has, in lower case and without spaces, hyphens and underscores. The
    /// first that a file has is preselected.
    private static let commonNames: [(field: ImportField, names: [String])] = [
        (.title, ["title", "name", "accountname", "itemname", "entry", "account"]),
        (.url, ["url", "website", "loginurl", "loginuri", "weburl", "uri", "origin", "hostname", "site", "link"]),
        (.username, ["username", "user", "login", "loginname", "loginusername", "userid", "email", "emailaddress",
                     "benutzername", "usuario", "utilisateur"]),
        (.password, ["password", "loginpassword", "pass", "passwd", "pwd", "kennwort", "passwort", "motdepasse",
                     "contraseña", "senha", "wachtwoord", "mậtkhẩu"]),
        (.totp, ["totp", "otp", "otpauth", "otpsecret", "otpurl", "logintotp", "onetimecode", "onetimepassword",
                 "authenticatorkey"]),
        (.notes, ["notes", "note", "comments", "comment", "memo", "extra"]),
    ]

    private static func key(_ name: String) -> String {
        // Composed, as the names above are written: a file can spell an accented letter as two.
        name.precomposedStringWithCanonicalMapping.lowercased().filter { !$0.isWhitespace && $0 != "-" && $0 != "_" }
    }

    static func field(named name: String) -> ImportField? {
        let key = key(name)
        return commonNames.first { $0.names.contains(key) }?.field
    }

    public init(suggestedFor columns: [String]) {
        let keys = columns.map(Self.key)
        var uses = Array(repeating: ColumnUse.secretField, count: columns.count)
        for (field, names) in Self.commonNames {
            for name in names {
                guard let column = keys.indices.first(where: { keys[$0] == name && uses[$0] == .secretField })
                else { continue }
                uses[column] = .field(field)
                break
            }
        }
        self.uses = uses
    }
}
