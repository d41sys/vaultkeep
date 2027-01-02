import Foundation
import Testing
@testable import VaultCore

/// Searches under a name: what they find, and how their words follow a tag.
@Suite struct KeptSearchTests {
    private func vault(_ drafts: [CredentialDraft]) throws -> UnlockedVault {
        let vault = try UnlockedVault.create(
            password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: randomBytes(16)))
        for draft in drafts { vault.add(draft) }
        return vault
    }

    private func example() throws -> UnlockedVault {
        try vault([
            CredentialDraft(title: "GitHub", urls: ["https://github.com"], username: "ada", tags: ["Work"]),
            CredentialDraft(title: "Payroll", username: "ada", totpSecret: "JBSWY3DPEHPK3PXP", tags: ["work"]),
            CredentialDraft(title: "School", tags: ["Homework"]),
            CredentialDraft(title: "Router", tags: ["work"], kind: .note),
            CredentialDraft(title: "Old Job", tags: ["work"], archived: true),
        ])
    }

    // MARK: Renaming a tag in the words

    @Test(arguments: [
        ("tag:work", "tag:job"), ("tag:work -has:code", "tag:job -has:code"), ("-tag:work bank", "-tag:job bank"),
        ("TAG:WORK", "TAG:job"), ("tag:\"work\"", "tag:\"job\""), ("-tag:\"Work\"x", "-tag:\"job\"x"),
        ("tag:\"work", "tag:\"job\""), ("  tag:work \t tag:Work  ", "  tag:job \t tag:job  "),
        // Parts of a tag, and the word elsewhere.
        ("tag:wor", "tag:wor"), ("tag:homework", "tag:homework"), ("tag:\"work now\"", "tag:\"work now\""),
        ("work", "work"), ("\"tag:work\"", "\"tag:work\""), ("title:work user:work", "title:work user:work"),
        ("tag: work", "tag: work"), ("x-tag:work", "x-tag:work"), ("", ""),
        // Signs that are written in two ways stay as they are written.
        ("cafe\u{301} tag:work caf\u{E9}", "cafe\u{301} tag:job caf\u{E9}"),
    ])
    func onlyATermWithTheWholeNameChanges(text: String, renamed: String) {
        #expect(Array(ItemSearch.renamingTag("work", to: "job", in: text).utf8) == Array(renamed.utf8))
    }

    @Test(arguments: [
        ("work", "side job", "-tag:work x", "-tag:\"side job\" x"),
        ("side  job", "work", "tag:\"Side job\" x", "tag:\"work\" x"),
        ("Hà Nội", "Huế", "tag:\"ha noi\" a", "tag:\"Huế\" a"),
        ("work", "27\"", "tag:work", "tag:27\""),
        // Cannot be written in a search, so the words stay and the page says that the tag is gone.
        ("work", "27\" screen", "a tag:work", "a tag:work"), ("work", "\"x\"", "tag:work", "tag:work"),
    ])
    func aNameWithSpacesGetsQuotes(old: String, new: String, text: String, renamed: String) {
        #expect(Array(ItemSearch.renamingTag(old, to: new, in: text).utf8) == Array(renamed.utf8))
    }

    @Test func aRenamedTermFindsTheRenamedTag() throws {
        for tag in ["job", "side job", "a:b", "-x", "tag:", "27\""] {
            let item = try #require(try vault([CredentialDraft(title: "A", tags: [tag])]).items.first)
            #expect(item.matches(ItemSearch.renamingTag("work", to: tag, in: "tag:work")), "\(tag)")
        }
    }

    @Test(arguments: [
        ("", "a", "a"), ("is:archived", "", "is:archived"), ("is:archived", "a b", "is:archived a b"),
        ("tag:\"side jo", "a", "tag:\"side jo\" a"), ("tag:\"side job\"", "a", "tag:\"side job\" a"), ("27\"", "a", "27\" a"),
    ])
    func twoSearchesBecomeOne(words: String, more: String, joined: String) {
        #expect(ItemSearch.joining(words, more) == joined)
    }

    // MARK: What it finds

    @Test(arguments: [
        ("tag:work -has:code", ["GitHub", "Router", "School"]), ("tag:work is:archived", ["Old Job"]),
        ("job", []), ("-is:archived ada", ["GitHub", "Payroll"]),
    ])
    func itFindsWhatIsOutsideTheArchiveUnlessItAsksForIt(text: String, titles: [String]) throws {
        let search = KeptSearch(name: "Mine", text: text)
        #expect(try search.items(among: example().items).map(\.title.value) == titles)
    }

    @Test func aTagThatNoItemHasIsNamed() throws {
        let items = try example().items
        func missing(_ text: String) -> String? { ItemSearch(text).missingTag(in: items) }
        #expect(missing("tag:work -has:code") == nil)
        // A part of a tag is enough.
        #expect(missing("tag:home") == nil)
        #expect(missing("tag:work tag:\"Side Job\"") == "Side Job")
        #expect(missing("-tag:gone bank") == nil)
        #expect(missing("gone") == nil)
    }

    @Test func aNameOfItsOwnAndWordsAreNeededAndTwentyAreTheMost() {
        func kept(_ names: String...) -> [KeptSearch] { names.map { KeptSearch(name: $0, text: "a") } }
        #expect(kept("Work", "Home").problem == nil)
        #expect(kept("Work", " WORK ").problem == .nameTaken)
        #expect(kept("Work", " \t").problem == .noName)
        for text in ["", " ", "tag:"] { #expect([KeptSearch(name: "Work", text: text)].problem == .noWords) }
        let twenty = (1...20).map { KeptSearch(name: "\($0)", text: "a") }
        #expect(twenty.problem == nil)
        #expect((twenty + kept("Work")).problem == .tooMany)
    }

    // MARK: Commands

    @Test func listFindsWhatTheKeptSearchFindsAndNarrowsIt() throws {
        let vault = try example()
        let kept = [KeptSearch(name: "Work, no code", text: "tag:work -has:code"), KeptSearch(name: "Left", text: "is:archived")]
        func titles(_ request: CommandRequest) throws -> [String] {
            guard case .logins(let found) = try vault.answer(request, keptSearches: kept) else { return ["?"] }
            return found.map(\.title)
        }
        #expect(try titles(.list(query: nil, url: nil, search: "work, NO code")) == kept[0].items(among: vault.items).map(\.title.value))
        #expect(try titles(.list(query: "ada", url: nil, search: "Work, no code")) == ["GitHub"])
        #expect(try titles(.list(query: nil, url: nil, kind: .note, search: "Work, no code")) == ["Router"])
        #expect(try titles(.list(query: nil, url: nil, archived: true, search: "Work, no code")) == ["Old Job"])
        #expect(try titles(.list(query: nil, url: "https://github.com", search: "Work, no code")) == ["GitHub"])
        #expect(try titles(.list(query: nil, url: nil, search: "Left")) == ["Old Job"])
        #expect(throws: CommandError.noSuchSearch(["Work, no code", "Left"])) { try titles(.list(query: nil, url: nil, search: "Work")) }
    }

    /// The key is only there when a search is named, and one that does not know it reads the rest.
    @Test func aRequestWithoutAKeptSearchIsWhatItWasBefore() throws {
        let plain = CommandRequest.list(query: "a", url: nil, kind: .card, archived: true)
        #expect(try !String(decoding: JSONEncoder().encode(plain), as: UTF8.self).contains("search"))
        let old = Data(#"{"list":{"query":"a","kind":"card","archived":true}}"#.utf8)
        #expect(try JSONDecoder().decode(CommandRequest.self, from: old) == plain)
        let named = CommandRequest.list(query: nil, url: nil, search: "Work")
        #expect(try JSONDecoder().decode(CommandRequest.self, from: JSONEncoder().encode(named)) == named)
    }
}
