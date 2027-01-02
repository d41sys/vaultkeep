import Foundation
import Testing
import VaultCore
import VaultPlatform

#if DEBUG
/// The running app with items of each kind, two of one title and one in the archive, and a user who allows.
@MainActor
private func appWithItems() async throws -> RunningApp {
    let app = try RunningApp()
    app.turnOnAccess()
    try await app.createVault()
    for draft in [
        CredentialDraft(title: "Router", username: "admin", password: "login-secret"),
        CredentialDraft(title: "Bank", username: "ann", password: "login-secret"),
        CredentialDraft(title: "bank", notes: "note-secret", kind: .note),
        CredentialDraft(title: "Visa", kind: .card, card: CardDetails(number: "4111 1111 1111 1111")),
        CredentialDraft(title: "Old mail", username: "bob", password: "login-secret", archived: true),
    ] { try app.session.add(draft) }
    app.user = .allows
    return app
}

@MainActor
private func item(_ title: String, _ kind: ItemKind? = nil, in app: RunningApp) throws -> Credential {
    try #require(app.session.vault?.items.first { $0.title.value == title && (kind == nil || $0.kind == kind) })
}

@MainActor
private func deleted(in app: RunningApp) throws -> Set<String> {
    Set(try #require(app.session.vault).recentlyDeleted.map(\.title.value))
}

private struct Moved: Decodable, Equatable {
    var id: UUID
    var changed: Bool
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct MoveTests {
    @Test func archivingMovesEveryItemNamedAndUnarchivingBringsItBack() async throws {
        let app = try await appWithItems()
        let ids = [try item("Visa", in: app).id, try item("Router", in: app).id]
        let lines = ids.map { $0.uuidString + "\n" }.joined()

        let archived = try await app.vaultkeep("archive", "visa", ids[1].uuidString)
        #expect(archived.exitCode == 0)
        #expect(archived.text == lines)
        #expect(try item("Visa", in: app).archived.value)
        #expect(try item("Router", in: app).archived.value)
        #expect(app.asked.last?.action == "Put in the archive: the card “Visa” and the login “Router” with the username “admin”")
        #expect(app.asked.last?.coversSession == true)

        let back = try await app.vaultkeep("unarchive", "Visa", "Router")
        #expect(back.exitCode == 0)
        #expect(back.text == lines)
        #expect(try !item("Visa", in: app).archived.value)
        #expect(app.asked.count == 1)
    }

    @Test func anItemThatIsThereAlreadyIsLeftAsItIs() async throws {
        let app = try await appWithItems()
        let old = try item("Old mail", in: app), visa = try item("Visa", in: app)

        let result = try await app.vaultkeep("archive", "Old mail", "Visa", "VISA", "--json")

        #expect(result.exitCode == 0)
        #expect(try JSONDecoder().decode([Moved].self, from: Data(result.text.utf8))
                == [Moved(id: old.id, changed: false), Moved(id: visa.id, changed: true)])
        #expect(try item("Old mail", in: app) == old)
        let again = try await app.vaultkeep("archive", "Old mail")
        #expect(again.exitCode == 0)
        #expect(again.errorText.contains("Nothing was changed"))
    }

    @Test func deletingMovesToRecentlyDeletedAndOnToTheDisk() async throws {
        let app = try await appWithItems()
        let ids = [try item("Old mail", in: app).id, try item("Router", in: app).id]

        let result = try await app.vaultkeep("delete", "Old mail", "Router")

        #expect(result.exitCode == 0)
        #expect(result.text == ids.map { $0.uuidString + "\n" }.joined())
        #expect(try deleted(in: app) == ["Old mail", "Router"])
        #expect(try !app.titlesOnDisk().contains("Router"))
        #expect(app.asked.last?.action == "Delete: the login “Old mail” with the username “bob” and the login “Router” with the username “admin”")
        // Deleted once, it has no name any more.
        #expect(try await app.vaultkeep("delete", "Router").exitCode == 13)
    }

    @Test(arguments: [["delete", "Router", "Nothing"], ["archive", "Router", "Nothing"]])
    func oneNameThatMatchesNothingStopsThemAll(command: [String]) async throws {
        let app = try await appWithItems()
        let before = try #require(app.session.vault).items

        let result = try await app.vaultkeep(command)

        #expect(result.exitCode == 13)
        #expect(result.text == "")
        #expect(result.errorText.contains("Nothing was changed, because of “Nothing”"))
        #expect(app.session.vault?.items == before)
    }

    @Test func aLoginAndANoteOfOneTitleAreNotClear() async throws {
        let app = try await appWithItems()
        let note = try item("bank", .note, in: app)

        let unclear = try await app.vaultkeep("delete", "Router", "Bank")
        #expect(unclear.exitCode == 14)
        #expect(unclear.errorText.contains(note.id.uuidString))
        #expect(try deleted(in: app).isEmpty)

        #expect(try await app.vaultkeep("delete", "Bank", "--kind", "note").exitCode == 0)
        #expect(try deleted(in: app) == ["bank"])
    }

    @Test func everyDeleteIsAskedAboutAndApprovesNothingElse() async throws {
        let app = try await appWithItems()

        #expect(try await app.vaultkeep("delete", "Router").exitCode == 0)
        #expect(app.asked.last?.coversSession == false)
        #expect(app.asked.last?.isAlwaysAsked == true)
        #expect(app.commands.grants.isEmpty)

        #expect(try await app.vaultkeep("list").exitCode == 0)
        #expect(app.asked.count == 2)
        #expect(try await app.vaultkeep("delete", "Visa").exitCode == 0)
        #expect(app.asked.count == 3)

        app.user = .refuses
        #expect(try await app.vaultkeep("delete", "Old mail").exitCode == 12)
        #expect(try deleted(in: app) == ["Router", "Visa"])
    }

    /// Who is approved can read the vault anyway, and need not bother the user with a wrong name.
    @Test func aWrongNameInAnApprovedTerminalIsNotAskedAbout() async throws {
        let app = try await appWithItems()
        #expect(try await app.vaultkeep("list").exitCode == 0)

        #expect(try await app.vaultkeep("delete", "Nothing").exitCode == 13)
        #expect(app.asked.count == 1)
    }

    /// Neither may be let in by the answer to the other.
    @Test(arguments: [(["list"], ["delete", "Router"]), (["delete", "Router"], ["list"])])
    func aDeleteSharesNoPrompt(open: [String], second: [String]) async throws {
        let app = try await appWithItems()
        app.user = .ignores
        async let first = app.vaultkeep(open)
        let prompt = try await app.prompt()

        #expect(try await app.vaultkeep(second).exitCode == 12)
        #expect(try deleted(in: app).isEmpty)

        app.commands.answer(prompt.id, allow: true)
        #expect(try await first.exitCode == 0)
    }

    @Test func aNameThatMeansAnotherItemByTheTimeOfTheAnswerDeletesNothing() async throws {
        let app = try await appWithItems()
        app.user = .ignores
        async let running = app.vaultkeep("delete", "Router")
        let prompt = try await app.prompt()
        try app.session.delete(item("Router", in: app).id)
        try app.session.add(CredentialDraft(title: "Router", username: "new", password: "login-secret"))

        app.commands.answer(prompt.id, allow: true)

        #expect(try await running.exitCode == 12)
        #expect(try item("Router", in: app).username.value == "new")
    }

    @Test func moreItemsThanThePromptCanNameAreRefused() async throws {
        let app = try await appWithItems()
        let titles = (0..<40).map { "An item with a fairly long title, number \($0)" }
        for title in titles { try app.session.add(CredentialDraft(title: title)) }

        let result = try await app.vaultkeep(["delete"] + titles)

        #expect(result.exitCode == 64)
        #expect(app.asked.isEmpty)
        #expect(try deleted(in: app).isEmpty)
    }

    @Test(arguments: [["delete"], ["delete", ""], ["archive", "Router", "Visa", "--username", "admin"]])
    func wrongUsage(command: [String]) async throws {
        let app = try await appWithItems()
        #expect(try await app.vaultkeep(command).exitCode == 64)
        #expect(app.asked.isEmpty)
    }
}
#endif
