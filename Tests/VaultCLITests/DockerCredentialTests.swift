import Foundation
import Testing
import VaultCore

#if DEBUG
@Suite(.timeLimit(.minutes(1))) @MainActor struct DockerCredentialTests {
    private func app(_ drafts: CredentialDraft...) async throws -> RunningApp {
        let app = try RunningApp()
        app.turnOnAccess()
        try await app.createVault()
        for draft in drafts { try app.session.add(draft) }
        app.user = .allows
        return app
    }

    private struct Answer: Decodable, Equatable { var ServerURL, Username, Secret: String }
    private static let notFound = "credentials not found in native keychain\n"

    private let hub = CredentialDraft(title: "Docker", urls: ["https://hub.docker.com"], username: "ada", password: "web-secret",
                                      customFields: [CustomField(name: "token", value: "token/+\"secret", isSecret: true)])
    private let forge = CredentialDraft(title: "Forge", urls: ["https://forge.test:5000"], username: "bob", password: "forge-secret")

    private func ask(_ app: RunningApp, _ operation: String, _ input: String) async throws -> CLIResult {
        try await app.vaultkeep(["docker-credential", operation], input: Data(input.utf8))
    }

    @Test(arguments: [
        ("https://index.docker.io/v1/", "ada", "token/+\"secret"), ("docker.io", "ada", "token/+\"secret"),
        ("forge.test:5000", "bob", "forge-secret"), ("https://forge.test:5000/v2/\n", "bob", "forge-secret"),
    ])
    func aRegistryGetsTheLoginOfItsWebsite(server: String, username: String, secret: String) async throws {
        let app = try await app(hub, forge)
        // As from the Dock, where no approval lasts.
        app.caller = RunningApp.terminal(1)
        let result = try await ask(app, "get", server)
        #expect(result.exitCode == 0)
        #expect(try JSONDecoder().decode(Answer.self, from: result.output)
            == Answer(ServerURL: server.trimmingCharacters(in: .newlines), Username: username, Secret: secret))
        #expect(app.asked.count == 1)
    }

    /// In the words by which Docker knows that it has to go on without a login.
    @Test(arguments: ["ghcr.io", "http://forge.test:5000", "forge.test", "evil.test\nhub.docker.com", "evil.test#hub.docker.com",
                      "hub.docker.com@evil.test", "hub.docker.com.evil.test", "https://"])
    func whatDoesNotFitIsNotFound(server: String) async throws {
        let result = try await ask(try await app(hub, forge), "get", server)
        #expect(result.exitCode == 1)
        #expect(result.text == Self.notFound)
        #expect(!result.errorText.isEmpty && !result.errorText.contains("secret"))
    }

    @Test func twoLoginsForOneRegistryGiveNone() async throws {
        let app = try await app(forge, CredentialDraft(title: "Forge 2", urls: ["https://forge.test:5000"], username: "eve", password: "other-secret"))
        let result = try await ask(app, "get", "forge.test:5000")
        #expect(result.exitCode == 1)
        #expect(result.text == Self.notFound)
        #expect(result.errorText.contains("bob") && result.errorText.contains("eve") && !result.errorText.contains("secret"))
    }

    @Test func dockerNeverChangesTheVaultAndIsToldSo() async throws {
        let app = try await app(hub), before = app.session.vault?.items
        let stored = try await ask(app, "store", #"{"ServerURL":"https://index.docker.io/v1/","Username":"ada","Secret":"new-secret"}"#)
        #expect(stored.exitCode == 1)
        #expect(stored.text.contains("does not save") && !stored.text.contains("secret"))
        #expect(try await ask(app, "erase", "https://index.docker.io/v1/").exitCode == 1)
        #expect(try await ask(app, "list", "unused").text == "{}\n")
        #expect(app.session.vault?.items == before && app.asked.isEmpty)
    }

    /// As Docker starts it: by the name of the program, with the operation alone.
    @Test func aLinkWithDockersNameAnswersDocker() async throws {
        let app = try await app(forge)
        let link = FileManager.default.temporaryDirectory.appending(path: "vk-\(UUID().uuidString)/docker-credential-vaultkeep")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: link.deletingLastPathComponent()) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: try builtExecutable())
        let result = try await vaultkeep(["get"], input: Data("forge.test:5000".utf8), socket: app.socket, program: link)
        #expect(result.exitCode == 0 && result.text.contains("forge-secret"))
    }

    @Test func aLockedVaultIsAnErrorAndNoMissingLogin() async throws {
        let app = try await app(forge)
        app.session.lock()
        let result = try await ask(app, "get", "forge.test:5000")
        #expect(result.exitCode == 11 && result.output.isEmpty)
    }
}
#endif
