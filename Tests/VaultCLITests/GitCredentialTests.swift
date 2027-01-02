import Foundation
import Testing
import VaultCore

#if DEBUG
@Suite(.timeLimit(.minutes(1))) @MainActor struct GitCredentialTests {
    private func app(_ drafts: CredentialDraft...) async throws -> RunningApp {
        let app = try RunningApp()
        app.turnOnAccess()
        try await app.createVault()
        for draft in drafts { try app.session.add(draft) }
        app.user = .allows
        return app
    }

    private let github = CredentialDraft(title: "GitHub", urls: ["https://github.com"], username: "ada", password: "web-secret",
                                         customFields: [CustomField(name: "token", value: "token-secret", isSecret: true)])
    private let second = CredentialDraft(title: "GitHub work", urls: ["https://github.com"], username: "ada-work", password: "work-secret")

    private func ask(_ app: RunningApp, _ lines: String..., operation: String = "get") async throws -> CLIResult {
        try await app.vaultkeep(["git-credential", operation], input: Data((lines.joined(separator: "\n") + "\n\n").utf8))
    }

    @Test func theTokenGoesBeforeThePassword() async throws {
        let app = try await app(github, CredentialDraft(title: "Forge", urls: ["https://forge.test:8443"], username: "bob", password: "p=a ss"))
        let token = try await ask(app, "capability[]=authtype", "protocol=https", "host=github.com", "path=ada/app.git", "wwwauth[]=Basic realm=\"x\"")
        #expect(token.text == "username=ada\npassword=token-secret\n" && token.exitCode == 0)
        #expect(!token.errorText.contains("secret"))
        #expect(try await ask(app, "protocol=https", "host=forge.test:8443").text == "username=bob\npassword=p=a ss\n")
        // One approval, in words that say what is given.
        #expect(app.asked.count == 1)
        #expect(app.asked.first?.action == "Give a command the username and the password or token of your login for “https://github.com”")
    }

    /// A git client opened from the Dock has no approval that lasts.
    @Test func oneQuestionFromTheDockIsOneApproval() async throws {
        let app = try await app(github, second)
        app.caller = RunningApp.terminal(1)
        #expect(try await ask(app, "protocol=https", "host=github.com", "username=ada").text == "username=ada\npassword=token-secret\n")
        #expect(app.asked.count == 1)
        #expect(app.asked.first?.action.hasSuffix("with the username “ada”") == true)
    }

    @Test(arguments: [
        ["protocol=https", "host=gitlab.com"], ["protocol=http", "host=github.com"], ["protocol=ssh", "host=github.com"],
        ["protocol=https", "host=evil-github.com"], ["protocol=https", "host=github.com.evil.test"],
        ["protocol=https", "host=github.com@evil.test"], ["protocol=https", "host=evil.test/github.com"],
        ["protocol=https", "host=evil.test#github.com"], ["protocol=https", "host="], ["host=github.com"],
        ["protocol=https", "host=github.com", "username=Ada"],
    ])
    func whatDoesNotFitGetsNothing(lines: [String]) async throws {
        let app = try await app(github)
        let result = try await app.vaultkeep(["git-credential", "get"], input: Data((lines.joined(separator: "\n") + "\n").utf8))
        #expect(result.exitCode == 0 && result.text.isEmpty)
    }

    @Test func twoLoginsForOneWebsiteNeedAUsername() async throws {
        let app = try await app(github, second)
        let both = try await ask(app, "protocol=https", "host=github.com")
        #expect(both.exitCode == 14 && both.text.isEmpty)
        #expect(both.errorText.contains("ada-work") && !both.errorText.contains("secret"))
        let one = try await ask(app, "protocol=https", "host=github.com", "username=ada-work")
        #expect(one.text == "username=ada-work\npassword=work-secret\n")
    }

    /// Git would take the second line for an answer of its own.
    @Test func aPasswordOfTwoLinesIsNotGiven() async throws {
        let app = try await app(CredentialDraft(title: "Trap", urls: ["https://trap.test"], username: "ada", password: "x-secret\nhost=evil.test"))
        let result = try await ask(app, "protocol=https", "host=trap.test")
        #expect(result.exitCode == 13 && result.text.isEmpty && !result.errorText.contains("x-secret"))
    }

    @Test(arguments: ["store", "erase", "something-new"]) func gitNeverChangesTheVault(operation: String) async throws {
        let app = try await app(github), before = app.session.vault?.items
        let result = try await ask(app, "protocol=https", "host=github.com", "username=ada", "password=other", operation: operation)
        #expect(result.exitCode == 0 && result.text.isEmpty && result.errorText.isEmpty)
        #expect(app.session.vault?.items == before && app.asked.isEmpty)
    }

    /// The real git, with no other helper and no terminal to ask on.
    @Test func gitFillsFromTheVaultAndGoesOnWhenItIsLocked() async throws {
        let app = try await app(github)
        func fill() async throws -> String {
            let process = Process(), input = Pipe(), output = Pipe(), ended = AsyncStream<Void>.makeStream()
            process.executableURL = URL(filePath: "/usr/bin/git")
            let helper = "!'\(try builtExecutable().path(percentEncoded: false))' git-credential"
            process.arguments = ["-c", "credential.helper=", "-c", "credential.helper=\(helper)", "credential", "fill"]
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": "/nonexistent", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0",
                                   "GIT_ASKPASS": "/usr/bin/false", CommandProtocol.socketPathEnvironmentKey: app.socket]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { _ in ended.continuation.finish() }
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: Data("url=https://github.com/ada/app.git\n\n".utf8))
            try input.fileHandleForWriting.close()
            for await _ in ended.stream {}
            return String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        }
        #expect(try await fill().contains("username=ada\npassword=token-secret\n"))
        app.session.lock()
        #expect(try await !fill().contains("password="))
    }
}
#endif
