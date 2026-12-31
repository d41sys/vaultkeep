import Foundation
import Testing
@testable import VaultCore

/// Random vaults and files over alphabets so small that rows and logins run into each other all the time. What an import
/// does is checked against the vault it leaves, never against what the preview says about itself.
@Suite struct ImportPropertyTests {
    @Test func whateverIsImportedIsSavedOrListed() throws {
        for seed in UInt64(0)..<10_000 {
            var random = SplitMix(seed: seed)
            let example = Example(&random)
            guard try example.failure() != nil else { continue }
            let smallest = try example.shrunk()
            Issue.record("seed \(seed): \(try smallest.failure() ?? "")\n\(smallest)")
            return
        }
    }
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

/// One saved login, or one item of the file.
private struct Entry {
    var title = "", username = "", password = "", notes = ""
    var urls: [String] = [], tags: [String] = [], field = "", old: [String] = []
    var full = false

    init(_ random: inout SplitMix) {
        func pick(_ values: [String]) -> String { values.randomElement(using: &random)! }
        title = pick(["", "Mail", "NAS"])
        username = pick(["", "bob"])
        password = pick(["", "one", "two"])
        let addresses = ["https://example.com", "http://example.com", "https://a.example.com", "http://nas.example"]
        for _ in 0..<[0, 1, 1, 1, 2].randomElement(using: &random)! {
            let url = pick(addresses)
            if !urls.contains(url) { urls.append(url) }
        }
        switch Int.random(in: 0..<8, using: &random) {
        case 0: notes = "note"
        case 1: tags = ["tag"]
        case 2: field = "value"
        default: break
        }
        for _ in 0..<[0, 0, 0, 1, 2].randomElement(using: &random)! {
            let value = pick(["one", "two", "older", "oldest"])
            if !old.contains(value) { old.append(value) }
        }
        full = Int.random(in: 0..<6, using: &random) == 0
    }

    var isEmpty: Bool { title.isEmpty && username.isEmpty && password.isEmpty && urls.isEmpty && old.isEmpty }

    var fields: [CustomField] { field.isEmpty ? [] : [CustomField(name: "PIN", value: field, isSecret: true)] }

    mutating func take(oneOf other: Entry, _ random: inout SplitMix) {
        switch Int.random(in: 0..<6, using: &random) {
        case 0: title = other.title
        case 1: username = other.username
        case 2: password = other.password
        case 3: urls = other.urls
        case 4: old = other.old
        default: (notes, tags, field) = (other.notes, other.tags, other.field)
        }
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
        if !field.isEmpty { with { $0.field = "" } }
        if full { with { $0.full = false } }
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
                    + " \($0.notes) \($0.tags) \($0.field)"
            }.joined(separator: "\n")
        }
        return "vault:\n\(show(saved))\nfile\(isOwnFile ? " (VaultKeep's own)" : ""):\n\(show(file))\n"
            + "choices: \(choiceSeed.map { "random, seed \($0)" } ?? (updates ? "update" : "defaults"))"
    }

    func shrunk() throws -> Example {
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
            for candidate in candidates where try candidate.failure() != nil {
                smallest = candidate
                continue search
            }
            return smallest
        }
    }

    // MARK: Running it

    private func vault() throws -> UnlockedVault {
        let vault = try UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1,
                                                                           salt: Data(repeating: 1, count: 16)))
        var batch = LoginBatch()
        batch.added = saved.filter { !$0.isEmpty }.map { entry in
            let old = entry.old + (entry.full ? (entry.old.count..<Credential.historyLimit).map { "full \($0)" } : [])
            return .init(draft: CredentialDraft(title: entry.title, urls: entry.urls, username: entry.username,
                                                password: entry.password, notes: entry.notes,
                                                customFields: entry.fields, tags: entry.tags),
                         oldPasswords: old.enumerated().map {
                             .init(password: $1, stamp: Stamp(millis: UInt64(1000 - $0), counter: 0, node: UUID()))
                         })
        }
        vault.apply(batch)
        return vault
    }

    private var contents: LoginImport {
        let items = file.map { entry in
            var item = OnePasswordItem()
            (item.title, item.username, item.password, item.notes) = (entry.title, entry.username, entry.password, entry.notes)
            (item.urls, item.tags) = (entry.urls, entry.tags)
            item.fields = entry.fields.map { .init(title: $0.name, value: $0.value, isSecret: true) }
            item.history = entry.old.enumerated().map { .init(password: $1, time: Double(1_700_000_000 - $0)) }
            return item
        }
        let read = LoginImport(onePassword: items)
        return LoginImport(sourceName: read.sourceName, isOwnFile: isOwnFile, rows: read.rows,
                           unreadable: read.unreadable, empty: read.empty, keptColumns: [], leftOut: [],
                           unusableCodes: [], names: read.names)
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

    /// The first promise this breaks, if any.
    func failure() throws -> String? {
        let vault = try vault(), contents = contents
        let before = vault.credentials
        let preview = contents.preview(against: before)
        for logins in [before, before.reversed(), before.shuffled()] {
            let other = contents.preview(against: logins)
            guard signature(other) == signature(preview) else { return "the preview is not always the same" }
        }
        let choices = choices(preview)
        let omitted = preview.notImported(choices: choices)
        vault.apply(preview.batch(choices: choices))
        let after = vault.credentials

        let touched = after.count { login in before.first { $0.id == login.id } != login }
        guard touched == preview.importCount(choices: choices) else {
            return "the button says \(preview.importCount(choices: choices)), \(touched) logins are touched"
        }

        // Rows the import leaves alone because the vault has them.
        let left = Set(preview.alreadySaved
            + (preview.completions + preview.conflicts).filter { $0.isBlocked && $0.allowed(choices[$0.number] ?? $0.defaultChoice) == .skip }.map(\.number))
        let matched = Set((preview.completions + preview.conflicts).map(\.number))
        for row in contents.rows {
            let listed = omitted.filter { $0.number == row.number }.map(\.what)
            let draft = row.draft
            /// Whether the login has the row, but for what `listed` excuses.
            func holds(_ login: Credential, excused listed: [Omission.What]) -> Bool {
                let old = Set(login.passwordHistory.map(\.password)).union([login.password.value])
                let lost = listed.reduce(0) { if case .oldPasswords(let count) = $1 { $0 + count } else { $0 } }
                let password = draft.password.isEmpty || login.password.value == draft.password
                    || !left.contains(row.number) && old.contains(draft.password)
                return (row.madeUpTitle || draft.title.isEmpty || login.title.value == draft.title
                            || listed.contains(.title(draft.title)))
                    && draft.urls.allSatisfy { login.urls.value.contains($0) || listed.contains(.address($0)) }
                    && (draft.username.isEmpty || login.username.value == draft.username)
                    && password && login.notes.value.holdsNotes(draft.notes)
                    && draft.tags.allSatisfy(login.tags.value.contains)
                    && draft.customFields.allSatisfy(CredentialDraft(login).holds)
                    && row.history.count { !old.contains($0.password) } <= lost
            }
            if !listed.contains(.skipped), !after.contains(where: { holds($0, excused: listed) }) {
                return "row \(row.number) is neither saved nor listed: \(listed)"
            }
            // What the user chose to leave out may well be in a login already.
            // Only logins the import left alone: what it made or changed may hold the row by what another row brought.
            // A row that repeats a skipped one is skipped with it, so it must not be in the vault as it was.
            let skipped = listed.contains(.skipped)
            let held = before.filter { skipped || after.contains($0) }
            if !listed.isEmpty, !(skipped && matched.contains(row.number)),
               held.contains(where: {
                   $0.username.value == draft.username && (draft.password.isEmpty || $0.password.value == draft.password)
                       && holds($0, excused: [])
               }) {
                return "row \(row.number) is saved, yet listed: \(listed)"
            }
        }

        if choiceSeed == nil, !updates {
            let again = contents.preview(against: after)
            vault.apply(again.batch(choices: [:]))
            guard vault.credentials == after else { return "importing again changes the vault" }
        }
        return nil
    }
}
