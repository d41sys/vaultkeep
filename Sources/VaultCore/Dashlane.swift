import Foundation

/// Why a Dashlane export is refused as a whole. `file` is the name of a CSV file in the ZIP file.
public enum DashlaneFileError: Error, Equatable, Sendable {
    /// A `.dash` file, or a ZIP file with a password.
    case encrypted
    case damaged(file: String)
    case notText(file: String)
    case badQuotes(file: String, row: Int)
    /// The file has the name of one of Dashlane's, but not its columns.
    case unknownColumns(file: String)
    case noItems
    case tooLarge(file: String)
    case tooManyItems
}

/// One of the CSV files in a Dashlane export, in the order in which they are read.
enum DashlaneFile: String, CaseIterable {
    case credentials, secureNotes = "securenotes", payments, ids, personalInfo

    var name: String { rawValue + ".csv" }

    /// By the last part of a path in a ZIP file, in capitals or not.
    init?(path: String) {
        let name = path[Self.folder(of: path).endIndex...].lowercased()
        guard let file = Self.allCases.first(where: { $0.name.lowercased() == name }) else { return nil }
        self = file
    }

    /// The start of a path up to its last part. Some programs for Windows write `\` between the parts.
    static func folder(of path: String) -> Substring {
        path[..<(path.lastIndex { $0 == "/" || $0 == "\\" }.map(path.index(after:)) ?? path.startIndex)]
    }

    /// By the names of its columns, for a file taken out of the ZIP file.
    init?(columns: [String]) {
        let columns = Set(columns.map { $0.lowercased() })
        // Secure notes have no column of their own: they are known by having no other.
        if columns.isSuperset(of: ["title", "note"]), columns.isSubset(of: ["title", "note", "category"]) {
            self = .secureNotes
            return
        }
        let own: [(file: Self, columns: Set<String>)] = [
            (.credentials, ["username2", "password"]), (.payments, ["type", "cc_number", "routing_number"]),
            (.ids, ["type", "number", "place_of_issue"]), (.personalInfo, ["type", "first_name", "item_name"]),
        ]
        guard let file = own.first(where: { $0.columns.isSubset(of: columns) })?.file else { return nil }
        self = file
    }

    /// The column without which a file of this name is not Dashlane's.
    var mainColumn: String {
        switch self {
        case .credentials: "password"
        case .secureNotes: "note"
        case .payments, .ids, .personalInfo: "type"
        }
    }

    /// The known columns, in lower case, with what a custom field with the value is called.
    var columns: [String: String] {
        switch self {
        case .credentials:
            ["title": "Title", "username": "Username", "username2": "Second username", "username3": "Third username",
             "password": "Password", "note": "Note", "url": "Website", "category": "Category",
             // The newer name and the older one.
             "otpurl": "One-time code", "otpsecret": "One-time code"]
        case .secureNotes: ["title": "Title", "note": "Note", "category": "Category"]
        case .payments:
            ["type": "Type", "name": "Name", "account_name": "Account name", "account_holder": "Account holder",
             "cc_number": "Card number", "code": "Security code", "expiration_month": "Expiry month",
             "expiration_year": "Expiry year", "routing_number": "Routing number", "account_number": "Account number",
             "country": "Country", "issuing_bank": "Bank", "note": "Note", "category": "Category"]
        case .ids:
            ["type": "Type", "number": "Number", "name": "Name", "issue_date": "Issue date", "expiration_date": "Expiry date",
             "place_of_issue": "Place of issue", "state": "State", "category": "Category"]
        case .personalInfo:
            ["type": "Type", "title": "Form of address", "first_name": "First name", "middle_name": "Middle name",
             "last_name": "Last name", "login": "Username", "date_of_birth": "Date of birth",
             "place_of_birth": "Place of birth", "email": "Email", "email_type": "Kind of email", "item_name": "Item name",
             "phone_number": "Phone", "address": "Address", "country": "Country", "state": "State", "city": "City",
             "zip": "Postal code", "address_recipient": "Recipient", "address_building": "Building",
             "address_apartment": "Apartment", "address_floor": "Floor", "address_door_code": "Door code",
             "job_title": "Job title", "url": "Website", "category": "Category"]
        }
    }

    /// What the `type` column says, as the tag of the secure note it becomes.
    func tag(type: String) -> String? {
        switch (self, type.lowercased()) {
        case (.payments, "bank"): "bank account"
        case (.payments, "paypal"): "PayPal account"
        case (.ids, "card"): "ID card"
        case (.ids, "passport"): "passport"
        case (.ids, "license"): "driver’s license"
        case (.ids, "social_security"): "social security number"
        case (.ids, "tax_number"): "tax number"
        case (.personalInfo, "name"): "identity"
        case (.personalInfo, "email"): "email address"
        case (.personalInfo, "number"): "phone number"
        case (.personalInfo, "address"): "address"
        case (.personalInfo, "company"): "company"
        case (.personalInfo, "website"): "website"
        default: nil
        }
    }

    /// The tag where the type is empty or not known.
    var tag: String {
        switch self {
        case .credentials: "login"
        case .secureNotes: "secure note"
        case .payments: "payment"
        case .ids: "ID"
        case .personalInfo: "personal info"
        }
    }
}

/// The reader of the exports of Dashlane without encryption: a ZIP file with up to five CSV files, or one of these
/// alone. Dashlane describes only how to export
/// (https://support.dashlane.com/hc/en-us/articles/32905278138002-Export-your-Dashlane-data-to-a-CSV); the columns are
/// described at https://pwbuddy.com/export-formats/dashlane, and those it does not list are as open-source importers
/// read them. Not yet confirmed with a real export.
extension LoginImport {
    /// Whether a file that starts like this is the encrypted export, a `.dash` file.
    public static func isDashlaneSecuredExport(_ start: Data) -> Bool {
        start.starts(with: Data("-----".utf8)) && start.prefix(200).range(of: Data("Dashlane Secured Export".utf8)) != nil
    }

    /// Whether `start`, the first 64 bytes of a ZIP file, is of a Dashlane export: the name of its first file tells.
    static func isDashlaneArchive(_ start: Data) -> Bool {
        let start = [UInt8](start)
        guard start.starts(with: [0x50, 0x4B, 0x03, 0x04]), start.count > 30, start[6] & 1 == 0 else { return false }
        let name = start[30...].prefix(Int(start[26]) | Int(start[27]) << 8)
        return switch DashlaneFile(path: String(decoding: name, as: UTF8.self)) {
        case .credentials, .secureNotes, .personalInfo: true
        // Files of other programs can have these names.
        case .payments, .ids, nil: false
        }
    }

    /// The logins of a CSV file from the ZIP file. Nil if its columns are not Dashlane's.
    public init?(dashlane table: CSVTable) {
        guard let file = DashlaneFile(columns: table.columns) else { return nil }
        self.init(dashlane: [(file, table)], outside: [], place: { _, row in "Row \(row)" })
    }

    init(dashlane archive: Data) throws {
        guard let names = try? ZipArchive.names(in: archive, limit: Self.byteLimit),
              // Packed again, the files can be in a folder. All are taken from one: that of the logins, if there are any.
              let first = DashlaneFile.allCases.lazy.compactMap({ file in names.first { DashlaneFile(path: $0) == file } }).first
        else { throw OnePasswordFileError.notAnExport }
        let folder = DashlaneFile.folder(of: first)
        var paths: [DashlaneFile: String] = [:], outside: [Omission] = []
        for name in names {
            if DashlaneFile.folder(of: name) == folder, let file = DashlaneFile(path: name), paths[file] == nil {
                paths[file] = name
            } else if !name.hasSuffix("/"), !name.hasPrefix("__MACOSX/"), !name.hasSuffix(".DS_Store") {
                outside.append(.init(nil, .outsideItems("ZIP file", key: name)))
            }
        }
        var files: [(DashlaneFile, CSVTable)] = [], count = 0
        for file in DashlaneFile.allCases {
            guard let path = paths[file], let table = try Self.table(of: file, at: path, in: archive) else { continue }
            count += table.records.count
            guard count <= Self.rowLimit else { throw DashlaneFileError.tooManyItems }
            files.append((file, table))
        }
        guard !files.isEmpty else { throw DashlaneFileError.noItems }
        self.init(dashlane: files, outside: outside, place: { file, row in "\(file.name), row \(row)" })
    }

    /// Nil if there is no row below the names of the columns.
    private static func table(of file: DashlaneFile, at path: String, in archive: Data) throws(DashlaneFileError) -> CSVTable? {
        let data: Data
        do {
            data = try ZipArchive.file(path, in: archive, limit: byteLimit)
        } catch {
            throw switch error {
            case .damaged, .missing: .damaged(file: file.name)
            case .encrypted: .encrypted
            case .tooLarge: .tooLarge(file: file.name)
            }
        }
        let table: CSVTable
        do {
            table = try CSVTable(data)
        } catch {
            switch error {
            case .empty, .noLogins: return nil
            case .tooLarge: throw .tooLarge(file: file.name)
            case .tooManyRows: throw .tooManyItems
            case .notText: throw .notText(file: file.name)
            case .badQuotes(let row): throw .badQuotes(file: file.name, row: row)
            case .unknownColumns, .noHeader: throw .unknownColumns(file: file.name)
            }
        }
        guard table.columns.contains(where: { $0.lowercased() == file.mainColumn }) else {
            throw .unknownColumns(file: file.name)
        }
        return table
    }

    private init(dashlane files: [(file: DashlaneFile, table: CSVTable)], outside: [Omission],
                 place: (DashlaneFile, Int) -> String) {
        var items: [ImportItem?] = [], places: [String] = [], kept: [String] = [], told: Set<String> = []
        for (file, table) in files {
            var reader = DashlaneReader(file, columns: table.columns)
            for record in table.records {
                places.append(place(file, record.number))
                items.append(record.cells.count == table.columns.count ? reader.item(of: record.cells) : nil)
            }
            kept += reader.kept.sorted().map { table.columns[$0] }.filter { told.insert($0).inserted }
        }
        self.init(items: items, from: .dashlane, outsideItems: outside, places: places, check: {})
        keptColumns = kept
    }
}

/// Makes the items of one file. Every value that has no place in an item becomes a custom field, and that of an unknown
/// column a secret one with the column's name.
private struct DashlaneReader {
    private let file: DashlaneFile
    private let columns: [String]
    /// Where each known column is. A second one of the same name is not known.
    private let positions: [String: Int]
    /// What each column is called in a custom field. Nil for an unknown one.
    private let labels: [String?]
    /// The unknown columns that had a value.
    private(set) var kept: Set<Int> = []

    init(_ file: DashlaneFile, columns: [String]) {
        let known = file.columns
        var positions: [String: Int] = [:], labels: [String?] = []
        for (index, column) in columns.enumerated() {
            let name = column.lowercased()
            if let label = known[name], positions[name] == nil {
                positions[name] = index
                labels.append(label)
            } else {
                labels.append(nil)
            }
        }
        (self.file, self.columns, self.positions, self.labels) = (file, columns, positions, labels)
    }

    /// The values of a row that no part of the item has yet.
    private struct Row {
        let positions: [String: Int]
        var cells: [String]

        func value(_ column: String) -> String { positions[column].map { cells[$0] } ?? "" }

        mutating func take(_ column: String) -> String {
            guard let index = positions[column] else { return "" }
            defer { cells[index] = "" }
            return cells[index]
        }

        /// Empties what Dashlane writes where nothing was chosen.
        mutating func dropPlaceholders() {
            if value("category") == "noCategory" { _ = take("category") }
            if value("country") == "UNIVERSAL" { _ = take("country") }
            for column in ["type", "email_type", "issuing_bank"] where value(column) == "NO_TYPE" || value(column).hasSuffix("-NO_TYPE") {
                _ = take(column)
            }
        }
    }

    mutating func item(of cells: [String]) -> ImportItem {
        var row = Row(positions: positions, cells: cells), item = ImportItem()
        row.dropPlaceholders()
        // A list of names, as an item can be in more than one collection.
        let categories = row.take("category").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        var madeUpTitle = "", tag: String?
        switch file {
        case .credentials: readLogin(&row, into: &item)
        case .secureNotes:
            item.type = "secure note"
            (item.title, item.notes) = (row.take("title"), row.take("note"))
        case .payments where ["payment_card", "credit_card"].contains(row.value("type").lowercased()) || !row.value("cc_number").isEmpty:
            readCard(&row, into: &item)
        case .payments, .ids, .personalInfo:
            item.type = "secure note"
            // A type that is not known stays, and becomes a field.
            let known = file.tag(type: row.value("type")), kind = known ?? file.tag
            if known != nil { _ = row.take("type") }
            tag = kind
            madeUpTitle = kind.prefix(1).uppercased() + kind.dropFirst()
            switch file {
            case .ids:
                if !row.value("name").isEmpty { madeUpTitle += " of \(row.value("name"))" }
            case .personalInfo:
                item.title = row.take("item_name")
                let person = ["first_name", "middle_name", "last_name"].map(row.value).filter { !$0.isEmpty }
                if !person.isEmpty { madeUpTitle = person.joined(separator: " ") }
            default:
                item.title = row.take("name")
                if item.title.isEmpty { item.title = row.take("account_name") }
                item.notes = row.take("note")
            }
        }
        for (index, value) in row.cells.enumerated() where !value.isEmpty {
            if labels[index] == nil { kept.insert(index) }
            let isSecret = item.kind == .note || labels[index] == nil || index == positions["routing_number"] || index == positions["account_number"]
            item.add(labels[index] ?? columns[index], value, secret: isSecret)
        }
        // A category or a type alone is no item.
        guard !item.title.isEmpty || !item.username.isEmpty || !item.password.isEmpty || !item.notes.isEmpty
                || !item.urls.isEmpty || !item.fields.isEmpty else { return ImportItem() }
        if item.title.isEmpty { item.title = madeUpTitle }
        item.tags = (tag.map { [$0] } ?? []) + categories.filter { !$0.isEmpty }
        return item
    }

    private func readLogin(_ row: inout Row, into item: inout ImportItem) {
        (item.title, item.username, item.password) = (row.take("title"), row.take("username"), row.take("password"))
        item.notes = row.take("note")
        let website = row.take("url")
        if !website.isEmpty { item.urls = [website] }
        let code = row.take("otpurl"), older = row.take("otpsecret")
        // A file with both columns can have the same code twice, as a link and as its key alone.
        let isSame = TOTP(code).map { $0.secret == TOTP(older)?.secret } ?? false
        for code in isSame ? [code] : [code, older] where !code.isEmpty {
            item.fields.append(.init(title: "One-time code", value: code, isOneTimeCode: true))
        }
    }

    private func readCard(_ row: inout Row, into item: inout ImportItem) {
        item.type = "credit card"
        _ = row.take("type")
        (item.title, item.notes) = (row.take("name"), row.take("note"))
        // Dashlane writes the name on the card as that of the account, and leaves the holder empty.
        var holder = row.take("account_holder")
        let account = row.take("account_name")
        if holder.isEmpty {
            holder = account
        } else if item.title.isEmpty, account != holder {
            item.title = account
        } else if account != holder, account != item.title {
            item.add("Account name", account, secret: false)
        }
        func add(_ id: String, _ title: String, _ value: String, secret: Bool = false) {
            guard !value.isEmpty else { return }
            item.fields.append(.init(id: id, title: title, value: value, isSecret: secret))
        }
        add("cardholder", "Cardholder name", holder)
        add("ccnum", "Card number", row.take("cc_number"), secret: true)
        add("cvv", "Security code", row.take("code"), secret: true)
        add("expiry_mm", "Expiry month", row.take("expiration_month"))
        add("expiry_yy", "Expiry year", row.take("expiration_year"))
    }
}
