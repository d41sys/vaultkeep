import Foundation
import LocalTransport
import Testing
@testable import VaultCore
import VaultPlatform

#if DEBUG
private let secrets = ["login-secret", "note-secret", "4111 1111 1111 1111", "code-032", "pin-0077", "field-secret", "gone-secret"]

/// The running app with a login, a secure note and a card, some of one title, others in the archive, and one of each
/// kind in Recently Deleted.
@MainActor
private func appWithItems() async throws -> RunningApp {
    let app = try RunningApp()
    app.turnOnAccess()
    try await app.createVault()
    for draft in [
        CredentialDraft(title: "Bank", urls: ["https://bank.example.com"], username: "ann", password: "login-secret"),
        CredentialDraft(title: "bank", notes: "note-secret\nnhà số 9", kind: .note),
        CredentialDraft(title: "Alarm", notes: "note-secret\nsecond", tags: ["home"], kind: .note),
        CredentialDraft(title: "Visa", notes: "blue", customFields: [.init(name: "Key", value: "field-secret", isSecret: true)], kind: .card,
                        card: CardDetails(holder: "NGUYỄN A", number: "4111 1111 1111 1111", expiry: "08/27", code: "code-032", pin: "pin-0077")),
        CredentialDraft(title: "Old mail", urls: ["https://old.example"], username: "bob", password: "login-secret", archived: true),
        CredentialDraft(title: "Old note", notes: "note-secret", kind: .note, archived: true),
    ] { try app.session.add(draft) }
    for kind in [ItemKind.login, .note, .card] {
        let id = try app.session.add(CredentialDraft(title: "Gone \(kind)", password: kind == .login ? "gone-secret" : "",
                                                     notes: "gone-secret", kind: kind, card: CardDetails(number: "4222222222222"))).id
        try app.session.delete(id)
    }
    app.user = .allows
    return app
}

@MainActor
private func id(of title: String, in app: RunningApp) throws -> String {
    try #require(app.session.vault?.items.first { $0.title.value == title }).id.uuidString
}

private func object(_ result: CLIResult) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: result.output) as? [String: Any])
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct ItemWriteTests {
    private func run(_ app: RunningApp, _ arguments: String..., input: String = "") async throws -> CLIResult {
        try await app.vaultkeep(arguments, input: Data(input.utf8))
    }

    private func item(_ title: String, in app: RunningApp) throws -> Credential {
        try #require(app.session.vault?.items.first { $0.title.value == title })
    }

    @Test func aNoteOfSeveralLinesComesBackByteForByte() async throws {
        let app = try await appWithItems(), text = "  mật khẩu\te\u{301}\r\n\n\"two\"  \n\n"
        let added = try await run(app, "add", "--kind", "note", "--title", "Router", "--tag", "home", "--notes-stdin", input: text + "\n")
        #expect(added.exitCode == 0)
        #expect(added.text == "\(try id(of: "Router", in: app))\n")
        #expect(app.asked.last?.action == "Add the secure note “Router”")
        let note = try item("Router", in: app)
        #expect(note.kind == .note && note.tags.value == ["home"] && note.notes.value.hasSameBytes(as: text))
        let got = try await run(app, "get", "Router", "--kind", "note", "--field", "notes")
        #expect(got.output == Data((text + "\n").utf8))
        // Not an argument, and not in what is said.
        #expect(!added.errorText.contains("khẩu"))

        let again = try await run(app, "add", "--kind", "note", "--title", "router", "--notes-stdin", input: "x")
        #expect(again.exitCode == 15)
    }

    @Test func aCardIsSavedFromStandardInputAndAWrongCheckDigitIsSaid() async throws {
        let app = try await appWithItems()
        let added = try await run(app, "add", "--kind", "card", "--title", "Blue", "--name-on-card", "ADA", "--expiry", "8/2027",
                                  "--card-stdin", input: #"{"number": "4111 1111 1111 1112", "code": "007"}"#)
        #expect(added.exitCode == 0)
        #expect(added.errorText.contains("does not look like a card number") && !added.errorText.contains("1112"))
        #expect(try item("Blue", in: app).card?.details
                == CardDetails(holder: "ADA", number: "4111 1111 1111 1112", expiry: "08/2027", code: "007", pin: ""))

        let edited = try await run(app, "edit", "Blue", "--kind", "card", "--card-stdin", input: #"{"number":"4111111111111111","code":""}"#)
        #expect(edited.exitCode == 0 && !edited.errorText.contains("look like"))
        // The first approval lets the session in for both.
        #expect(app.asked.last?.action == "Add the card “Blue”")
        #expect(try item("Blue", in: app).card?.details == CardDetails(holder: "ADA", number: "4111111111111111", expiry: "08/2027", code: "", pin: ""))
    }

    @Test func anEditOfAnotherKindNeverChangesALoginOfTheSameTitle() async throws {
        let app = try await appWithItems(), login = try item("Bank", in: app)
        let edited = try await run(app, "edit", "Bank", "--kind", "note", "--notes-stdin", input: "new")
        #expect(edited.exitCode == 0)
        #expect(try item("bank", in: app).notes.value == "new")
        #expect(try item("Bank", in: app) == login)
        // And the other way round.
        #expect(try await run(app, "edit", "Alarm", "--new-title", "x").exitCode == 13)
        #expect(try await run(app, "edit", "Visa", "--kind", "note", "--new-title", "x").exitCode != 0)
        #expect(try item("Visa", in: app).kind == .card)
    }

    @Test(arguments: [
        ["add", "--kind", "note", "--title", "N"],
        ["add", "--kind", "note", "--title", "N", "--notes-stdin", "--username", "u"],
        ["add", "--kind", "card", "--title", "N", "--card-stdin", "--generate"],
        ["add", "--kind", "card", "--title", "N", "--card-stdin", "--notes-stdin"],
        ["add", "--kind", "card", "--title", "N", "--card-stdin", "--expiry", "13/2027"],
        ["add", "--title", "N", "--card-stdin"],
        ["edit", "Visa", "--kind", "card"],
        ["edit", "Visa", "--kind", "card", "--url", "a.test"],
        ["edit", "Alarm", "--kind", "note", "--clear-notes"],
        ["edit", "Bank", "--expiry", "08/27"],
        ["add", "--kind", "card", "--title", "N", "--number", "4111111111111111"],
    ])
    func whatDoesNotBelongTogetherIsRefused(arguments: [String]) async throws {
        let app = try await appWithItems(), before = app.session.vault?.items
        let result = try await app.vaultkeep(arguments, input: Data(#"{"number":"4111111111111111"}"#.utf8))
        #expect(result.exitCode == 64 && result.text.isEmpty)
        #expect(app.session.vault?.items == before)
    }

    @Test(arguments: ["", "4111", "[]", "{}", #"{"number":4111}"#, #"{"cvv":"1"}"#])
    func standardInputThatIsNoCardIsRefusedWithoutSayingIt(input: String) async throws {
        let app = try await appWithItems(), before = app.session.vault?.items
        let result = try await run(app, "add", "--kind", "card", "--title", "N", "--card-stdin", input: input)
        #expect(result.exitCode == 64 && !result.errorText.contains("4111") && !result.errorText.contains("cvv"))
        #expect(app.session.vault?.items == before)
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct ItemTests {
    @Test func listShowsEveryKindAndNothingOfTheArchiveOrRecentlyDeleted() async throws {
        let app = try await appWithItems()

        let all = try await app.vaultkeep("list")

        #expect(all.text.split(separator: "\n").sorted() == [
            "Alarm\t\t\tnote", "Bank\tann\thttps://bank.example.com", "Visa\t1111\t\tcard", "bank\t\t\tnote",
        ])
        #expect(try await app.vaultkeep("list", "--archived").text
            == "Old mail\tbob\thttps://old.example\nOld note\t\t\tnote\n")
        #expect(app.asked.last?.action == "List your items")
    }

    @Test(arguments: [(["--kind", "login"], ["Bank"]), (["--kind", "note"], ["Alarm", "bank"]), (["--kind", "card"], ["Visa"]),
                      (["--kind", "note", "--archived"], ["Old note"]), (["--kind", "card", "--archived"], []),
                      (["--url", "bank.example.com"], ["Bank"]), (["--url", "old.example"], []),
                      (["--url", "old.example", "--archived"], ["Old mail"]), (["nguyen"], ["Visa"]), (["nha so 9"], ["bank"]),
                      (["gone"], [])] as [([String], [String])])
    func filtersNarrowTheList(arguments: [String], titles: [String]) async throws {
        let app = try await appWithItems()

        let result = try await app.vaultkeep(["list"] + arguments)

        #expect(result.exitCode == 0)
        #expect(result.text.split(separator: "\n").map { String($0.prefix { $0 != "\t" }) }.sorted() == titles)
    }

    @Test(arguments: [["--kind", "passport"], ["--kind", "note", "--url", "bank.example.com"]])
    func aFilterThatCannotBeIsWrongUsage(arguments: [String]) async throws {
        let app = try await appWithItems()

        #expect(try await app.vaultkeep(["list"] + arguments).exitCode == 64)
    }

    @Test func listAsJSONHasEachKindUnderItsKeyAndNothingSecret() async throws {
        let app = try await appWithItems()

        let result = try await app.vaultkeep("list", "--json")

        let lists = try #require(try JSONSerialization.jsonObject(with: result.output) as? [String: [[String: Any]]])
        #expect(lists["logins"]?.map { $0["title"] as? String } == ["Bank"])
        #expect(lists["notes"]?.count == 2 && lists["notes"]?.allSatisfy { $0["kind"] as? String == "note" } == true)
        #expect(lists["cards"]?.map { $0["last-digits"] as? String } == ["1111"])
        for secret in secrets { #expect(!result.text.contains(secret)) }
    }

    @Test func aCardShowsItsNumbersOnlyWhenAsked() async throws {
        let app = try await appWithItems()

        #expect(try await app.vaultkeep("get", "visa").text == """
            id: \(try id(of: "Visa", in: app))
            kind: card
            title: Visa
            holder: NGUYỄN A
            number: (hidden)
            expiry: 08/27
            code: (hidden)
            pin: (hidden)
            custom:Key: (hidden)
            notes:
            blue

            """)
        #expect(app.asked.last?.action == "Show the card “visa”, without its secrets")

        let hidden = try await app.vaultkeep("get", "visa", "--json")
        #expect(try object(hidden)["hidden"] as? [String] == ["number", "code", "pin", "custom:Key"])
        for secret in secrets { #expect(!hidden.text.contains(secret)) }

        let shown = try object(try await app.vaultkeep("get", "visa", "--json", "--reveal"))
        #expect(["holder", "number", "expiry", "code", "pin", "kind"].map { shown[$0] as? String }
            == ["NGUYỄN A", "4111 1111 1111 1111", "08/27", "code-032", "pin-0077", "card"])
    }

    @Test func theTextOfANoteIsASecret() async throws {
        let app = try await appWithItems()

        let hidden = try await app.vaultkeep("get", "Alarm")
        #expect(hidden.text.hasSuffix("tags: home\nnotes: (hidden)\n"))
        let json = try object(try await app.vaultkeep("get", "Alarm", "--json"))
        #expect(json["notes"] == nil)
        #expect(json["hidden"] as? [String] == ["notes"])

        #expect(try await app.vaultkeep("get", "Alarm", "--reveal").text.hasSuffix("notes:\nnote-secret\nsecond\n"))
    }

    @Test(arguments: [("Visa", "number", "4111 1111 1111 1111"), ("Visa", "holder", "NGUYỄN A"), ("Visa", "expiry", "08/27"),
                      ("Visa", "code", "code-032"), ("Visa", "pin", "pin-0077"), ("Alarm", "notes", "note-secret\nsecond")])
    func oneFieldIsReadAndCopiedByItsName(item: String, field: String, value: String) async throws {
        let app = try await appWithItems()
        let kind = item == "Visa" ? "card" : "note"

        #expect(try await app.vaultkeep("get", item, "--kind", kind, "--field", field).text == value + "\n")
        #expect(try await app.vaultkeep("copy", item, "--kind", kind, "--field", field).exitCode == 0)
        #expect(app.pasteboard.string(forType: .string) == value)
    }

    @Test(arguments: [("Visa", "number", "4111 1111 1111 1111", "card"), ("Alarm", "text", "note-secret\nsecond", "secure note"),
                      ("Bank", "password", "login-secret", "login")])
    func copyTakesWhatMattersMostInTheItem(item: String, field: String, value: String, kind: String) async throws {
        let app = try await appWithItems()

        #expect(try await app.vaultkeep("copy", item, "--kind", kind == "secure note" ? "note" : kind).exitCode == 0)

        #expect(app.pasteboard.string(forType: .string) == value)
        #expect(app.asked.last?.action == "Copy the \(field) of the \(kind) “\(item)” to the clipboard")
    }

    @Test(arguments: [["get", "Visa", "--kind", "card", "--field", "password"], ["get", "Bank", "--field", "number"], ["totp", "Visa"],
                      ["edit", "Visa", "--new-username", "x"], ["get", "Bank", "--kind", "card"], ["get", "Old mail"],
                      ["get", "Visa", "--archived"]])
    func whatTheItemDoesNotHaveExitsWith13(arguments: [String]) async throws {
        let app = try await appWithItems()

        let result = try await app.vaultkeep(arguments)

        #expect(result.exitCode == 13)
        #expect(result.text.isEmpty)
    }

    /// A script whose login is gone must not go on with the secret of something else.
    @Test(arguments: [["copy", "Alarm"], ["copy", "visa"], ["copy", "Visa", "--field", "notes"], ["get", "Alarm", "--field", "notes"]])
    func aValueOfAnotherKindIsTakenByItsTitleOnlyIfTheKindIsGiven(arguments: [String]) async throws {
        let app = try await appWithItems()
        let before = app.pasteboard.string(forType: .string)

        let result = try await app.vaultkeep(arguments)

        #expect(result.exitCode == 13 && result.text.isEmpty)
        #expect(result.errorText.hasSuffix("No login matches, but a secure note or card does. Name it by its identifier, or with --kind note or --kind card where the command takes that.\n"))
        #expect(app.pasteboard.string(forType: .string) == before)
    }

    @Test func anIdentifierGoesBeforeALoginOfThatTitle() async throws {
        let app = try await appWithItems()
        let note = try id(of: "Alarm", in: app)
        try app.session.add(CredentialDraft(title: note, password: "login-secret"))

        #expect(try await app.vaultkeep("get", note, "--field", "notes").text == "note-secret\nsecond\n")
        #expect(app.asked.last?.action == "Read the text of the secure note “Alarm”")
        #expect(try await app.vaultkeep("copy", note).exitCode == 0)
        #expect(app.pasteboard.string(forType: .string) == "note-secret\nsecond")
    }

    /// A script that asks for a login gets that login, whatever else has its title.
    @Test func aLoginGoesBeforeANoteOfItsTitle() async throws {
        let app = try await appWithItems()

        #expect(try await app.vaultkeep("get", "bank", "--field", "password").text == "login-secret\n")
        #expect(try await app.vaultkeep("get", "bank", "--kind", "note", "--field", "notes").text == "note-secret\nnhà số 9\n")
        #expect(try await app.vaultkeep("get", try id(of: "bank", in: app), "--field", "notes").text == "note-secret\nnhà số 9\n")
    }

    @Test(arguments: [(["get", "Alarm", "--reveal"], "Show the secure note “Alarm”, with its text and other secrets"),
                      (["get", "bank", "--kind", "note", "--field", "notes"], "Read the text of the secure note “bank”"),
                      (["get", "Visa", "--kind", "card", "--field", "code"], "Read the security code of the card “Visa”"),
                      (["list", "--kind", "card"], "List your cards"), (["list", "--archived"], "List the items in your archive"),
                      (["list", "--url", "bank.example.com"], "List your logins for the website “bank.example.com”")])
    func thePromptSaysWhatIsRead(arguments: [String], action: String) async throws {
        let app = try await appWithItems()

        _ = try await app.vaultkeep(arguments)

        #expect(app.asked.last?.action == action)
    }

    @Test func theArchiveIsReadOnlyIfAskedFor() async throws {
        let app = try await appWithItems()

        let result = try await app.vaultkeep("get", "old mail", "--archived")
        #expect(result.text.contains("archived: yes\n"))
        #expect(try await app.vaultkeep("get", "old mail", "--archived", "--field", "password").text == "login-secret\n")
    }

    @Test(arguments: [["get"], ["copy"]])
    func recentlyDeletedIsNeverFound(command: [String]) async throws {
        let app = try await appWithItems()
        let deleted = try #require(app.session.vault?.recentlyDeleted)
        #expect(deleted.count == 3)

        for name in deleted.flatMap({ [$0.title.value, $0.id.uuidString] }) {
            for extra in [[], ["--archived"]] {
                let result = try await app.vaultkeep(command + [name] + extra)
                #expect(result.exitCode == 13)
                #expect(!result.errorText.contains("gone-secret"))
            }
        }
    }

    /// What is not asked for does not leave the app, so it is looked at on the socket itself.
    @Test func aPlainGetCarriesNoSecretOverTheSocket() async throws {
        let app = try await appWithItems()
        let client = LocalSocketClient(path: app.socket, maxMessageLength: CommandProtocol.maxMessageLength)

        for name in ["Visa", "Alarm"] {
            let request = CommandProtocol.encode(CommandRequest.get(LoginName(name), reveal: false))
            let reply = try await blocking {
                try client.exchange(request) { String(decoding: $0, as: UTF8.self).contains("waitingForApproval") }
            }
            for secret in secrets { #expect(!String(decoding: reply, as: UTF8.self).contains(secret)) }
        }
    }

    @Test func aFileIsReadLikeTheApp() async throws {
        let app = try await appWithItems()
        _ = try await app.vaultkeep("list")
        for command in [["list"], ["list", "--json"], ["list", "--archived"], ["list", "--kind", "card"], ["get", "Visa"],
                        ["get", "Visa", "--reveal", "--json"], ["get", "Alarm", "--kind", "note", "--field", "notes"], ["get", "Alarm", "--field", "notes"], ["get", "Bank"],
                        ["get", "Old note", "--archived", "--reveal"], ["get", "Gone note"]] {
            let asked = try await app.vaultkeep(command)
            let read = try await vaultkeep(command + ["--vault", app.vaultFile.path(percentEncoded: false), "--password-stdin"],
                                           input: Data("correct horse".utf8))
            #expect(read.text == asked.text, "\(command)")
            #expect(read.errorText == asked.errorText, "\(command)")
            #expect(read.exitCode == asked.exitCode, "\(command)")
        }
    }

    /// The file that version 0.1.1 wrote, which stays as it is.
    @Test func aFileOfVersionOneIsRead() async throws {
        let file = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../format-1.vaultkeep")
        let before = try Data(contentsOf: file)

        let result = try await vaultkeep(["list", "--vault", file.path(percentEncoded: false), "--password-stdin"],
                                         input: Data("correct horse".utf8))

        #expect(result.exitCode == 0)
        #expect(result.text.split(separator: "\n").map { $0.prefix { $0 != "\t" } } == ["Mail", "Ngân hàng"])
        #expect(try Data(contentsOf: file) == before)
    }
}
#endif
