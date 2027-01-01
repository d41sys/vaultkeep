import Foundation
import LocalTransport
import Testing
import VaultCore

// Only a debug build of `vaultkeep` can be pointed at a test's socket. A release build would reach the VaultKeep of
// the person running the tests, so none of these may run against one.
#if DEBUG
@Suite(.timeLimit(.minutes(1))) struct CommandTests {
    @Test(arguments: [["status"], ["lock"]]) func withoutAnAppItExitsWith10AndNamesBothReasons(arguments: [String]) async throws {
        let result = try await vaultkeep(arguments)
        #expect(result.exitCode == 10)
        #expect(result.text == "")
        #expect(result.errorText.contains("not running"))
        #expect(result.errorText.contains("command-line access is off"))
    }

    @Test @MainActor func accessIsOffUntilTurnedOnAndTheSocketGoesAwayWhenItIsTurnedOff() async throws {
        let app = try RunningApp()
        #expect(!app.commands.isAccessEnabled)
        #expect(!app.socketExists)
        #expect(try await app.vaultkeep("status").exitCode == 10)

        app.turnOnAccess()
        #expect(app.commands.serverError == nil)
        #expect(try await app.vaultkeep("status").exitCode == 0)

        app.commands.isAccessEnabled = false
        #expect(!app.socketExists)
        #expect(try await app.vaultkeep("status").exitCode == 10)
    }

    @Test @MainActor func accessStaysOnAfterARestart() async throws {
        let app = try RunningApp()
        app.turnOnAccess()

        app.restart()

        #expect(try await app.vaultkeep("status").exitCode == 0)
    }

    @Test @MainActor func statusSaysWhetherThereIsAVaultAndWhetherItIsLocked() async throws {
        let app = try RunningApp()
        app.turnOnAccess()

        func expectStatus(_ vault: String) async throws {
            let text = try await app.vaultkeep("status")
            #expect(text.exitCode == 0)
            #expect(text.text == "Vault: \(vault)\nTerminal approved: no\n")
            #expect(text.errorText == "")
            let json = try await app.vaultkeep("status", "--json")
            #expect(json.exitCode == 0)
            #expect(json.text == "{\"grant\":false,\"vault\":\"\(vault)\"}\n")
        }

        try await expectStatus("none")
        try await app.createVault()
        try await expectStatus("unlocked")
        app.session.lock()
        try await expectStatus("locked")
    }

    @Test @MainActor func lockLocksAndSucceedsWhenThereIsNothingToLock() async throws {
        let app = try RunningApp()
        app.turnOnAccess()
        #expect(try await app.vaultkeep("lock").exitCode == 0)

        try await app.createVault()
        for _ in 1...2 {
            let result = try await app.vaultkeep("lock")
            #expect(result.exitCode == 0)
            #expect(result.text == "")
            #expect(result.errorText == "")
            #expect(app.session.vault == nil)
        }
    }

    @Test @MainActor func lockDoesNotLockWhileChangesCannotBeSaved() async throws {
        let app = try RunningApp()
        app.turnOnAccess()
        try await app.createVault()
        try app.setVaultWritable(false)
        try app.session.add(CredentialDraft(title: "Not on disk", password: "hunter2-secret"))

        let refused = try await app.vaultkeep("lock")

        #expect(refused.exitCode == 1)
        #expect(refused.text == "")
        #expect(refused.errorText.contains("not locked"))
        #expect(!refused.errorText.contains("hunter2-secret"))
        #expect(app.session.vault != nil)
        #expect(app.session.lostChanges == nil)

        try app.setVaultWritable(true)
        #expect(try await app.vaultkeep("lock").exitCode == 0)
        #expect(app.session.vault == nil)
        #expect(try app.titlesOnDisk() == ["Not on disk"])
    }

    @Test @MainActor func requestsDoNotPostponeAutoLock() async throws {
        let app = try RunningApp()
        app.turnOnAccess()
        app.session.autoLockInterval = nil
        try await app.createVault()
        try await Task.sleep(for: .seconds(2))

        #expect(try await app.vaultkeep("status").exitCode == 0)

        // Two idle seconds have passed since the vault was opened, but not since the request.
        app.session.autoLockInterval = .seconds(2)
        app.session.lockIfIdle()
        #expect(app.session.vault == nil)
    }

    /// 1 is that of the command of version 0.1, which would take secure notes for logins.
    @Test(arguments: [1, CommandProtocol.version + 1]) @MainActor func theAppRefusesAnotherProtocolVersion(version: Int) async throws {
        let app = try RunningApp()
        app.turnOnAccess()
        try await app.createVault()
        let client = LocalSocketClient(path: app.socket, maxMessageLength: CommandProtocol.maxMessageLength)
        let other = Data("{\"name\":\"vaultkeep-cli\",\"version\":\(version)}\n{\"lock\":{}}".utf8)

        let reply = try await blocking { try client.exchange(other) }

        #expect(try CommandProtocol.decode(CommandResponse.self, from: reply) == .failed(.unsupportedVersion))
        #expect(app.session.vault != nil)
    }

    @Test(arguments: [1, CommandProtocol.version + 1]) @MainActor func anAnswerInAnotherProtocolVersionAsksToUpdateVaultKeep(version: Int) async throws {
        let app = try RunningApp()
        let other = LocalSocketServer(path: app.socket, maxMessageLength: 1024, tooLargeReply: Data()) { _, _ in
            Data("{\"name\":\"vaultkeep-cli\",\"version\":\(version)}\n{\"something\":\"new\"}".utf8)
        }
        try other.start()
        defer { other.stop() }

        let result = try await app.vaultkeep("status")

        #expect(result.exitCode == 1)
        #expect(result.text == "")
        #expect(result.errorText.contains("Update VaultKeep"))
    }
    @Test @MainActor func anAnswerThatCannotBeReadIsNotBlamedOnTheRequest() async throws {
        let app = try RunningApp()
        let other = LocalSocketServer(path: app.socket, maxMessageLength: 1024, tooLargeReply: Data()) { _, _ in
            Data("{\"name\":\"vaultkeep-cli\",\"version\":\(CommandProtocol.version)}\n{\"something\":{}}".utf8)
        }
        try other.start()
        defer { other.stop() }

        let result = try await app.vaultkeep("status")

        #expect(result.exitCode == 1)
        #expect(result.text == "")
        #expect(result.errorText.contains("unexpected answer"))
    }
    @Test(arguments: [["list"], ["get", "Bank"], ["copy", "Bank"], ["add", "--title", "Shop", "--generate"],
                      ["edit", "Bank", "--new-username", "carol"]])
    @MainActor func aVaultThatNeedsRecoveryDoesNotAskToBeUnlocked(arguments: [String]) async throws {
        let app = try RunningApp()
        app.turnOnAccess()
        try await app.createVault()
        try Data("not a vault".utf8).write(to: app.vaultFile)
        app.restart()

        let result = try await app.vaultkeep(arguments)

        #expect(result.exitCode == 11)
        #expect(result.errorText.contains("recovery"))
        #expect(result.errorText.contains("--vault"))
        #expect(!result.errorText.contains("locked"))
    }
}
#endif
