import Foundation
import Testing
import VaultCore
import VaultPlatform

#if DEBUG
/// `list --search`, which names a search kept in the app.
@Suite(.timeLimit(.minutes(1))) @MainActor struct KeptSearchTests {
    private func app() async throws -> RunningApp {
        let app = try await appWithLogins()
        try app.session.add(CredentialDraft(title: "Broker", username: "ann", tags: ["money"]))
        try app.session.add(CredentialDraft(title: "Safe", notes: "text", tags: ["Money"], kind: .note))
        try app.session.add(CredentialDraft(title: "Old Bank", username: "ann", tags: ["money"], archived: true))
        try app.searches.keep("tag:money -has:code", as: "Money, no code")
        try app.searches.keep("is:archived", as: "Put away")
        app.user = .allows
        return app
    }

    private func titles(_ app: RunningApp, _ arguments: String...) async throws -> [String] {
        let result = try await app.vaultkeep(["list"] + arguments)
        #expect(result.exitCode == 0)
        return result.text.split(separator: "\n").map { String($0.prefix { $0 != "\t" }) }
    }

    @Test func itListsWhatThePageShowsAndCanBeNarrowed() async throws {
        let app = try await app()
        for search in app.searches.all {
            let page = search.items(among: try #require(app.session.vault).items).map(\.title.value)
            #expect(!page.isEmpty)
            #expect(try await titles(app, "--search", search.name) == page)
        }
        #expect(try await titles(app, "--search", "MONEY, no code") == ["Broker", "Safe"])
        #expect(try await titles(app, "ann", "--search", "Money, no code") == ["Broker"])
        #expect(try await titles(app, "--search", "Money, no code", "--kind", "note") == ["Safe"])
        #expect(try await titles(app, "--search", "Money, no code", "--archived") == ["Old Bank"])
        #expect(try await titles(app, "nothing", "--search", "Money, no code").isEmpty)
    }

    @Test func thePromptNamesTheSearch() async throws {
        let app = try await app()
        _ = try await titles(app, "ann", "--search", "Money, no code", "--kind", "login")
        #expect(app.asked.map(\.action) == ["List your logins from the kept search “Money, no code” matching “ann”"])
    }

    @Test func anUnknownNameFailsAndOnlyAnApprovedTerminalLearnsTheOthers() async throws {
        let app = try await app()
        app.user = .refuses
        for name in ["Money", "Money, no code"] {
            let refused = try await app.vaultkeep("list", "--search", name)
            #expect(refused.exitCode == 12)
            #expect(refused.text.isEmpty && !refused.errorText.contains("Put away") && !refused.errorText.contains("kept search"))
            app.wait(.seconds(60))
        }

        app.user = .allows
        let unknown = try await app.vaultkeep("list", "--search", "Money")
        #expect(unknown.exitCode == 13)
        #expect(unknown.text.isEmpty)
        #expect(unknown.errorText.hasSuffix("No kept search has that name. Name one of these:\nMoney, no code\nPut away\n"))

        try app.searches.replaceAll(with: [])
        let none = try await app.vaultkeep("list", "--search", "Money")
        #expect(none.exitCode == 13)
        #expect(none.errorText == "No kept search has that name: none is kept in VaultKeep.\n")
    }

    @Test func aLockedVaultSaysNothingOfTheSearch() async throws {
        let app = try await app()
        app.session.lock()
        let result = try await app.vaultkeep("list", "--search", "Money, no code")
        #expect(result.exitCode == 11)
        #expect(result.text.isEmpty && app.asked.isEmpty)
    }

    @Test func aFileHasNoKeptSearches() async throws {
        let app = try await app()
        let result = try await vaultkeep(
            ["list", "--search", "Money, no code", "--vault", app.vaultFile.path(percentEncoded: false), "--password-stdin"],
            input: Data((RunningApp.password + "\n").utf8))
        #expect(result.exitCode == 64)
        #expect(result.text.isEmpty)
        #expect(result.errorText.contains("kept searches are in the app and not in the file"))
    }
}
#endif
