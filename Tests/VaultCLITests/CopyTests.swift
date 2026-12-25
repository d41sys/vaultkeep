import AppKit
import LocalTransport
import Testing
import VaultCore

#if DEBUG
/// What is on the stand-in clipboard.
@MainActor
private func copied(_ app: RunningApp) -> String? { app.pasteboard.string(forType: .string) }

@Suite(.timeLimit(.minutes(1))) @MainActor struct CopyTests {
    @Test func copyPutsThePasswordOnTheClipboardAndPrintsNothingOfIt() async throws {
        let app = try await appWithSampleLogins()

        let result = try await app.vaultkeep("copy", "bank")

        #expect(result.exitCode == 0)
        #expect(result.text == "")
        #expect(!result.errorText.contains("hunter2-secret"))
        #expect(copied(app) == "hunter2-secret")
        #expect(app.asked.last?.action == "Copy the password of the login “bank” to the clipboard")
    }

    @Test(arguments: [("username", "ann"), ("urls", "https://bank.example.com\nhttps://old.bank.test"),
                      ("notes", "first line\nsecond"), ("totp-secret", "JBSWY3DPEHPK3PXP"), ("custom:PIN", "pin-secret")])
    func fieldCopiesThatFieldWithoutAnExtraNewline(field: String, value: String) async throws {
        let app = try await appWithSampleLogins()

        let result = try await app.vaultkeep("copy", "Bank", "--field", field)

        #expect(result.exitCode == 0)
        #expect(result.text == "")
        #expect(copied(app) == value)
        for secret in sampleSecrets { #expect(!result.errorText.contains(secret)) }
    }

    @Test func fieldTOTPCopiesTheCurrentCode() async throws {
        let app = try await appWithSampleLogins()

        let before = try currentCodes()
        _ = try await app.vaultkeep("copy", "Bank", "--field", "totp")

        #expect(try (before + currentCodes()).contains(try #require(copied(app))))
    }

    @Test func theCopyIsProtectedAndClearedLikeOneMadeInTheApp() async throws {
        let app = try await appWithSampleLogins()

        _ = try await app.vaultkeep("copy", "Bank")

        // The names clipboard managers look for, from nspasteboard.org.
        let types = app.pasteboard.types?.map(\.rawValue) ?? []
        #expect(types.contains("org.nspasteboard.ConcealedType"))
        #expect(types.contains("org.nspasteboard.TransientType"))
        app.session.lock()
        #expect(copied(app) == nil)
    }

    @Test(arguments: [(["nobody"], 13), (["Bank", "--field", "custom:None"], 13), (["Mail"], 14),
                      (["mail", "--username", "bob", "--field", "custom:Key"], 14),
                      (["mail", "--username", "bob"], 13), (["Bank", "--field", "secret"], 64), ([""], 64),
                      (["Bank", "--reveal"], 64), (["Bank", "--vault", "x"], 64)])
    func aNameOrFieldThatDoesNotMeanOneValueLeavesTheClipboardAlone(arguments: [String], code: Int) async throws {
        let app = try await appWithSampleLogins()
        app.pasteboard.clearContents()
        app.pasteboard.setString("shopping list", forType: .string)

        let result = try await app.vaultkeep(["copy"] + arguments)

        #expect(result.exitCode == code)
        #expect(result.text == "")
        #expect(copied(app) == "shopping list")
        for secret in sampleSecrets { #expect(!result.errorText.contains(secret)) }
    }

    @Test func aRefusalOrALockedVaultCopiesNothing() async throws {
        let app = try await appWithSampleLogins()
        app.user = .refuses

        #expect(try await app.vaultkeep("copy", "Bank").exitCode == 12)
        app.session.lock()
        #expect(try await app.vaultkeep("copy", "Bank").exitCode == 11)
        #expect(copied(app) == nil)
    }

    /// Unlike a copy button in the app.
    @Test func copyingIsNotUseOfTheApp() async throws {
        let app = try await appWithSampleLogins()
        #expect(try await app.vaultkeep("copy", "Bank").exitCode == 0)
        app.session.autoLockInterval = nil
        try await Task.sleep(for: .seconds(2))

        #expect(try await app.vaultkeep("copy", "Bank").exitCode == 0)

        // Two idle seconds have passed since the vault was last used, though not since the copy.
        app.session.autoLockInterval = .seconds(2)
        app.session.lockIfIdle()
        #expect(app.session.vault == nil)
    }

    @Test func aClipboardThatRefusesTheWriteIsReported() async throws {
        let app = try await appWithSampleLogins()
        object_setClass(app.pasteboard, RefusingPasteboard.self)

        let result = try await app.vaultkeep("copy", "Bank")

        #expect(result.exitCode == 1)
        #expect(result.text == "")
        #expect(!result.errorText.contains("Copied"))
    }

    /// The value goes to the clipboard in the app, so it is looked for on the socket itself.
    @Test func noValueCrossesTheSocket() async throws {
        let app = try await appWithSampleLogins()
        let client = LocalSocketClient(paths: [app.socket], maxMessageLength: CommandProtocol.maxMessageLength)
        let request = CommandProtocol.encode(CommandRequest.copy(LoginName("Bank"), .password))

        // Off the main actor, which answers.
        let reply = try await Task.detached {
            try client.exchange(request) { String(decoding: $0, as: UTF8.self).contains("waitingForApproval") }
        }.value

        #expect(try CommandProtocol.decode(CommandResponse.self, from: reply) == .copied)
        #expect(!String(decoding: reply, as: UTF8.self).contains("hunter2-secret"))
        #expect(copied(app) == "hunter2-secret")
    }
}

private final class RefusingPasteboard: NSPasteboard {
    override func writeObjects(_ objects: [any NSPasteboardWriting]) -> Bool { false }
}
#endif
