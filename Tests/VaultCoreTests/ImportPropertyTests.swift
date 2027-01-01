import Foundation
import Testing
@testable import VaultCore

/// Random vaults and files over alphabets so small that rows and logins run into each other all the time. What an import
/// does is checked against the vault it leaves, never against what the preview says about itself.
@Suite struct ImportPropertyTests {
    @Test func whateverIsImportedIsSavedOrListed() throws {
        // Each promise is looked at in every example, also where another is broken.
        var broken: Set<Promise> = []
        for seed in UInt64(0)..<10_000 {
            var random = SplitMix(seed: seed)
            let example = Example(&random)
            for promise in try example.failures().keys.sorted(by: { $0.rawValue < $1.rawValue })
            where broken.insert(promise).inserted {
                let smallest = try example.shrunk(breaking: promise)
                Issue.record("seed \(seed), \(promise): \(try smallest.failures()[promise] ?? "")\n\(smallest)")
            }
        }
    }
}

private enum Promise: Int {
    /// The order of the vault's logins makes no difference.
    case samePreview
    /// The button counts the logins that are touched.
    case count
    /// No value of a saved login is lost.
    case nothingSavedIsLost
    /// Each value of the file is in the vault or in the list of what is not, and the list says no more than that.
    case savedOrListed, listedOnlyIfMissing
    /// The defaults make no second login of one account, also if the CSV file of the same items came first.
    case notDoubled, notDoubledAfterCSV
    /// The same file again changes nothing.
    case onceIsEnough
    /// What version 0.1 imported of the file, secure notes and cards as logins among it, is known to be there.
    case oldImportIsKnown
}

private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private let codes = ["JBSWY3DPEHPK3PXP", "KRSXG5CTMVRXEZLU"]
/// Where a second code of a login is kept.
private let otherCode = "Unused one-time code secret"
/// The oldest password of a full history: the one an update pushes out.
private let oldestOfAll = "full \(Credential.historyLimit - 1)"

extension ImportPropertyTests {
    /// The same random items as a `.1pif` file says them make the same rows, so every promise above holds for it too.
    @Test func aPIFFileMakesTheSameRows() throws {
        for seed in UInt64(0)..<10_000 {
            var random = SplitMix(seed: seed)
            // The format does not say what is archived.
            let entries = Example(&random).file.map { entry in
                var entry = entry
                entry.archived = false
                return entry
            }
            var lines: [String] = []
            for entry in entries {
                lines += [String(decoding: try JSONSerialization.data(withJSONObject: entry.pif), as: UTF8.self),
                          "***5642bee8-a5ff-11dc-8314-0800200c9a66***"]
            }
            let read = try LoginImport(onePif: Data(lines.joined(separator: "\n").utf8)).rows
            let expected = Example.contents(of: entries, isOwnFile: false).rows
            #expect(read.map(\.number) == expected.map(\.number), "seed \(seed)")
            #expect(read.map(\.draft) == expected.map(\.draft), "seed \(seed)")
            #expect(read.map { $0.history.map(\.password) } == expected.map { $0.history.map(\.password) }, "seed \(seed)")
            #expect(read.map { $0.history.map(\.stamp) } == expected.map { $0.history.map(\.stamp) }, "seed \(seed)")
        }
    }
}

/// One saved login, or one item of the file.
private struct Entry {
    var title = "", username = "", password = "", notes = "", code = ""
    var urls: [String] = [], tags: [String] = [], fields: [String: String] = [:], old: [String] = []
    var favorite = false, full = false
    var kind = ItemKind.login, archived = false, card = CardDetails()
    /// A saved secure note or card that version 0.1 imported.
    var isOld = false

    init(_ random: inout SplitMix) {
        func pick(_ values: [String]) -> String { values.randomElement(using: &random)! }
        title = pick(["", "", "Mail", "NAS", "example.com", "nas.example"])
        username = pick(["", "", "bob", "bob", "Bob", "bob "])
        password = pick(["", "one", "two"])
        let addresses = ["https://example.com", "http://example.com", "https://a.example.com", "http://nas.example"]
        for _ in 0..<[0, 1, 1, 1, 2].randomElement(using: &random)! {
            let url = pick(addresses)
            if !urls.contains(url) { urls.append(url) }
        }
        switch Int.random(in: 0..<12, using: &random) {
        case 0: notes = pick(["note", "other note"])
        case 1: tags = ["tag"]
        case 2, 6, 7: fields = ["PIN": pick(["1", "2", "3", "4"])]
        case 3: fields = ["PIN": pick(["1", "2", "3", "4"]), pick(["Key", "PIN 2"]): "3"]
        case 8: fields = [otherCode: pick(codes)]
        case 4: code = pick(codes)
        case 5: favorite = true
        default: break
        }
        for _ in 0..<[0, 0, 0, 1, 2].randomElement(using: &random)! {
            let value = pick(["one", "two", "older", oldestOfAll])
            if !old.contains(value) { old.append(value) }
        }
        full = Int.random(in: 0..<6, using: &random) == 0
        archived = Int.random(in: 0..<5, using: &random) == 0
        switch Int.random(in: 0..<6, using: &random) {
        case 0:
            become(.note)
            if Bool.random(using: &random) { notes = pick(["note", "note\nmore", "note\n\nmore"]) }
        case 1:
            become(.card)
            card = CardDetails(holder: pick(["", "BOB"]),
                               number: pick(["", "4111 1111 1111 1111", "4111111111111111", "5555555555554444"]),
                               expiry: pick(["", "08/2027"]), code: pick(["", "123"]), pin: pick(["", "1"]))
        default: break
        }
        isOld = Int.random(in: 0..<3, using: &random) == 0
    }

    private mutating func become(_ kind: ItemKind) {
        self.kind = kind
        (username, password, code, urls, old, full) = ("", "", "", [], [], false)
    }

    var isEmpty: Bool {
        title.isEmpty && username.isEmpty && password.isEmpty && urls.isEmpty && old.isEmpty
            && (kind == .login || notes.isEmpty && card.isEmpty)
    }

    /// As 1Password names them.
    var cardFields: [(id: String, title: String, value: String)] {
        [("cardholder", "cardholder name", card.holder), ("ccnum", "number", card.number), ("cvv", "verification number", card.code),
         ("expiry", "expiry date", card.expiry.isEmpty ? "" : "2027-08"), ("pin", "pin code", card.pin)].filter { !$0.2.isEmpty }
    }

    /// The entry as it is saved.
    var draft: CredentialDraft {
        var draft = CredentialDraft(title: title, urls: urls, username: username, password: password, notes: notes,
                                    totpSecret: code, customFields: customFields, tags: tags, favorite: favorite,
                                    archived: archived)
        if kind != .login, isOld {
            draft = Example.contents(of: [self], isOwnFile: false).asLogins[1]?.draft ?? draft
            draft.archived = false
        } else {
            draft.card = card
            _ = draft.become(kind)
        }
        return draft
    }

    var customFields: [CustomField] {
        fields.sorted { $0.key < $1.key }.map { CustomField(name: $0.key, value: $0.value, isSecret: true) }
    }

    mutating func take(oneOf other: Entry, _ random: inout SplitMix) {
        guard kind == other.kind, kind != .login else { return takeOfLogin(other, &random) }
        switch Int.random(in: 0..<4, using: &random) {
        case 0: title = other.title
        case 1: card = other.card
        case 2: archived = other.archived
        default: (notes, tags, fields, favorite) = (other.notes, other.tags, other.fields, other.favorite)
        }
    }

    private mutating func takeOfLogin(_ other: Entry, _ random: inout SplitMix) {
        // An entry of another kind has none of these.
        guard kind == .login, other.kind == .login else { return archived = other.archived }
        switch Int.random(in: 0..<6, using: &random) {
        case 0: title = other.title
        case 1: username = other.username
        case 2: password = other.password
        case 3: urls = other.urls
        case 4: old = other.old
        default: takeExtras(of: other)
        }
    }

    var hasNoExtras: Bool { notes.isEmpty && tags.isEmpty && fields.isEmpty && code.isEmpty && !favorite }

    mutating func takeExtras(of other: Entry) {
        (notes, tags, fields, code, favorite) = (other.notes, other.tags, other.fields, other.code, other.favorite)
    }

    /// The entry as a line of a `.1pif` file holds it, written by hand.
    var pif: [String: Any] {
        var section: [[String: Any]] = fields.sorted { $0.key < $1.key }.map { ["k": "concealed", "t": $0.key, "v": $0.value] }
        if !code.isEmpty { section.append(["k": "concealed", "n": "TOTP_1", "t": "code", "v": code]) }
        section += cardFields.map {
            $0.id == "expiry" ? ["k": "monthYear", "n": $0.id, "t": $0.title, "v": 202708]
                : ["k": $0.id == "cardholder" ? "string" : "concealed", "n": $0.id, "t": $0.title, "v": $0.value]
        }
        let web = [("username", username), ("password", password)].map {
            ["designation": $0, "name": $0, "value": $1]
        }
        let history: [[String: Any]] = old.enumerated().map { ["value": $1, "time": 1_700_000_000 - $0] }
        var item: [String: Any] = [
            "typeName": kind == .note ? "securenotes.SecureNote" : kind == .card ? "wallet.financial.CreditCard" : "webforms.WebForm",
            "title": title, "openContents": ["tags": tags],
            "secureContents": ["fields": kind == .login ? web : [], "URLs": urls.map { ["url": $0] }, "notesPlain": notes,
                               "sections": [["title": "", "fields": section]], "passwordHistory": history],
        ]
        if favorite { item["openContents"] = ["tags": tags, "faveIndex": 1] as [String: Any] }
        return item
    }

    /// The same entry with one thing less.
    var smaller: [Entry] {
        var all: [Entry] = []
        func with(_ change: (inout Entry) -> Void) {
            var copy = self
            change(&copy)
            all.append(copy)
        }
        if !title.isEmpty { with { $0.title = "" } }
        if !username.isEmpty { with { $0.username = "" } }
        if !password.isEmpty { with { $0.password = "" } }
        if !notes.isEmpty { with { $0.notes = "" } }
        if !tags.isEmpty { with { $0.tags = [] } }
        if !code.isEmpty { with { $0.code = "" } }
        if favorite { with { $0.favorite = false } }
        for name in fields.keys.sorted() { with { $0.fields[name] = nil } }
        if full { with { $0.full = false } }
        if archived { with { $0.archived = false } }
        if isOld { with { $0.isOld = false } }
        for path in [\CardDetails.holder, \.number, \.expiry, \.code, \.pin] where !card[keyPath: path].isEmpty {
            with { $0.card[keyPath: path] = "" }
        }
        for index in urls.indices { with { $0.urls.remove(at: index) } }
        for index in old.indices { with { $0.old.remove(at: index) } }
        return all
    }
}

private struct Example: CustomStringConvertible {
    var saved: [Entry], file: [Entry]
    var isOwnFile = false
    var choiceSeed: UInt64?
    /// Updates whatever can be, which is where one row takes from a login what another has.
    var updates = false

    init(_ random: inout SplitMix) {
        saved = (0..<Int.random(in: 0...3, using: &random)).map { _ in Entry(&random) }
        // Often a saved login with one or two things changed, or rows and logins would rarely come close.
        file = (0..<Int.random(in: 1...4, using: &random)).map { [saved] _ in
            let fresh = Entry(&random)
            guard Bool.random(using: &random), var entry = saved.randomElement(using: &random) else { return fresh }
            entry.full = false
            for _ in 0..<Int.random(in: 1...2, using: &random) { entry.take(oneOf: fresh, &random) }
            return entry
        }
        // Sometimes several items of one account, which has extras of its own.
        if Int.random(in: 0..<4, using: &random) == 0, let account = saved.first, account.kind == .login {
            file = (0..<Int.random(in: 2...4, using: &random)).map { _ in
                var entry = account, extras = Entry(&random)
                while extras.hasNoExtras || extras.kind != .login { extras = Entry(&random) }
                entry.full = false
                entry.takeExtras(of: extras)
                if Bool.random(using: &random) { (entry.urls, entry.old) = (extras.urls, extras.old) }
                return entry
            }
        }
        isOwnFile = Int.random(in: 0..<8, using: &random) == 0
        switch Int.random(in: 0..<3, using: &random) {
        case 0: choiceSeed = random.next()
        case 1: updates = true
        default: break
        }
    }

    var description: String {
        func show(_ entries: [Entry]) -> String {
            entries.map {
                "  title \($0.title.debugDescription) user \($0.username.debugDescription) password "
                    + "\($0.password.debugDescription) urls \($0.urls) old \($0.old)\($0.full ? " + full history" : "")"
                    + " \($0.notes) \($0.tags) \($0.customFields.map { "\($0.name)=\($0.value)" }) \($0.code)"
                    + ($0.favorite ? " favorite" : "") + ($0.archived ? " archived" : "")
                    + ($0.kind == .login ? "" : " \($0.kind)\($0.isOld ? " of version 0.1" : "") \($0.card)")
            }.joined(separator: "\n")
        }
        return "vault:\n\(show(saved))\nfile\(isOwnFile ? " (VaultKeep's own)" : ""):\n\(show(file))\n"
            + "choices: \(choiceSeed.map { "random, seed \($0)" } ?? (updates ? "update" : "defaults"))"
    }

    func shrunk(breaking promise: Promise) throws -> Example {
        var smallest = self
        search: while true {
            var candidates: [Example] = []
            func with(_ change: (inout Example) -> Void) {
                var copy = smallest
                change(&copy)
                candidates.append(copy)
            }
            for index in smallest.saved.indices { with { $0.saved.remove(at: index) } }
            for index in smallest.file.indices where smallest.file.count > 1 { with { $0.file.remove(at: index) } }
            if smallest.isOwnFile { with { $0.isOwnFile = false } }
            if smallest.choiceSeed != nil { with { $0.choiceSeed = nil } }
            if smallest.updates { with { $0.updates = false } }
            for (index, entry) in smallest.saved.enumerated() {
                for less in entry.smaller { with { $0.saved[index] = less } }
            }
            for (index, entry) in smallest.file.enumerated() {
                for less in entry.smaller { with { $0.file[index] = less } }
            }
            for candidate in candidates where try candidate.failures()[promise] != nil {
                smallest = candidate
                continue search
            }
            return smallest
        }
    }

    // MARK: Running it

    /// A vault of `logins`, so that nothing of a run is left to chance.
    private func vault(of logins: [Credential]) throws -> UnlockedVault {
        let vault = try UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1,
                                                                           salt: Data(repeating: 1, count: 16)))
        vault.adopt(logins.enumerated().map { SavedLogin(login: $1, sequence: UInt64($0) + 1000) })
        return vault
    }

    private var savedLogins: [Credential] {
        var ids = SplitMix(seed: 2)
        let node = id(&ids)
        return saved.filter { !$0.isEmpty }.map { entry in
            var login = Credential(id: id(&ids),
                                   draft: entry.draft,
                                   stamp: Stamp(millis: 2000, counter: 0, node: node))
            let filler = entry.full ? (entry.old.count..<Credential.historyLimit).map { "full \($0)" } : []
            _ = login.remember((entry.old.filter { $0 != oldestOfAll || !entry.full } + filler).enumerated().map {
                .init(password: $1, stamp: Stamp(millis: UInt64(1000 - $0), counter: 0, node: node))
            })
            return login
        }
    }

    private func id(_ random: inout SplitMix) -> UUID {
        let (high, low) = (random.next(), random.next())
        return withUnsafeBytes(of: (high, low)) { UUID(uuid: $0.load(as: uuid_t.self)) }
    }

    private var contents: LoginImport { Self.contents(of: file, isOwnFile: isOwnFile) }

    /// The items as 1Password's CSV file has them: with one address, and without custom fields, old passwords and the
    /// vault, which the other file gives as a tag.
    private var asCSV: LoginImport {
        Self.contents(of: file.filter { $0.kind == .login }.map { entry in
            var entry = entry
            (entry.urls, entry.tags, entry.fields, entry.old) = (Array(entry.urls.prefix(1)), [], [:], [])
            return entry
        }, isOwnFile: isOwnFile)
    }

    static func contents(of file: [Entry], isOwnFile: Bool) -> LoginImport {
        let items = file.map { entry in
            var item = OnePasswordItem()
            (item.title, item.username, item.password, item.notes) = (entry.title, entry.username, entry.password, entry.notes)
            (item.urls, item.tags, item.favorite) = (entry.urls, entry.tags, entry.favorite)
            item.fields = entry.customFields.map { .init(title: $0.name, value: $0.value, isSecret: true) }
            if !entry.code.isEmpty {
                item.fields.append(.init(title: "code", value: entry.code, isOneTimeCode: true))
            }
            item.type = entry.kind == .note ? "secure note" : entry.kind == .card ? "credit card" : nil
            item.archived = entry.archived
            item.fields += entry.cardFields.map {
                .init(id: $0.id, title: $0.title, value: $0.value, isSecret: !["cardholder", "expiry"].contains($0.id))
            }
            item.history = entry.old.enumerated().map { .init(password: $1, time: Double(1_700_000_000 - $0)) }
            return item
        }
        let read = LoginImport(onePassword: items)
        var contents = LoginImport(sourceName: read.sourceName, isOwnFile: isOwnFile, rows: read.rows,
                                   unreadable: read.unreadable, empty: read.empty, keptColumns: [], leftOut: [],
                                   unusableCodes: [], names: read.names)
        if !isOwnFile { contents.asLogins = read.asLogins }
        return contents
    }

    /// The file as version 0.1 reads it: no kinds, and a tag for what is archived.
    private var asOldImport: LoginImport {
        let read = Self.contents(of: file, isOwnFile: false)
        return LoginImport(sourceName: read.sourceName, isOwnFile: false, rows: read.rows.map { row in
            var draft = (read.asLogins[row.number] ?? row).draft
            if draft.archived, read.asLogins[row.number] == nil { draft.tags.append("archived") }
            draft.archived = false
            return .init(number: row.number, draft: draft, history: row.history,
                         madeUpTitle: (read.asLogins[row.number] ?? row).madeUpTitle)
        }, unreadable: [], empty: read.empty, keptColumns: [], leftOut: [], unusableCodes: [], names: read.names)
    }

    private func choices(_ preview: ImportPreview) -> [Int: ConflictChoice] {
        if updates { return Dictionary(uniqueKeysWithValues: preview.conflicts.filter(\.canUpdate).map { ($0.number, .update) }) }
        guard let choiceSeed else { return [:] }
        var random = SplitMix(seed: choiceSeed)
        return Dictionary(uniqueKeysWithValues: (preview.completions + preview.conflicts).sorted { $0.number < $1.number }
            .map { ($0.number, $0.choices.randomElement(using: &random)!) })
    }

    /// Everything a preview says, to compare two.
    private func signature(_ preview: ImportPreview) -> String {
        let matches = (preview.completions + preview.conflicts).map {
            "\($0.number) \($0.existing.id) \($0.completes) \($0.choices) \($0.differences) \($0.barred) "
                + "\($0.oldPasswordsLeftOut) \($0.lostTitle ?? "-")"
        }
        return "\(preview.added.map(\.number)) \(preview.alreadySaved) \(matches) \(preview.notImported(choices: [:]))"
    }

    /// Whether an import with the default choices, which made `after` of `before`, added a login that a saved one is
    /// already: the only one for its website and username, with its password, and with no other note or code.
    private func isDoubled(_ before: [Credential], _ after: [Credential]) -> Bool {
        after.contains { new in
            guard !before.contains(where: { $0.id == new.id }), !new.urls.value.isEmpty,
                  !new.username.value.isEmpty || !new.password.value.isEmpty else { return false }
            let matches = UnlockedVault.duplicates(of: CredentialDraft(new), among: before)
            guard matches.count == 1, let saved = after.first(where: { $0.id == matches[0].id }) else { return false }
            func agree(_ field: KeyPath<Credential, Versioned<String>>) -> Bool {
                let (a, b) = (new[keyPath: field].value, saved[keyPath: field].value)
                return a.isEmpty || b.isEmpty || a == b
            }
            return new.username.value == saved.username.value && new.password.value == saved.password.value
                && agree(\.notes) && agree(\.totpSecret)
        }
    }

    /// The promises this breaks, and how.
    func failures() throws -> [Promise: String] {
        var failures: [Promise: String] = [:]
        func fail(_ promise: Promise, _ text: String) { failures[promise] = failures[promise] ?? text }
        let before = savedLogins, vault = try vault(of: before), contents = contents
        let preview = contents.preview(against: before)
        var random = SplitMix(seed: 1)
        for logins in [before.reversed(), before.shuffled(using: &random)] {
            let other = contents.preview(against: logins)
            if signature(other) != signature(preview) { fail(.samePreview, "the preview is not always the same") }
        }
        let choices = choices(preview)
        let omitted = preview.notImported(choices: choices)
        // The logins it adds get their identifiers from the seed too, as they settle which of two goes first.
        var ids = SplitMix(seed: 3)
        let new = vault.apply(preview.batch(choices: choices)).map(\.id)
        let after = vault.items.filter { !new.contains($0.id) }
            + new.compactMap { vault[$0] }.map { Credential(id: id(&ids), copying: $0, stamp: $0.title.stamp) }

        let touched = after.count { login in before.first { $0.id == login.id } != login }
        if touched != preview.importCount(choices: choices) {
            fail(.count, "the button says \(preview.importCount(choices: choices)), \(touched) logins are touched")
        }

        for login in before {
            guard let now = after.first(where: { $0.id == login.id }) else {
                fail(.nothingSavedIsLost, "a login is gone")
                continue
            }
            if let lost = lost(from: login, in: now, after: after, omitted: omitted, contents: contents) {
                fail(.nothingSavedIsLost, "a saved \(lost) is gone")
            }
        }

        let matched = Set((preview.completions + preview.conflicts).map(\.number))
        for row in contents.rows {
            let listed = omitted.filter { $0.number == row.number }.map(\.what)
            /// Whether the item has the row, but for what `listed` excuses. A login of version 0.1 has it in another form.
            func holds(_ login: Credential, excused listed: [Omission.What]) -> Bool {
                holds(login, row.compared, excused: listed)
                    || contents.asLogins[row.number].map { holds(login, $0.compared, excused: listed) } == true
            }
            func holds(_ login: Credential, _ draft: CredentialDraft, excused listed: [Omission.What]) -> Bool {
                guard login.kind == draft.kind, draft.card.isHeld(by: login.card?.details ?? CardDetails()),
                      // Nothing that is in use in the file is new in the archive.
                      draft.archived || !login.archived.value || before.contains(where: { $0.id == login.id })
                else { return false }
                let old = Set(login.passwordHistory.map(\.password) + [login.password.value])
                let lost = listed.reduce(0) { if case .oldPasswords(let count) = $1 { $0 + count } else { $0 } }
                let values = CredentialDraft(login)
                return (draft.title.isEmpty || login.title.value == draft.title || listed.contains(.title(draft.title)))
                    && draft.urls.allSatisfy { login.urls.value.contains($0) || listed.contains(.address($0)) }
                    && (draft.username.isEmpty || login.username.value == draft.username)
                    && (draft.password.isEmpty || login.password.value == draft.password)
                    && (draft.totpSecret.isEmpty || login.totpSecret.value == draft.totpSecret
                        // In a login without a code, it is none that can be used.
                        || !login.totpSecret.value.isEmpty && values.holdsSetAside(draft.totpSecret))
                    && login.notes.value.holdsNotes(draft.notes)
                    && draft.tags.allSatisfy(login.tags.value.contains)
                    && (!draft.favorite || login.favorite.value)
                    && draft.customFields.allSatisfy(values.holds)
                    && row.history.count { !old.contains($0.password) } == lost
            }
            if !listed.contains(.skipped), !after.contains(where: { holds($0, excused: listed) }) {
                fail(.savedOrListed, "row \(row.number) is neither saved nor listed as it is: \(listed)")
            }
            // What the user chose to leave out may well be in a login already.
            // Only logins the import left alone: what it made or changed may hold the row by what another row brought.
            // A row that repeats a skipped one is skipped with it, so it must not be in the vault as it was.
            let skipped = listed.contains(.skipped)
            let held = before.filter { skipped || after.contains($0) }
            if !listed.isEmpty, !(skipped && matched.contains(row.number)),
               held.contains(where: { $0.username.value == row.draft.username && holds($0, excused: []) }) {
                fail(.listedOnlyIfMissing, "row \(row.number) is saved, yet listed: \(listed)")
            }
        }

        if choiceSeed == nil, !updates {
            if isDoubled(before, after) { fail(.notDoubled, "a login is doubled") }
            for start in [[], before] {
                let vault = try self.vault(of: start)
                vault.apply(asCSV.preview(against: start).batch(choices: [:]))
                let first = vault.items
                vault.apply(contents.preview(against: first).batch(choices: [:]))
                if isDoubled(first, vault.items) { fail(.notDoubledAfterCSV, "the CSV file and then the other double a login") }
            }
            let second = try self.vault(of: after)
            second.apply(contents.preview(against: after).batch(choices: [:]))
            if second.items.count != after.count || !after.allSatisfy({ second[$0.id] == $0 }) {
                fail(.onceIsEnough, "importing again changes the vault")
            }
            let old = try self.vault(of: [])
            old.apply(asOldImport.preview(against: []).batch(choices: [:]))
            let again = Self.contents(of: file, isOwnFile: false).preview(against: old.items)
            if !(again.added.isEmpty && again.completions.isEmpty && again.conflicts.isEmpty) {
                fail(.oldImportIsKnown, "what version 0.1 imported is not all known")
            }
        }
        return failures
    }

    /// The first value of the saved `login` that is nowhere in `now`, the same login after the import. Old passwords
    /// may be pushed out of a full history, the oldest first, if the file does not have them or says that it left them.
    private func lost(from login: Credential, in now: Credential, after: [Credential], omitted: [Omission],
                      contents: LoginImport) -> String? {
        let values = CredentialDraft(now)
        /// Whether it is where it was, or filed as a secret field, as an update does with what it replaces.
        func kept(_ value: String, _ current: String) -> Bool {
            value.isEmpty || value == current || values.customFields.contains { $0.isSecret && $0.value == value }
        }
        if !login.title.value.isEmpty, now.title.value != login.title.value { return "title" }
        if !login.urls.value.allSatisfy(now.urls.value.contains) { return "address" }
        if !kept(login.username.value, now.username.value) { return "username" }
        if !kept(login.totpSecret.value, now.totpSecret.value) { return "code" }
        if !now.notes.value.holdsNotes(login.notes.value), !kept(login.notes.value, now.notes.value) { return "note" }
        if !login.customFields.value.allSatisfy(values.holds) { return "field" }
        if !login.tags.value.allSatisfy(now.tags.value.contains) { return "tag" }
        if login.favorite.value, !now.favorite.value { return "favorite" }
        if now.kind != login.kind || now.archived.value != login.archived.value { return "kind or place" }
        if let card = login.card?.details, let new = now.card?.details {
            for path in [\CardDetails.holder, \.number, \.expiry, \.code, \.pin]
            where !kept(card[keyPath: path], new[keyPath: path]) { return "value of a card" }
        }

        let history = now.passwordHistory
        let oldest = history.count == Credential.historyLimit ? history.last?.stamp : nil
        var old = login.passwordHistory
        if !login.password.value.isEmpty {
            old.append(.init(password: login.password.value, stamp: login.password.stamp))
        }
        for entry in old
        where entry.password != now.password.value && !history.contains(where: { $0.password == entry.password }) {
            guard let oldest, entry.stamp < oldest else { return "password" }
            let inFile = contents.rows.filter {
                $0.draft.password == entry.password || $0.history.contains { $0.password == entry.password }
            }
            let isElsewhere = after.contains { $0.password.value == entry.password
                || $0.passwordHistory.contains { $0.password == entry.password } }
            let isSaid = inFile.allSatisfy { row in
                omitted.contains {
                    guard $0.number == row.number else { return false }
                    if case .oldPasswords = $0.what { return true }
                    return $0.what == .skipped
                }
            }
            if !isElsewhere, !isSaid { return "password of the file, pushed out of the history," }
        }
        return nil
    }
}

private extension CardDetails {
    func isHeld(by other: CardDetails) -> Bool {
        (number.isEmpty || CardNumber(number) == CardNumber(other.number))
            && [\CardDetails.holder, \.expiry, \.code, \.pin].allSatisfy {
                self[keyPath: $0].isEmpty || self[keyPath: $0] == other[keyPath: $0]
            }
    }
}
