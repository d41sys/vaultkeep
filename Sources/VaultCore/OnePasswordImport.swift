import Foundation

/// One item of a 1Password export, as the reader of either of its formats hands it on.
struct OnePasswordItem {
    struct Field {
        var section = ""
        var title: String
        var value: String
        var isSecret = false
        var isOneTimeCode = false
    }

    struct OldPassword {
        var password: String
        /// Seconds since 1970; zero if the file does not say.
        var time: Double
    }

    /// Nil for a login or a password; otherwise what 1Password calls the item, which becomes a tag.
    var type: String?
    var title = "", username = "", password = "", notes = ""
    var urls: [String] = [], tags: [String] = [], fields: [Field] = [], history: [OldPassword] = []
    var attachments: [String] = []
    /// The vault's name, if the file has more than one vault.
    var vault: String?
    var favorite = false, archived = false, trashed = false
}

extension LoginImport {
    static let attachmentsName = "Attached files"

    /// The logins of a 1Password export. A nil item is one that could not be read.
    init(onePassword items: [OnePasswordItem?]) {
        var rows: [ImportPreview.Addition] = [], unreadable: [Int] = [], empty: [Int] = [], otherCodes: [Int] = []
        var names: [Int: String] = [:], attachments: [ImportAttachment] = [], trashed = 0
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        for (index, item) in items.enumerated() {
            let number = index + 1
            guard let item else {
                unreadable.append(number)
                names[number] = "item \(number)"
                continue
            }
            guard !item.trashed else {
                trashed += 1
                continue
            }
            var draft = CredentialDraft(title: item.title, urls: Self.unique(item.urls.addresses),
                                        username: item.username, password: item.password, notes: item.notes,
                                        favorite: item.favorite)
            if draft.title.isEmpty, let host = draft.urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first {
                draft.title = host
            }
            names[number] = draft.title.isEmpty ? "item \(number)" : draft.title
            var tags = item.tags.flatMap(\.lines) + (item.type.map { [$0] } ?? [])
            if let vault = item.vault { tags += vault.lines }
            if item.archived { tags.append("archived") }
            draft.tags = Self.unique(tags)

            // A title that two fields share does not say which is which.
            var titles: [String: Int] = [:]
            for field in item.fields { titles[field.title, default: 0] += 1 }
            var hasOtherCode = false
            for field in item.fields where !field.value.isEmpty {
                if field.isOneTimeCode {
                    if draft.totpSecret.isEmpty, TOTP(field.value) != nil {
                        draft.totpSecret = field.value
                        continue
                    }
                    hasOtherCode = true
                }
                var name = field.title.isEmpty ? "Field" : field.title
                if titles[field.title, default: 0] > 1, !field.section.isEmpty { name = "\(field.section): \(name)" }
                draft.add(CustomField(name: name, value: field.value, isSecret: field.isSecret || field.isOneTimeCode))
            }
            if hasOtherCode { otherCodes.append(number) }
            if !item.attachments.isEmpty {
                draft.add(CustomField(name: Self.attachmentsName, value: item.attachments.joined(separator: "\n")))
                attachments += item.attachments.map { .init(number: number, file: $0) }
            }
            guard draft != CredentialDraft() else {
                empty.append(number)
                continue
            }

            // Newest first. The counter keeps two of the same second apart.
            var seen: Set<Data> = [Data(draft.password.utf8)]
            let history = item.history.sorted { $0.time > $1.time }
                .filter { !$0.password.isEmpty && seen.insert(Data($0.password.utf8)).inserted }
                .prefix(Credential.historyLimit)
                .enumerated().map { position, old in
                    let millis = old.time > 0 ? min(old.time * 1000, Double(now)) : 0
                    return PasswordHistoryEntry(password: old.password, stamp: Stamp(
                        millis: UInt64(millis), counter: UInt32(Credential.historyLimit - position), node: Self.importNode))
                }
            rows.append(.init(number: number, draft: draft, history: history))
        }
        self.init(sourceName: "1Password", isOwnFile: false, rows: rows, unreadable: unreadable, empty: empty,
                  keptColumns: [], leftOut: [], unusableCodes: otherCodes, names: names, trashed: trashed,
                  attachments: attachments, isFromOnePassword: true)
    }

    /// The device that imported passwords are said to be from: the same in every import, so that a password two
    /// devices import from one file is one entry of the history after they sync.
    private static let importNode = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))

    private static func unique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }
}
