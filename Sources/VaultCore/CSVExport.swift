import Foundation

/// VaultKeep's own CSV file: every field of an item, one item per row. `ImportSource.vaultKeep` reads it back.
public enum CSVExport {
    /// The first six have the names Apple Passwords uses, so that other programs can read them.
    static let columns: [(field: ImportField, name: String)] = [
        (.title, "Title"), (.url, "URL"), (.username, "Username"), (.password, "Password"), (.notes, "Notes"),
        (.totp, "OTPAuth"), (.tags, "Tags"), (.favorite, "Favorite"), (.otherURLs, "Other URLs"),
        (.customFields, "Custom Fields"),
    ]

    /// Each is only written if an item has something in it, so a file of logins in use is the one older versions write
    /// and read.
    static let itemColumns: [(field: ImportField, name: String)] = [
        (.kind, "Kind"), (.archived, "Archived"), (.cardHolder, "Name on Card"), (.cardNumber, "Card Number"),
        (.cardExpiry, "Expiry"), (.cardCode, "Security Code"), (.cardPIN, "PIN"),
    ]

    /// UTF-8, quoted as RFC 4180 has it. Values are written as they are, also a leading `=`.
    public static func data(_ items: [Credential]) throws -> Data {
        let json = JSONEncoder()
        json.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var file = Data()
        let columns = try columns + itemColumns.filter { column in
            try items.contains { item in
                try column.field == .kind ? item.kind != .login : !value(column.field, of: item, json).isEmpty
            }
        }
        append(columns.map(\.name), to: &file)
        for item in items {
            append(try columns.map { try value($0.field, of: item, json) }, to: &file)
        }
        return file
    }

    private static func value(_ field: ImportField, of login: Credential, _ json: JSONEncoder) throws -> String {
        switch field {
        case .title: login.title.value
        case .url: login.urls.value.addresses.first ?? ""
        case .username: login.username.value
        case .password: login.password.value
        case .notes: login.notes.value
        case .totp: address(login.totpSecret.value, title: login.title.value)
        case .tags: login.tags.value.joined(separator: "\n")
        case .favorite: login.favorite.value ? "1" : ""
        case .otherURLs: login.urls.value.addresses.dropFirst().joined(separator: "\n")
        case .customFields:
            login.customFields.value.isEmpty ? ""
                : String(decoding: try json.encode(login.customFields.value), as: UTF8.self)
        case .kind: login.kind.rawValue
        case .archived: login.archived.value ? "1" : ""
        case .cardHolder, .cardNumber, .cardExpiry, .cardCode, .cardPIN:
            field.ofCard.flatMap { login.card?.details[keyPath: $0] } ?? ""
        }
    }

    /// A bare secret as an `otpauth` address. A link, and what cannot be computed, stays as it is.
    private static func address(_ secret: String, title: String) -> String {
        let bare = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TOTP(bare) != nil, Base32.decode(bare) != nil else { return secret }
        var address = URLComponents()
        address.scheme = "otpauth"
        address.host = "totp"
        // A label that starts "Steam:" would make it a Steam Guard code.
        let label = title.replacing(":", with: "")
        address.path = "/" + (label.isEmpty ? "VaultKeep" : label)
        address.queryItems = [URLQueryItem(name: "secret", value: bare.uppercased().filter { $0.isLetter || $0.isNumber })]
        return address.string ?? secret
    }

    private static func append(_ cells: [String], to file: inout Data) {
        for (index, cell) in cells.enumerated() {
            if index > 0 { file.append(UInt8(ascii: ",")) }
            // By bytes: CR and LF together are one character to Swift.
            if cell.utf8.contains(where: { $0 == UInt8(ascii: ",") || $0 == UInt8(ascii: "\"")
                || $0 == UInt8(ascii: "\r") || $0 == UInt8(ascii: "\n") }) {
                file.append(UInt8(ascii: "\""))
                // Byte by byte: a quote and a combining mark after it are one character to Swift.
                for byte in cell.utf8 {
                    if byte == UInt8(ascii: "\"") { file.append(byte) }
                    file.append(byte)
                }
                file.append(UInt8(ascii: "\""))
            } else {
                file.append(contentsOf: cell.utf8)
            }
        }
        file.append(contentsOf: "\r\n".utf8)
    }
}
