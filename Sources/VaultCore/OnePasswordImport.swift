import Foundation

extension LoginImport {
    init(onePassword items: [ImportItem?], outsideItems: [Omission] = [], lines: [Int]? = nil) {
        self.init(items: items, from: .onePassword, outsideItems: outsideItems,
                  places: lines?.map { "Line \($0)" }, check: {})
    }
}

/// What both formats of 1Password say the same way. A value that is not as expected is kept as it is, in a secret field.
extension ImportItem {
    static func isEmpty(_ value: Any) -> Bool {
        value is NSNull || value as? String == "" || (value as? [Any])?.isEmpty == true
            || (value as? [String: Any])?.isEmpty == true
    }

    static func unknownKeys(of object: [String: Any], known: Set<String>) -> [String] {
        object.filter { !known.contains($0.key) && !isEmpty($0.value) }.keys.sorted()
    }

    /// The elements of a list; a value that is none is looked at as one element.
    static func list(_ value: Any?) -> [Any] {
        guard let value, !(value is NSNull) else { return [] }
        return value as? [Any] ?? [value]
    }

    mutating func noteUnknown(in object: [String: Any], known: Set<String>) {
        unknown += Self.unknownKeys(of: object, known: known)
    }

    /// The notes, web form fields, password, sections and old passwords of an item.
    mutating func readContents(_ contents: [String: Any], webFields: String,
                               sectionField: (_ item: inout ImportItem, _ field: Any, _ section: String) -> Void) {
        notes = text(contents["notesPlain"], "Notes")
        for field in Self.list(contents[webFields]) { webField(field) }
        let other = text(contents["password"], "Password")
        if password.isEmpty, type == nil {
            password = other
        } else if !other.hasSameBytes(as: password) {
            add("Password", other, secret: true)
        }
        for section in Self.list(contents["sections"]) {
            guard let section = section as? [String: Any] else {
                keep("Section", section)
                continue
            }
            let title = section["title"] as? String ?? ""
            for field in Self.list(section["fields"]) { sectionField(&self, field, title) }
        }
        for old in Self.list(contents["passwordHistory"]) {
            if let old = old as? [String: Any], let value = old["value"] as? String {
                history.append(.init(password: value, time: (old["time"] as? NSNumber)?.doubleValue ?? 0))
            } else {
                keep("Old password", old)
            }
        }
    }

    /// A field of the web form the login was saved from.
    private mutating func webField(_ raw: Any) {
        guard let field = raw as? [String: Any] else {
            keep("Web form field", raw)
            return
        }
        let designation = field["designation"] as? String
        let name = [field["name"], field["id"], designation].lazy.compactMap { $0 as? String }.first { !$0.isEmpty } ?? ""
        guard let value = field["value"] as? String else {
            if let value = field["value"] { keep(name.isEmpty ? "Web form field" : name, value) }
            return
        }
        // Only a login or password has a username and password of its own.
        if type == nil, designation == "username", username.isEmpty {
            username = value
        } else if type == nil, designation == "password", password.isEmpty {
            password = value
        } else {
            add(name, value, secret: true)
        }
    }

    /// Adds the value of a section field of a type either format has. False if the type is none of them.
    mutating func addTyped(_ title: String, type: String, _ content: Any, in section: String,
                           isSecret: Bool = false) -> Bool {
        let number = content as? NSNumber
        func put(secret: Bool) {
            if let text = content as? String {
                add(title, text, in: section, secret: secret)
            } else {
                keep(title, content, in: section)
            }
        }
        switch type {
        case "string", "url", "URL", "menu", "gender", "phone", "creditCardType", "cctype", "reference":
            put(secret: isSecret)
        case "concealed", "creditCardNumber":
            put(secret: true)
        case "totp":
            if let text = content as? String {
                fields.append(.init(section: section, title: title, value: text, isOneTimeCode: true))
            } else {
                keep(title, content, in: section)
            }
        case "email":
            // An address with more to it than itself stays whole.
            let email = content as? [String: Any]
            let isAlone = email?.allSatisfy { $0.key == "email_address" || Self.isEmpty($0.value) } == true
            if let text = content as? String ?? (isAlone ? email?["email_address"] as? String : nil) {
                add(title, text, in: section, secret: false)
            } else {
                keep(title, content, in: section)
            }
        case "date":
            // Further off than some thousand years is no date.
            if let number, abs(number.doubleValue) < 1e11 {
                add(title, Date(timeIntervalSince1970: number.doubleValue).formatted(.iso8601.year().month().day()),
                    in: section, secret: false)
            } else {
                keep(title, content, in: section)
            }
        case "monthYear":
            // 202512 is December 2025.
            if let value = number?.intValue, (1...12).contains(value % 100), value >= 100_000, value < 1_000_000 {
                add(title, String(format: "%04d-%02d", value / 100, value % 100), in: section, secret: false)
            } else if number?.intValue != 0 {
                keep(title, content, in: section)
            }
        case "address":
            addAddress(title, content, in: section)
        default:
            return false
        }
        return true
    }

    private mutating func addAddress(_ title: String, _ content: Any, in section: String) {
        let parts = ["street", "city", "state", "zip", "country"]
        guard let address = content as? [String: Any],
              address.allSatisfy({ parts.contains($0.key) && ($0.value is String || $0.value is NSNull) })
        else {
            keep(title, content, in: section)
            return
        }
        let text = parts.compactMap { address[$0] as? String }.filter { !$0.isEmpty }.joined(separator: ", ")
        add(title, text, in: section, secret: false)
    }

    mutating func add(_ title: String, _ value: String, in section: String = "", secret: Bool) {
        guard !value.isEmpty else { return }
        fields.append(.init(section: section, title: title, value: value, isSecret: secret))
    }

    /// A value that is not as the format describes it, as it stands in the file, in a secret field.
    mutating func keep(_ title: String, _ value: Any, in section: String = "") {
        if value is NSNull { return }
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]
        let text = value as? String
            ?? (try? JSONSerialization.data(withJSONObject: value, options: options)).map { String(decoding: $0, as: UTF8.self) }
        add(title, text ?? "", in: section, secret: true)
    }

    mutating func text(_ value: Any?, _ name: String) -> String {
        guard let value else { return "" }
        if let text = value as? String { return text }
        keep(name, value)
        return ""
    }

    mutating func dictionary(_ value: Any?, _ name: String) -> [String: Any] {
        guard let value else { return [:] }
        if let object = value as? [String: Any] { return object }
        keep(name, value)
        return [:]
    }
}
