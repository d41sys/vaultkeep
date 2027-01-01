import Foundation
import Testing
import VaultCore
import VaultPlatform

#if DEBUG
/// The running app with access on, an unlocked vault and two logins.
@MainActor
func appWithLogins(identifyingCommandAt command: String? = nil) async throws -> RunningApp {
    let app = try RunningApp(identifyingCommandAt: command)
    app.turnOnAccess()
    try await app.createVault()
    try app.session.add(CredentialDraft(
        title: "Bank", urls: ["https://bank.example.com", "https://old.bank.test"], username: "ann",
        password: "hunter2-secret", notes: "note-secret", totpSecret: "JBSWY3DPEHPK3PXP",
        customFields: [CustomField(name: "PIN", value: "pin-secret", isSecret: true)], tags: ["money"]))
    try app.session.add(CredentialDraft(title: "Mail", urls: ["mail.test"], username: "bob", password: "swordfish-secret"))
    return app
}

private let secrets = ["hunter2-secret", "note-secret", "JBSWY3DPEHPK3PXP", "pin-secret", "swordfish-secret"]

@Suite(.timeLimit(.minutes(1))) @MainActor struct ListTests {
    @Test func theFirstUseAsksAndTheGrantCoversTheNextCommands() async throws {
        let app = try await appWithLogins()
        app.user = .allows

        let first = try await app.vaultkeep("list")

        #expect(first.exitCode == 0)
        #expect(first.text == "Bank\tann\thttps://bank.example.com\nMail\tbob\tmail.test\n")
        #expect(first.errorText.contains("Waiting for approval"))
        #expect(app.asked.count == 1)
        #expect(app.system.dialogs == 1)
        #expect(app.asked.first?.program == "/bin/zsh")
        #expect(app.asked.first?.app == "/Applications/Utilities/Terminal.app")
        #expect(app.asked.first?.action == "List your items")
        #expect(app.asked.first?.coversSession == true)

        app.user = .refuses
        let second = try await app.vaultkeep("list")
        #expect(second.exitCode == 0)
        #expect(second.errorText == "")
        #expect(app.asked.count == 1)
        #expect(try await app.vaultkeep("status").text.contains("Terminal approved: yes"))
    }

    @Test func anotherSessionIsAskedForItself() async throws {
        let app = try await appWithLogins()
        app.user = .allows
        #expect(try await app.vaultkeep("list").exitCode == 0)

        app.user = .refuses
        // The same leader ID, taken again by a later process.
        for other in [RunningApp.terminal(2000), RunningApp.terminal(1000, started: 2)] {
            app.caller = other
            // Past the pause that the last refusal started.
            app.wait(.seconds(60))
            #expect(try await app.vaultkeep("status").text.contains("Terminal approved: no"))
            let result = try await app.vaultkeep("list")
            #expect(result.exitCode == 12)
            #expect(result.text == "")
        }
        #expect(app.asked.count == 3)
        #expect(app.commands.grants.count == 1)
    }

    @Test func aCallerTheSystemCannotIdentifyIsRefused() async throws {
        let app = try await appWithLogins()
        app.user = .allows
        #expect(try await app.vaultkeep("list").exitCode == 0)

        app.caller = nil
        let result = try await app.vaultkeep("list")

        #expect(result.exitCode == 12)
        #expect(result.text == "")
        #expect(app.asked.count == 1)
    }

    @Test func aLockedOrMissingVaultExitsAtOnceWithoutAPrompt() async throws {
        let app = try RunningApp()
        app.turnOnAccess()
        app.user = .allows
        #expect(try await app.vaultkeep("list").exitCode == 11)

        try await app.createVault()
        app.session.lock()
        let result = try await app.vaultkeep("list")

        #expect(result.exitCode == 11)
        #expect(result.text == "")
        #expect(app.asked.isEmpty)
    }

    @Test func aRefusalGivesNoGrantAndNoData() async throws {
        let app = try await appWithLogins()
        app.user = .refuses

        let result = try await app.vaultkeep("list")

        #expect(result.exitCode == 12)
        #expect(result.text == "")
        #expect(app.system.dialogs == 0)
        #expect(app.commands.grants.isEmpty)
    }

    @Test(arguments: [StandInAuthentication.Behaviour.fails(.userCancel), .fails(.authenticationFailed),
                      .cannotAsk(.notInteractive)])
    func allowWithoutTheSystemConfirmingIsARefusal(_ behaviour: StandInAuthentication.Behaviour) async throws {
        let app = try await appWithLogins()
        app.user = .allows
        app.system.behaviour = behaviour

        let result = try await app.vaultkeep("list")

        #expect(result.exitCode == 12)
        #expect(result.text == "")
        #expect(app.commands.grants.isEmpty)
    }

    @Test func aClickIsEnoughOnlyForAnAccountWithoutAPassword() async throws {
        let app = try await appWithLogins()
        app.user = .allows
        app.system.behaviour = .hasNoPassword

        #expect(try await app.vaultkeep("list").exitCode == 0)
        #expect(app.system.dialogs == 0)
    }

    @Test(arguments: [false, true]) func aLockWhileTheUserIsAskedClosesThePromptAndGrantsNothing(
        authenticating: Bool) async throws {
        let app = try await appWithLogins()
        app.system.behaviour = .staysOpen
        async let running = app.vaultkeep("list")
        let prompt = try await app.prompt()
        if authenticating {
            app.commands.answer(prompt.id, allow: true)
            while app.system.dialogs == 0 { try await Task.sleep(for: .milliseconds(5)) }
        }

        app.session.lock()
        // Unlocked again before the request has seen the lock.
        try await app.session.unlock(password: RunningApp.password)
        let result = try await running

        #expect(result.exitCode == 12 || result.exitCode == 11)
        #expect(result.text == "")
        #expect(app.commands.pendingApproval == nil)
        #expect(app.commands.grants.isEmpty)
        #expect(app.system.dismissed == (authenticating ? 1 : 0))
        app.commands.answer(prompt.id, allow: true)
        #expect(app.commands.grants.isEmpty)
    }

    @Test func turningAccessOffWhileTheUserIsAskedGrantsNothing() async throws {
        let app = try await appWithLogins()
        async let running = app.vaultkeep("list")
        let prompt = try await app.prompt()

        app.commands.isAccessEnabled = false
        app.commands.answer(prompt.id, allow: true)
        let result = try await running

        #expect(result.exitCode != 0)
        #expect(result.text == "")
        #expect(app.commands.pendingApproval == nil)
        #expect(app.commands.grants.isEmpty)
    }

    @Test func thePromptGoesAwayWithTheCommandThatAsked() async throws {
        let app = try await appWithLogins()
        let running = Task { try await app.vaultkeep("list") }
        let prompt = try await app.prompt()

        running.cancel()
        _ = try? await running.value
        while app.commands.pendingApproval != nil { try await Task.sleep(for: .milliseconds(5)) }
        app.commands.answer(prompt.id, allow: true)

        #expect(app.commands.grants.isEmpty)
    }

    @Test func aSecondTerminalIsRefusedWhileAPromptIsOpen() async throws {
        let app = try await appWithLogins()
        async let running = app.vaultkeep("list")
        let prompt = try await app.prompt()

        app.caller = RunningApp.terminal(2000)
        let other = try await app.vaultkeep("list")
        #expect(other.exitCode == 12)
        #expect(other.text == "")

        app.caller = RunningApp.terminal(1000)
        app.commands.answer(prompt.id, allow: true)
        #expect(try await running.exitCode == 0)
    }

    @Test func aSessionThatEndedWhileTheUserWasAskedGetsNothing() async throws {
        let app = try await appWithLogins()
        async let running = app.vaultkeep("list")
        let prompt = try await app.prompt()

        app.caller = nil
        app.commands.answer(prompt.id, allow: true)
        let result = try await running

        #expect(result.exitCode == 12)
        #expect(result.text == "")
        #expect(app.commands.grants.isEmpty)
    }

    @Test func anApprovalInTheLaunchdSessionIsForOneCommand() async throws {
        let app = try await appWithLogins()
        app.user = .allows
        app.caller = RunningApp.terminal(1)

        #expect(try await app.vaultkeep("list").exitCode == 0)
        #expect(app.commands.grants.isEmpty)
        #expect(app.asked.last?.coversSession == false)

        app.user = .refuses
        #expect(try await app.vaultkeep("list").exitCode == 12)
        #expect(app.asked.count == 2)
    }

    @Test func aGrantEndsAfterTenIdleMinutes() async throws {
        let app = try await appWithLogins()
        app.user = .allows
        #expect(try await app.vaultkeep("list").exitCode == 0)

        for _ in 1...2 {
            app.wait(.seconds(10 * 60 - 1))
            #expect(try await app.vaultkeep("list").exitCode == 0)
        }
        #expect(app.asked.count == 1)

        app.wait(.seconds(9 * 60))
        // `status` does not need the grant, so it does not keep it alive.
        #expect(try await app.vaultkeep("status").text.contains("approved: yes"))
        app.wait(.seconds(60))
        #expect(app.commands.grants.isEmpty)
        #expect(try await app.vaultkeep("status").text.contains("approved: no"))
        app.user = .refuses
        #expect(try await app.vaultkeep("list").exitCode == 12)
        #expect(app.asked.count == 2)
    }

    @Test func aGrantEndsAfterTwelveHoursHoweverMuchItIsUsed() async throws {
        let app = try await appWithLogins()
        app.user = .allows
        for _ in 0..<80 {
            #expect(try await app.vaultkeep("list").exitCode == 0)
            app.wait(.seconds(9 * 60))
        }
        #expect(app.asked.count == 1)

        app.user = .refuses
        #expect(try await app.vaultkeep("list").exitCode == 12)
    }

    enum Ending: CaseIterable { case lock, lockCommand, quit, accessOff, revoked }

    @Test(arguments: Ending.allCases) func aGrantEnds(_ ending: Ending) async throws {
        let app = try await appWithLogins()
        app.user = .allows
        #expect(try await app.vaultkeep("list").exitCode == 0)
        let grant = try #require(app.commands.grants.first)

        switch ending {
        case .lock: app.session.lock()
        case .lockCommand: #expect(try await app.vaultkeep("lock").exitCode == 0)
        case .quit: app.restart()
        case .accessOff:
            app.commands.isAccessEnabled = false
            app.turnOnAccess()
        case .revoked: app.commands.revoke(grant.id)
        }
        #expect(app.commands.grants.isEmpty)
        if app.session.vault == nil { try await app.session.unlock(password: RunningApp.password) }

        app.user = .refuses
        let result = try await app.vaultkeep("list")
        #expect(result.exitCode == 12)
        #expect(result.text == "")
        #expect(app.asked.count == 2)
    }

    @Test(arguments: [false, true]) func onlyApprovingCountsAsUseOfTheApp(approvedBefore: Bool) async throws {
        let app = try await appWithLogins()
        app.user = .allows
        if approvedBefore { #expect(try await app.vaultkeep("list").exitCode == 0) }
        app.session.autoLockInterval = nil
        try await Task.sleep(for: .seconds(3))

        #expect(try await app.vaultkeep("list").exitCode == 0)

        // Three idle seconds have passed since the vault was last used, unless the request was approved just now.
        app.session.autoLockInterval = .seconds(3)
        app.session.lockIfIdle()
        #expect((app.session.vault == nil) == approvedBefore)
    }

    @Test(arguments: [["list"], ["list", "--json"], ["status", "--json"],
                      ["get", "Bank", "--field", "password"], ["generate"]])
    func outputThatCannotBeWrittenIsAFailure(arguments: [String]) async throws {
        let app = try await appWithLogins()
        app.user = .allows

        let result = try await app.vaultkeep(arguments, standardOutput: .unwritable)

        #expect(result.exitCode == 1)
    }

    @Test func listSearchesTextAndMatchesAddressesAsChromeDoes() async throws {
        let app = try await appWithLogins()
        app.user = .allows
        func titles(_ arguments: String...) async throws -> [Substring] {
            let result = try await app.vaultkeep(["list"] + arguments)
            #expect(result.exitCode == 0)
            return result.text.split(separator: "\n").map { $0.prefix { $0 != "\t" } }
        }

        #expect(try await titles("MON") == ["Bank"])
        #expect(try await titles("bob") == ["Mail"])
        #expect(try await titles("old.bank") == ["Bank"])
        #expect(try await titles("hunter2") == [])
        #expect(try await titles("--url", "https://login.bank.example.com/x") == ["Bank"])
        #expect(try await titles("--url", "http://bank.example.com") == [])
        #expect(try await titles("--url", "https://bank.example.com.evil.io") == [])
        #expect(try await titles("mail", "--url", "bank.example.com") == [])
        #expect(try await app.vaultkeep("list", "--url", "not an address").exitCode == 64)
    }

    @Test func jsonHasTheDocumentedKeysAndNothingSecretComesBack() async throws {
        let app = try await appWithLogins()
        app.user = .allows

        let json = try await app.vaultkeep("list", "--json")
        let text = try await app.vaultkeep("list")

        #expect(json.exitCode == 0)
        let object = try #require(try JSONSerialization.jsonObject(with: json.output) as? [String: [[String: Any]]])
        #expect(object.keys.sorted() == ["cards", "logins", "notes"])
        #expect(object["cards"]?.isEmpty == true && object["notes"]?.isEmpty == true)
        let logins = try #require(object["logins"])
        #expect(logins.count == 2)
        #expect(logins.first?.keys.sorted() == ["archived", "id", "kind", "tags", "title", "urls", "username"])
        #expect(logins.first?["id"] as? String == app.session.vault?.credentials.first?.id.uuidString)
        #expect(logins.first?["urls"] as? [String] == ["https://bank.example.com", "https://old.bank.test"])
        #expect(logins.first?["tags"] as? [String] == ["money"])
        for secret in secrets {
            #expect(!json.text.contains(secret))
            #expect(!text.text.contains(secret))
        }
    }

    @Test func aTerminalShowsEscapesAndAPipeGetsTheExactBytes() async throws {
        let app = try await appWithLogins()
        app.user = .allows
        let title = "Zed\u{1B}[2J\nfake\trow\r\u{9B}\u{202E}\u{2066}\u{7F}é👨‍👩‍👧"
        try app.session.add(CredentialDraft(title: title, username: "u"))

        let piped = try await app.vaultkeep("list", "Zed")
        let shown = try await app.vaultkeep(["list", "Zed"], standardOutput: .terminal)
        let json = try await app.vaultkeep(["list", "Zed", "--json"], standardOutput: .terminal)
        let pipedJSON = try await app.vaultkeep("list", "Zed", "--json")

        #expect(piped.output == Data("\(title)\tu\t\n".utf8))
        #expect(shown.text == "Zed\\u{1B}[2J\\nfake\\trow\\r\\u{9B}\\u{202E}\\u{2066}\\u{7F}é👨‍👩‍👧\tu\t\n")
        for result in [json, pipedJSON] {
            let object = try #require(try JSONSerialization.jsonObject(with: result.output) as? [String: [[String: Any]]])
            #expect(object["logins"]?.first?["title"] as? String == title)
        }
        #expect(!json.text.unicodeScalars.contains { "\u{1B}\u{9B}\u{202E}\u{2066}\u{7F}".unicodeScalars.contains($0) })
        #expect(pipedJSON.text.contains("\u{202E}"))
    }

    @Test func thePromptCannotBeFakedByPathsOrSearchText() async throws {
        let app = try await appWithLogins()
        app.user = .refuses
        var caller = RunningApp.terminal(1000)
        caller.program = "/tmp/a\nb\u{202E}"
        caller.app = "/tmp/c\u{1B}.app"
        app.caller = caller

        _ = try await app.vaultkeep("list", "x\nApproved\u{202E}" + String(repeating: "y", count: 500))

        let request = try #require(app.asked.first)
        #expect(request.program == "/tmp/a\\nb\\u{202E}")
        #expect(request.app == "/tmp/c\\u{1B}.app")
        #expect(request.action.hasPrefix("List your items matching “x\\nApproved\\u{202E}yyy"))
        #expect(request.action.count < 160)

        // One character, however long. Each prompt is asked past the pause that refusing the last one started.
        app.wait(.seconds(60))
        _ = try await app.vaultkeep("list", "a" + String(repeating: "\u{301}", count: 5000))
        #expect(try #require(app.asked.last).action.unicodeScalars.count < 160)

        app.wait(.seconds(60))
        _ = try await app.vaultkeep("list", "x” for the website “bank.com")
        #expect(app.asked.last?.action
            == "List your items matching “x\\u{201D} for the website \\u{201C}bank.com”")
        // Look-alikes, and a quote with a mark combined into it.
        app.wait(.seconds(60))
        _ = try await app.vaultkeep("list", "x❞❝\"”\u{FE0F}")
        #expect(app.asked.last?.action
            == "List your items matching “x\\u{275E}\\u{275D}\\u{22}\\u{201D}\u{FE0F}”")
    }

    /// The one test with the real operating system. A shell of its own stands for a terminal tab.
    @Test func theSystemTellsSessionsApart() async throws {
        let command = try builtExecutable().path(percentEncoded: false)
        let app = try await appWithLogins(identifyingCommandAt: command)
        app.user = .allows
        let folder = FileManager.default.temporaryDirectory.appending(path: "vk-shell-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Runs its arguments in a child that leads a session of its own.
        let newSession = "use POSIX; my $p = fork; if ($p) { waitpid $p, 0; exit 0 } setsid; exec @ARGV"
        let script = """
            "$VK" list >/dev/null; echo $? > first
            "$VK" list | /bin/cat >/dev/null; "$VK" status > second
            /usr/bin/perl -e "$NEW" "$VK" status > child
            # Outlives the leader of its session.
            (/bin/sleep 1; "$VK" list > orphan 2>/dev/null; echo $? > orphaned) &
            exit 0
            """
        let shell = Process()
        shell.executableURL = URL(filePath: "/usr/bin/perl")
        shell.arguments = ["-e", newSession, "/bin/zsh", "-f", "-c", script]
        shell.currentDirectoryURL = folder
        shell.environment = ["VK": command, "NEW": newSession, "VAULTKEEP_CLI_SOCKET": app.socket]
        try shell.run()

        func contents(_ file: String) async throws -> String {
            while true {
                if let text = try? String(contentsOf: folder.appending(path: file), encoding: .utf8),
                   text.hasSuffix("\n") { return text }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        #expect(try await contents("orphaned") == "12\n")
        #expect(try await contents("first") == "0\n")
        #expect(try await contents("second").contains("approved: yes"))
        #expect(try await contents("child").contains("approved: no"))
        #expect(try Data(contentsOf: folder.appending(path: "orphan")).isEmpty)
        #expect(app.asked.count == 1)
        #expect(app.asked.first?.program == "/bin/zsh")
    }
}
#endif
