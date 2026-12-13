import Foundation

/// Errors thrown while parsing a CSV login file.
public enum CSVError: Error, LocalizedError, Equatable, Sendable {
    case fileTooLarge
    case tooManyRows
    case invalidUTF8
    case emptyInput
    case unclosedQuote(row: Int)
    case missingRecognizedColumns

    public var errorDescription: String? {
        switch self {
        case .fileTooLarge:
            return "This CSV file exceeds the maximum supported size of \(CSVCodec.maxImportBytes / (1024 * 1024)) MB."
        case .tooManyRows:
            return "This CSV file exceeds the maximum supported limit of \(CSVCodec.maxRowCount) rows."
        case .invalidUTF8:
            return "This file could not be read as valid UTF-8 text."
        case .emptyInput:
            return "This CSV file is empty."
        case .unclosedQuote(let row):
            return "This CSV file has an unclosed quotation mark starting on row \(row)."
        case .missingRecognizedColumns:
            return "No recognized login columns were found in the CSV header row."
        }
    }
}

/// RFC 4180 CSV parser and exporter for credential drafts and vault records.
public enum CSVCodec {
    /// Maximum input payload accepted by `parse(_:)` (50 MiB), checked before UTF-8 decoding.
    public static let maxImportBytes = 50 * 1024 * 1024
    /// Maximum total rows parsed before aborting, checked incrementally during scanning.
    public static let maxRowCount = 100_000

    public struct ImportResult: Equatable, Sendable {
        public let drafts: [CredentialDraft]
        public let skippedEmptyRows: Int
        public let recognizedColumns: [String]

        public init(drafts: [CredentialDraft], skippedEmptyRows: Int, recognizedColumns: [String]) {
            self.drafts = drafts
            self.skippedEmptyRows = skippedEmptyRows
            self.recognizedColumns = recognizedColumns
        }
    }

    private enum ColumnRole: Hashable {
        case title
        case url
        case username
        case password
        case totp
        case notes
        case tags
    }

    private static let utf8BOM: [UInt8] = [0xEF, 0xBB, 0xBF]

    private static let canonicalHeader = ["title", "url", "username", "password", "totp", "notes", "tags"]

    private static let headerRoles: [String: ColumnRole] = [
        // Title
        "title": .title,
        "name": .title,
        "account": .title,
        "service": .title,
        "site": .title,
        "label": .title,
        // URL
        "url": .url,
        "urls": .url,
        "website": .url,
        "web": .url,
        "uri": .url,
        "login_uri": .url,
        "origin": .url,
        "host": .url,
        "domain": .url,
        // Username
        "username": .username,
        "user": .username,
        "login": .username,
        "login_username": .username,
        "email": .username,
        "userid": .username,
        "user_id": .username,
        "account_name": .username,
        // Password
        "password": .password,
        "pass": .password,
        "login_password": .password,
        "secret": .password,
        // TOTP
        "totp": .totp,
        "otp": .totp,
        "otpauth": .totp,
        "login_totp": .totp,
        "2fa": .totp,
        "totp_secret": .totp,
        // Notes
        "notes": .notes,
        "note": .notes,
        "extra": .notes,
        "comments": .notes,
        "memo": .notes,
        // Tags
        "tags": .tags,
        "tag": .tags,
        "folder": .tags,
        "group": .tags,
        "category": .tags,
    ]

    // MARK: - Import

    /// Parses an RFC 4180 CSV file into credential drafts, auto-mapping generic header columns.
    /// Password values are preserved verbatim without trimming or prefixing.
    public static func parse(_ data: Data) throws -> ImportResult {
        guard data.count <= maxImportBytes else { throw CSVError.fileTooLarge }

        let payload = data.starts(with: utf8BOM) ? data.dropFirst(utf8BOM.count) : data[...]
        guard let text = String(bytes: payload, encoding: .utf8) else {
            throw CSVError.invalidUTF8
        }

        let rows = try scanRFC4180(text, maxRows: maxRowCount)
        guard let headerIndex = rows.firstIndex(where: { !isBlankRow($0) }) else {
            throw CSVError.emptyInput
        }

        let headerRow = rows[headerIndex]
        var roleColumns: [ColumnRole: [Int]] = [:]
        var recognizedColumns: [String] = []

        for (index, rawHeader) in headerRow.enumerated() {
            let trimmedHeader = rawHeader.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let role = role(for: trimmedHeader) else { continue }
            roleColumns[role, default: []].append(index)
            recognizedColumns.append(trimmedHeader)
        }

        guard !recognizedColumns.isEmpty else {
            throw CSVError.missingRecognizedColumns
        }

        var drafts: [CredentialDraft] = []
        var skippedEmptyRows = headerIndex

        for row in rows.dropFirst(headerIndex + 1) {
            if let draft = makeDraft(from: row, roleColumns: roleColumns) {
                drafts.append(draft)
            } else {
                skippedEmptyRows += 1
            }
        }

        return ImportResult(drafts: drafts, skippedEmptyRows: skippedEmptyRows, recognizedColumns: recognizedColumns)
    }

    // MARK: - Export

    /// Exports live (non-deleted) credentials to canonical RFC 4180 CSV bytes.
    /// Values (including passwords starting with `=`, `+`, `-`, `@` or whitespace) are never prefixed or altered.
    public static func export(_ credentials: [Credential]) -> Data {
        let live = credentials
            .filter { !$0.deleted.value }
            .sorted { lhs, rhs in
                let order = lhs.title.value.localizedStandardCompare(rhs.title.value)
                if order != .orderedSame { return order == .orderedAscending }
                if lhs.title.value != rhs.title.value { return lhs.title.value < rhs.title.value }
                return lhs.id.uuidString < rhs.id.uuidString
            }

        var lines: [String] = []
        lines.reserveCapacity(live.count + 1)
        lines.append(canonicalHeader.joined(separator: ","))

        for credential in live {
            let fields = [
                credential.title.value,
                credential.urls.value.joined(separator: ";"),
                credential.username.value,
                credential.password.value,
                credential.totpSecret.value,
                credential.notes.value,
                credential.tags.value.joined(separator: ","),
            ]
            lines.append(fields.map(escapeField).joined(separator: ","))
        }

        let output = lines.joined(separator: "\r\n") + "\r\n"
        return Data(output.utf8)
    }

    // MARK: - RFC 4180 Scanner

    private enum ScanState {
        case atFieldStart
        case inUnquotedField
        case inQuotedField(startRow: Int)
        case afterClosingQuote(startRow: Int)
    }

    private static func scanRFC4180(_ text: String, maxRows: Int) throws -> [[String]] {
        let scalars = text.unicodeScalars
        var index = scalars.startIndex
        let end = scalars.endIndex

        var rows: [[String]] = []
        var currentRow: [String] = []
        var currentField = ""
        var state: ScanState = .atFieldStart
        var currentRowNumber = 1

        func commitRow() throws {
            guard rows.count < maxRows else { throw CSVError.tooManyRows }
            rows.append(currentRow)
            currentRow.removeAll(keepingCapacity: true)
            currentRowNumber += 1
        }

        while index < end {
            let scalar = scalars[index]
            let nextIndex = scalars.index(after: index)

            switch state {
            case .atFieldStart:
                if scalar == "\"" {
                    state = .inQuotedField(startRow: currentRowNumber)
                } else if scalar == "," {
                    currentRow.append("")
                } else if scalar == "\r" {
                    if !currentRow.isEmpty { currentRow.append("") }
                    try commitRow()
                    if nextIndex < end, scalars[nextIndex] == "\n" {
                        index = scalars.index(after: nextIndex)
                        continue
                    }
                } else if scalar == "\n" {
                    if !currentRow.isEmpty { currentRow.append("") }
                    try commitRow()
                } else {
                    currentField.unicodeScalars.append(scalar)
                    state = .inUnquotedField
                }

            case .inUnquotedField:
                if scalar == "," {
                    currentRow.append(currentField)
                    currentField.removeAll(keepingCapacity: true)
                    state = .atFieldStart
                } else if scalar == "\r" {
                    currentRow.append(currentField)
                    currentField.removeAll(keepingCapacity: true)
                    try commitRow()
                    state = .atFieldStart
                    if nextIndex < end, scalars[nextIndex] == "\n" {
                        index = scalars.index(after: nextIndex)
                        continue
                    }
                } else if scalar == "\n" {
                    currentRow.append(currentField)
                    currentField.removeAll(keepingCapacity: true)
                    try commitRow()
                    state = .atFieldStart
                } else {
                    currentField.unicodeScalars.append(scalar)
                }

            case .inQuotedField(let startRow):
                if scalar == "\"" {
                    state = .afterClosingQuote(startRow: startRow)
                } else {
                    currentField.unicodeScalars.append(scalar)
                }

            case .afterClosingQuote(let startRow):
                if scalar == "\"" {
                    currentField.unicodeScalars.append("\"")
                    state = .inQuotedField(startRow: startRow)
                } else if scalar == "," {
                    currentRow.append(currentField)
                    currentField.removeAll(keepingCapacity: true)
                    state = .atFieldStart
                } else if scalar == "\r" {
                    currentRow.append(currentField)
                    currentField.removeAll(keepingCapacity: true)
                    try commitRow()
                    state = .atFieldStart
                    if nextIndex < end, scalars[nextIndex] == "\n" {
                        index = scalars.index(after: nextIndex)
                        continue
                    }
                } else if scalar == "\n" {
                    currentRow.append(currentField)
                    currentField.removeAll(keepingCapacity: true)
                    try commitRow()
                    state = .atFieldStart
                } else {
                    currentField.unicodeScalars.append(scalar)
                    state = .inUnquotedField
                }
            }

            index = nextIndex
        }

        switch state {
        case .inQuotedField(let startRow):
            throw CSVError.unclosedQuote(row: startRow)
        case .inUnquotedField, .afterClosingQuote:
            currentRow.append(currentField)
            try commitRow()
        case .atFieldStart:
            if !currentRow.isEmpty {
                currentRow.append("")
                try commitRow()
            }
        }

        return rows
    }

    // MARK: - Field Mapping Helpers

    private static func role(for trimmedHeader: String) -> ColumnRole? {
        let lower = trimmedHeader.lowercased()
        if let exact = headerRoles[lower] { return exact }
        let normalized = lower
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        return headerRoles[normalized]
    }

    private static func isBlankRow(_ row: [String]) -> Bool {
        row.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static func makeDraft(from row: [String], roleColumns: [ColumnRole: [Int]]) -> CredentialDraft? {
        func cell(at column: Int) -> String {
            column < row.count ? row[column] : ""
        }

        func firstTrimmedValue(for role: ColumnRole) -> String {
            for col in roleColumns[role] ?? [] {
                let value = cell(at: col).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return value }
            }
            return ""
        }

        func firstVerbatimValue(for role: ColumnRole) -> String {
            for col in roleColumns[role] ?? [] {
                let value = cell(at: col)
                if !value.isEmpty { return value }
            }
            return ""
        }

        var title = firstTrimmedValue(for: .title)
        let username = firstTrimmedValue(for: .username)
        // Password is kept strictly verbatim: never trim whitespace or alter prefix characters.
        let password = firstVerbatimValue(for: .password)
        let totpSecret = firstTrimmedValue(for: .totp)
        let notes = firstVerbatimValue(for: .notes)

        var urls: [String] = []
        var seenURLs = Set<String>()
        for col in roleColumns[.url] ?? [] {
            for piece in splitValues(cell(at: col), delimiters: [";", "\r", "\n"]) {
                if seenURLs.insert(piece).inserted { urls.append(piece) }
            }
        }

        var tags: [String] = []
        var seenTags = Set<String>()
        for col in roleColumns[.tags] ?? [] {
            for piece in splitValues(cell(at: col), delimiters: [",", ";", "\r", "\n"]) {
                if seenTags.insert(piece).inserted { tags.append(piece) }
            }
        }

        if title.isEmpty,
           username.isEmpty,
           password.isEmpty,
           totpSecret.isEmpty,
           notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           urls.isEmpty,
           tags.isEmpty {
            return nil
        }

        if title.isEmpty, let host = urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first {
            title = host
        }

        return CredentialDraft(
            title: title,
            urls: urls,
            username: username,
            password: password,
            notes: notes,
            totpSecret: totpSecret,
            tags: tags
        )
    }

    private static func splitValues(_ raw: String, delimiters: Set<UnicodeScalar>) -> [String] {
        raw.unicodeScalars
            .split(whereSeparator: { delimiters.contains($0) })
            .map { String(String.UnicodeScalarView($0)).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func escapeField(_ value: String) -> String {
        let needsQuoting = value.unicodeScalars.contains { scalar in
            scalar == "," || scalar == "\"" || scalar == "\r" || scalar == "\n"
        }
        guard needsQuoting else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
