import Foundation
import Testing
@testable import VaultCore

/// Random `.1pif` files with a value of its own at every place where the file can hold one. Each value is in the login
/// of its item, or the file's list of what is left out names it or the key that holds it.
@Suite struct OnePifMarkerTests {
    @Test func everyValueOfAFileIsImportedOrListed() throws {
        var failures: [String] = []
        for seed in UInt64(0)..<10_000 {
            var file = MarkedFile(seed: seed)
            let missing = try file.missing()
            // One of each kind is enough to read.
            for text in missing where !failures.contains(where: { $0.hasPrefix(text.prefix { $0 != ":" }) }) {
                failures.append("\(text): seed \(seed)\n\(file.text)")
            }
        }
        #expect(failures.isEmpty, "\(failures.prefix(8).joined(separator: "\n\n"))")
    }
}

private struct MarkedFile {
    private enum Expected {
        /// Somewhere in the login.
        case value(String)
        /// In the custom field of this name.
        case field(String, String)
        case username(String), password(String)
        /// Named in the list of what is left out.
        case listed(String)
    }

    private var state: UInt64
    private var counter = 0
    private(set) var text = ""
    private var expected: [(kind: String, item: Int?, what: Expected)] = []
    private var attached: [String: [String]] = [:]

    init(seed: UInt64) {
        state = seed
        var lines: [String] = []
        let count = chance(4) ? 2 : 1
        for number in 1...count { lines.append(json(item(number))) }
        if chance(3) { lines.append(json(folder())) }
        text = lines.joined(separator: "\n***5642bee8-a5ff-11dc-8314-0800200c9a66***\n")
    }

    private mutating func random(_ bound: Int) -> Int {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Int((z ^ (z >> 31)) % UInt64(bound))
    }

    private mutating func chance(_ oneIn: Int) -> Bool { random(oneIn) == 0 }
    private mutating func pick<T>(_ values: [T]) -> T { values[random(values.count)] }

    private mutating func marker() -> String {
        counter += 1
        return "mark\(counter)z"
    }

    private func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
               as: UTF8.self)
    }

    /// A key that nobody knows, which has to be listed.
    private mutating func unknown(_ object: inout [String: Any], _ item: Int?, _ level: String) {
        guard chance(6) else { return }
        let key = marker()
        object[key] = "x"
        expected.append(("unknown key of \(level)", item, .listed(key)))
    }

    private mutating func folder() -> [String: Any] {
        let title = marker()
        var folder: [String: Any] = ["uuid": "F\(title)", "typeName": "system.folder.Regular", "title": title]
        let trashed = chance(2)
        if trashed { folder["trashed"] = true }
        if chance(3) {
            folder["title"] = ["x": title]
            expected.append(("folder title that is no text", nil, .listed("title")))
        } else {
            expected.append((trashed ? "title of a folder in the trash" : "title of an empty folder", nil, .listed(title)))
        }
        unknown(&folder, nil, "a folder")
        return folder
    }

    private mutating func item(_ number: Int) -> [String: Any] {
        let type = pick(["webforms.WebForm", "passwords.Password", "wallet.financial.CreditCard", "wallet.new.\(number)kind"])
        let isLogin = type == "webforms.WebForm" || type == "passwords.Password"
        let title = marker()
        var item: [String: Any] = ["uuid": "I\(number)", "typeName": type, "title": title, "createdAt": 1_600_000_000]
        expected.append(("title", number, .value(title)))
        if type.hasPrefix("wallet.new") { expected.append(("unknown type", number, .value(type))) }
        var contents: [String: Any] = [:]

        var addresses: [String] = []
        if chance(3) {
            let url = "https://\(marker()).example"
            item["location"] = url
            addresses.append(url)
        }
        if chance(3) {
            let url = "https://\(marker()).example"
            var entry: [String: Any] = ["url": url, "label": "website"]
            unknown(&entry, number, "a website")
            contents["URLs"] = [entry]
            addresses.append(url)
        }
        if chance(2) {
            let url = !addresses.isEmpty && chance(3) ? addresses[0] : "https://\(marker()).example/post"
            contents["htmlAction"] = url
            expected.append((addresses.isEmpty ? "htmlAction alone" : "htmlAction beside an address", number, .value(url)))
        }
        for url in addresses { expected.append(("address", number, .value(url))) }
        // The form's own attributes, which are no one's words.
        if chance(4) { contents["htmlMethod"] = "post" }

        var username: String?, password: String?
        var web: [[String: Any]] = []
        for designation in ["username", "password", ""] where chance(3) {
            let value = marker()
            var field: [String: Any] = ["value": value, "name": "n", "type": "T"]
            if !designation.isEmpty { field["designation"] = designation }
            unknown(&field, number, "a web form field")
            web.append(field)
            if designation == "username", isLogin { username = value; expected.append(("web username", number, .username(value))) }
            else if designation == "password", isLogin { password = value; expected.append(("web password", number, .password(value))) }
            else { expected.append(("web field", number, .value(value))) }
        }
        if !web.isEmpty { contents["fields"] = web }

        // Section fields, and beside them values under the same names: equal, others, or of a date.
        var fields: [[String: Any]] = [], besides: Set<String> = []
        for _ in 0..<random(4) {
            let name = pick(["username", "password", "expiry", "ccnum", "cvv", "TOTP_1", "own\(counter)"])
            guard !fields.contains(where: { $0["n"] as? String == name }) else { continue }
            var field: [String: Any] = ["n": name, "t": "t-\(name)"]
            var same: Any, shown = ""
            var isDate = false
            switch random(8) {
            case 0:
                counter += 1
                (field["k"], same, shown, isDate) = ("monthYear", (2000 + counter) * 100 + 11, "\(2000 + counter)-11", true)
            case 1:
                counter += 1
                (field["k"], same, shown, isDate) = ("date", counter * 86_400,
                    Date(timeIntervalSince1970: Double(counter * 86_400)).formatted(.iso8601.year().month().day()), true)
            case 2:
                shown = marker()
                (field["k"], same) = (pick(["string", "concealed", "new"]), ["x": shown])
            case 3:
                shown = marker()
                (field["k"], same) = ("address", ["street": shown])
            case 4:
                // Nothing to import, whatever stands beside it.
                (field["k"], same) = (pick(["string", "monthYear"]), pick([""]))
            default:
                shown = marker()
                (field["k"], same) = (pick(["string", "concealed", "URL"]), shown)
            }
            field["v"] = same
            if !shown.isEmpty { expected.append(("section field", number, .value(shown))) }
            unknown(&field, number, "a section field")
            fields.append(field)

            guard chance(2), besides.insert(name).inserted else { continue }
            if isDate, chance(2) {
                // As month and year, the same date or another.
                let year = Int(shown.prefix(4))!, month = Int(shown.dropFirst(5).prefix(2))!
                let equal = chance(2)
                let (beside, besideMonth) = equal ? (year, month) : (year + 1000, month % 12 + 1)
                contents["\(name)_yy"] = "\(beside)"
                contents["\(name)_mm"] = "\(besideMonth)"
                if !equal {
                    expected.append(("year beside another date", number, .field("\(name)_yy", "\(beside)")))
                    expected.append(("month beside another date", number, .field("\(name)_mm", "\(besideMonth)")))
                }
                continue
            }
            var value = same
            if shown.isEmpty || chance(2) {
                if chance(4) {
                    counter += 1
                    value = 900_000_000 + counter
                    expected.append(("number beside a section", number, .value("\(900_000_000 + counter)")))
                } else {
                    let other = marker()
                    value = other
                    expected.append(("\(name == "username" || name == "password" ? name : "value") beside a section that differs",
                                     number, .value(other)))
                }
            }
            contents[name] = value
            if isLogin, name == "password", let text = value as? String, !text.isEmpty {
                if password == nil {
                    password = text
                    expected.append(("password beside the sections", number, .password(text)))
                }
            }
            if isLogin, name == "username", let text = value as? String, !text.isEmpty, username == nil {
                username = text
                expected.append(("username beside the sections", number, .username(text)))
            }
        }
        if !fields.isEmpty {
            let sectionTitle = marker()
            var section: [String: Any] = ["title": sectionTitle, "name": "s", "fields": fields]
            unknown(&section, number, "a section")
            contents["sections"] = [section]
        }
        if chance(4) {
            let key = marker(), value = marker()
            contents[key] = chance(3) ? ["x": value] : value
            expected.append(("value beside the sections", number, .value(value)))
        }
        if chance(5) {
            let note = marker()
            contents["notesPlain"] = note
            expected.append(("notes", number, .value(note)))
        }
        if chance(5) {
            let old = marker()
            var entry: [String: Any] = ["value": old, "time": 1_500_000_000]
            unknown(&entry, number, "an old password")
            contents["passwordHistory"] = [entry]
            expected.append(("old password", number, .value(old)))
        }
        if chance(5) {
            let tag = marker()
            var open: [String: Any] = ["tags": [tag]]
            unknown(&open, number, "openContents")
            item["openContents"] = open
            expected.append(("tag", number, .value(tag)))
        }
        if chance(5) {
            let name = ".\(marker())"
            attached["I\(number)"] = [name]
            expected.append(("attached file", number, .value(name)))
        }
        unknown(&item, number, "an item")
        item["secureContents"] = contents
        return item
    }

    /// Every text of a row. Added part by part: older compilers give up on one long sum.
    private static func texts(of row: ImportPreview.Addition) -> [String] {
        let draft = row.draft, card = draft.card
        var texts = [draft.title, draft.username, draft.password, draft.notes, draft.totpSecret]
        texts += draft.urls
        texts += draft.tags
        texts += [card.holder, card.number, card.expiry, card.code, card.pin]
        texts.append(card.expiry.split(separator: "/").reversed().joined(separator: "-"))
        for field in draft.customFields { texts += [field.name, field.value] }
        texts += row.history.map(\.password)
        return texts
    }

    /// The values that are neither in their login nor listed.
    func missing() throws -> [String] {
        let contents = try LoginImport(onePif: Data(text.utf8), attached: attached)
        let omitted = contents.preview(against: []).notImported(choices: [:])
        return expected.compactMap { kind, number, what in
            let row = contents.rows.first { $0.number == number }
            let draft = row?.draft
            let isThere: Bool
            switch what {
            case .username(let value): isThere = draft?.username == value
            case .password(let value): isThere = draft?.password == value
            case .field(let name, let value):
                isThere = draft?.customFields.contains { $0.name.hasSuffix(name) && $0.value == value } == true
                    // The month and year beside the sections of a card can be its date.
                    || name.hasPrefix("expiry_") && draft?.card.expiry.contains(value) == true
            case .value(let value):
                isThere = row.map(Self.texts)?.contains { $0.contains(value) } == true
            case .listed(let value):
                isThere = omitted.contains { $0.number == number && "\($0.what)".contains(value) }
            }
            return isThere ? nil : "\(kind): \(what)"
        }
    }
}
