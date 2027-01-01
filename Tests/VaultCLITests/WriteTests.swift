import Foundation
import Testing
import VaultCore

#if DEBUG
/// The one saved login with this title.
@MainActor
private func login(_ title: String, in app: RunningApp) throws -> Credential {
    let matches = try #require(app.session.vault).credentials.filter { $0.title.value == title }
    #expect(matches.count == 1)
    return try #require(matches.first)
}

/// Every login as it is now, to tell that nothing was changed.
@MainActor
private func everything(in app: RunningApp) throws -> [Credential] {
    try #require(app.session.vault).credentials
}

@MainActor
private func run(_ app: RunningApp, _ arguments: [String], input: String) async throws -> CLIResult {
    try await app.vaultkeep(arguments, input: Data(input.utf8))
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct AddTests {
    @Test func addSavesALoginWithAGeneratedPasswordAndPrintsOnlyItsIdentifier() async throws {
        let app = try await appWithSampleLogins()

        let result = try await app.vaultkeep("add", "--title", "Shop", "--username", "me", "--url", "shop.test",
                                             "--url", "https://pay.shop.test", "--tag", "money", "--tag", "new",
                                             "--generate", "--length", "33", "--no-symbols")

        #expect(result.exitCode == 0)
        let saved = try login("Shop", in: app)
        #expect(result.text == "\(saved.id.uuidString)\n")
        #expect(result.errorText.contains("vaultkeep copy \(saved.id.uuidString)"))
        #expect(saved.username.value == "me")
        #expect(saved.urls.value == ["shop.test", "https://pay.shop.test"])
        #expect(saved.tags.value == ["money", "new"])
        #expect(saved.password.value.count == 33)
        #expect(saved.password.value.allSatisfy { $0.isLetter || $0.isNumber })
        #expect(!result.errorText.contains(saved.password.value))
        #expect(try app.titlesOnDisk().contains("Shop"))
        #expect(app.asked.last?.action
                == "Add the login “Shop” with the username “me”, for the websites “https://shop.test”, “https://pay.shop.test”")
    }

    /// Chrome offers the login on each of them, so none may be pushed out of view by what stands before it.
    @Test func thePromptNamesTheHostOfEveryWebsite() async throws {
        let app = try await appWithSampleLogins()
        let long = String(repeating: "a", count: 400)

        let result = try await app.vaultkeep("add", "--title", "Shop", "--url", "https://shop.test/\(long)",
                                             "--url", "https://shop.test\(long)@evil.test/", "--generate")

        #expect(result.exitCode == 0)
        #expect(app.asked.last?.action == "Add the login “Shop”, for the websites “https://shop.test”, “https://evil.test”")
    }

    @Test func addressesChromeNeverOpensTakeNoRoomInThePrompt() async throws {
        let app = try await appWithSampleLogins()
        var decoys = (0..<20).flatMap { ["--url", $0 % 2 == 0 ? "ftp://" + String(repeating: "”", count: 294) : "shop.test/\($0)"] }
        // Longer than the name of any site, so no page matches it.
        decoys += ["--url", "https://a.test@" + String(repeating: "b.", count: 600) + "test"]

        let result = try await app.vaultkeep(["edit", "Bank", "--url", "http://a'b.evil.test"] + decoys + ["--url", "evil.test"])
        #expect(result.exitCode == 0)
        #expect(app.asked.last?.action == "Change the websites of the login “Bank”. New websites: “http://a\\u{27}b.evil.test”, “https://shop.test”, "
            + "“https://evil.test”, 11 addresses that are no websites")
    }

    @Test(arguments: [["add", "--title", "Shop", "--generate"], ["edit", "Bank"]])
    func moreWebsitesThanThePromptCanNameAreRefused(command: [String]) async throws {
        let app = try await appWithSampleLogins()
        let before = try app.titlesOnDisk(), asked = app.asked.count
        let many = (0..<60).flatMap { ["--url", "https://website-number-\($0).test"] }

        let result = try await app.vaultkeep(command + many)

        #expect(result.exitCode == 64)
        #expect(result.text == "")
        #expect(app.asked.count == asked)
        // Few, but each as long as a name can be.
        let long = (0..<5).flatMap { ["--url", "https://a.test@\($0)." + String(repeating: "b.", count: 120) + "test"] }
        #expect(try await app.vaultkeep(command + long).exitCode == 64)
        #expect(try app.titlesOnDisk() == before)
        #expect(try login("Bank", in: app).urls.value.count < 60)
    }

    @Test(arguments: [("--password-stdin", " pa ss \n\n", " pa ss \n"),
                      ("--notes-stdin", "one\ntwo\n", "one\ntwo"),
                      ("--totp-stdin", "JBSWY3DPEHPK3PXP\n", "JBSWY3DPEHPK3PXP")])
    func addReadsOneValueFromStandardInput(option: String, input: String, value: String) async throws {
        let app = try await appWithSampleLogins()

        let password = option == "--password-stdin" ? [] : ["--generate"]
        let result = try await run(app, ["add", "--title", "Shop", option] + password, input: input)

        #expect(result.exitCode == 0)
        let saved = try login("Shop", in: app)
        let stored = switch option {
        case "--password-stdin": saved.password.value
        case "--notes-stdin": saved.notes.value
        default: saved.totpSecret.value
        }
        #expect(stored == value)
        #expect(!result.errorText.contains(value))
    }

    /// At a terminal `--password-stdin` is typing too, where a mistake must not be saved either.
    @Test(arguments: [[], ["--password-stdin"]])
    func addAsksForThePasswordTwiceWithoutShowingIt(options: [String]) async throws {
        let app = try await appWithSampleLogins()

        let command = try DetachedVaultkeep(["add", "--title", "Shop"] + options, terminal: true, socket: app.socket)
        try await command.wait(until: "Password: ")
        #expect(!command.echoes)
        command.type("typed-secret\n")
        try await command.wait(until: "Password again: ")
        command.type("typed-secret\n")
        let end = try await command.end()

        #expect(end.exitCode == 0)
        #expect(try login("Shop", in: app).password.value == "typed-secret")
        #expect(!command.screenText.contains("typed-secret"))
        #expect(!end.output.contains("typed-secret"))
    }

    @Test func longNotesAreSaved() async throws {
        let app = try await appWithSampleLogins()
        let notes = String(repeating: "a note\n", count: 20_000)

        let result = try await run(app, ["add", "--title", "Shop", "--generate", "--notes-stdin"], input: notes)

        #expect(result.exitCode == 0)
        #expect(try login("Shop", in: app).notes.value == String(notes.dropLast()))
    }

    @Test(arguments: [("typed-secret\n", "typed-secrot\n"), ("\n", "\n")])
    func addSavesNothingIfTheTwoPasswordsDifferOrNoneIsTyped(first: String, again: String) async throws {
        let app = try await appWithSampleLogins()
        let before = try everything(in: app)

        let command = try DetachedVaultkeep(["add", "--title", "Shop"], terminal: true, socket: app.socket)
        try await command.wait(until: "Password: ")
        command.type(first)
        if first != "\n" {
            try await command.wait(until: "Password again: ")
            command.type(again)
        }
        let end = try await command.end()

        #expect(end.exitCode == 64)
        #expect(try everything(in: app) == before)
        #expect(app.asked.isEmpty)
    }

    @Test func withoutATerminalAddNeedsThePasswordOptionOrGenerate() async throws {
        let app = try await appWithSampleLogins()
        let before = try everything(in: app)

        let command = try DetachedVaultkeep(["add", "--title", "Shop"], terminal: false, socket: app.socket)
        let end = try await command.end()

        #expect(end.exitCode == 64)
        #expect(end.errorText.contains("--password-stdin"))
        #expect(end.errorText.contains("--generate"))
        #expect(try everything(in: app) == before)
    }

    /// The last two have no website: the title then stands for it.
    @Test(arguments: [(["--title", "Bank", "--username", "ANN", "--url", "bank.example.com"], "Bank"),
                      (["--title", "Mail", "--username", "ann@example.com"], "Mail"),
                      (["--title", "bank", "--username", "ann"], "Bank"),
                      (["--title", "www.bank.example.com", "--username", "ann"], "Bank")])
    func aLoginThatIsAlreadySavedStopsAddUnlessAllowed(options: [String], title: String) async throws {
        let app = try await appWithSampleLogins()
        let before = try everything(in: app)
        let existing = try #require(before.first { $0.title.value == title })

        let refused = try await app.vaultkeep(["add", "--generate"] + options)

        #expect(refused.exitCode == 15)
        #expect(refused.text == "")
        #expect(refused.errorText.contains(existing.id.uuidString))
        for secret in sampleSecrets { #expect(!refused.errorText.contains(secret)) }
        #expect(try everything(in: app) == before)

        let allowed = try await app.vaultkeep(["add", "--generate", "--allow-duplicate"] + options)

        #expect(allowed.exitCode == 0)
        #expect(try everything(in: app).count == before.count + 1)
    }

    @Test(arguments: [
        ["--generate"], ["--title", "", "--generate"], ["--title", "  ", "--username", "me", "--generate"],
        // A zero-width space, which saving trims away.
        ["--title", "\u{200B}", "--username", "me", "--generate"],
        ["--title", "Shop", "--password", "hunter3"], ["--title", "Shop", "--totp", "JBSWY3DPEHPK3PXP"],
        ["--title", "Shop", "--notes", "x"], ["--title", "Shop", "hunter3"],
        ["--title", "Shop", "--generate", "--password-stdin"], ["--title", "Shop", "--password-stdin", "--totp-stdin"],
        ["--title", "Shop", "--password-stdin", "--notes-stdin"],
        ["--title", "Shop", "--generate", "--totp-stdin", "--notes-stdin"],
        ["--title", "Shop", "--password-stdin", "--length", "20"], ["--title", "Shop", "--password-stdin", "--words", "4"],
        ["--title", "Shop", "--password-stdin", "--no-symbols"], ["--title", "Shop", "--password-stdin", "--no-ambiguous"],
        ["--title", "Shop", "--generate", "--length", "7"], ["--title", "Shop", "--generate", "--vault", "x"],
    ])
    func wrongUsageOfAddSavesNothingAndAsksNobody(options: [String]) async throws {
        let app = try await appWithSampleLogins()
        let before = try everything(in: app)

        let result = try await run(app, ["add"] + options, input: "typed-secret\n")

        #expect(result.exitCode == 64)
        #expect(result.text == "")
        #expect(try everything(in: app) == before)
        #expect(app.asked.isEmpty)
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct EditTests {
    @Test func editChangesOnlyWhatIsGivenAndKeepsTheOldPassword() async throws {
        let app = try await appWithSampleLogins()
        let before = try login("Bank", in: app)

        let result = try await run(app, ["edit", "bank", "--password-stdin"], input: "new-secret\n")

        #expect(result.exitCode == 0)
        #expect(result.text == "\(before.id.uuidString)\n")
        #expect(result.errorText.contains("vaultkeep copy \(before.id.uuidString)"))
        #expect(!result.errorText.contains("new-secret"))
        let after = try login("Bank", in: app)
        #expect(after.password.value == "new-secret")
        #expect(after.passwordHistory.map(\.password) == ["hunter2-secret"])
        var expected = CredentialDraft(before)
        expected.password = "new-secret"
        #expect(CredentialDraft(after) == expected)
        // Untouched fields keep their stamps, so that a change made elsewhere to them wins when merging.
        #expect(after.title == before.title)
        #expect(after.urls == before.urls)
        #expect(after.notes == before.notes)
        #expect(app.asked.last?.action == "Change the password of the login “bank”")
    }

    /// "é" as one character and as two compare equal as text, but a website gets the bytes.
    @Test func editStoresAPasswordInAnotherUnicodeSpelling() async throws {
        let app = try await appWithSampleLogins()
        #expect(try await run(app, ["edit", "bank", "--password-stdin"], input: "caf\u{E9}\n").exitCode == 0)

        let result = try await run(app, ["edit", "bank", "--password-stdin"], input: "cafe\u{301}\n")

        #expect(result.exitCode == 0)
        #expect(Array(try login("Bank", in: app).password.value.utf8) == Array("cafe\u{301}".utf8))
    }

    @Test func editTakesNewValuesForTheOtherFields() async throws {
        let app = try await appWithSampleLogins()
        let id = try login("Bank", in: app).id

        let result = try await run(app, ["edit", id.uuidString, "--new-title", "Savings", "--new-username", "bea",
                                         "--url", "savings.test", "--tag", "long", "--notes-stdin"],
                                   input: "kept\n")

        #expect(result.exitCode == 0)
        let after = try #require(app.session.vault?[id])
        #expect(after.title.value == "Savings")
        #expect(after.username.value == "bea")
        #expect(after.urls.value == ["savings.test"])
        #expect(after.tags.value == ["long"])
        #expect(after.notes.value == "kept")
        #expect(after.password.value == "hunter2-secret")
        #expect(after.customFields.value.count == 2)
        #expect(try app.titlesOnDisk().contains("Savings"))
        #expect(app.asked.last?.action
                == "Change the title, username, websites, tags and notes of the login “Bank” with the username “ann”. "
                + "New websites: “https://savings.test”")
    }

    @Test func emptyValuesAndTheClearOptionsClear() async throws {
        let app = try await appWithSampleLogins()

        let result = try await app.vaultkeep("edit", "Bank", "--new-username", "", "--url", "", "--tag", "",
                                             "--clear-notes", "--clear-totp")

        #expect(result.exitCode == 0)
        let after = try login("Bank", in: app)
        #expect(after.username.value == "")
        #expect(after.urls.value == [])
        #expect(after.tags.value == [])
        #expect(after.notes.value == "")
        #expect(after.totpSecret.value == "")
        #expect(after.password.value == "hunter2-secret")
    }

    @Test func editCanGenerateOrAskForTheNewPassword() async throws {
        let app = try await appWithSampleLogins()

        #expect(try await app.vaultkeep("edit", "Bank", "--generate", "--words", "4").exitCode == 0)
        let generated = try login("Bank", in: app).password.value
        #expect(generated != "hunter2-secret")

        let command = try DetachedVaultkeep(["edit", "Bank", "--password-prompt"], terminal: true, socket: app.socket)
        try await command.wait(until: "Password: ")
        command.type("typed-secret\n")
        try await command.wait(until: "Password again: ")
        command.type("typed-secret\n")

        #expect(try await command.end().exitCode == 0)
        let after = try login("Bank", in: app)
        #expect(after.password.value == "typed-secret")
        #expect(Set(after.passwordHistory.map(\.password)) == ["hunter2-secret", generated])
    }

    @Test(arguments: ["--password-stdin", "--totp-stdin", "--notes-stdin"], ["", "\n"])
    func emptyStandardInputIsWrongUsageAndChangesNothing(option: String, input: String) async throws {
        let app = try await appWithSampleLogins()
        let before = try everything(in: app)

        for command in [["edit", "Bank", option], ["add", "--title", "Shop", option]] {
            let result = try await run(app, command, input: input)

            #expect(result.exitCode == 64)
            #expect(result.text == "")
        }
        #expect(try everything(in: app) == before)
        #expect(app.asked.isEmpty)
    }

    /// Spaces alone would be trimmed to nothing, which would remove the secret.
    @Test(arguments: ["  \n", "\u{200B}\n", "not a secret!\n",
                      "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&algorithm=MD5"])
    func anUnusableOneTimeCodeSecretIsWrongUsage(input: String) async throws {
        let app = try await appWithSampleLogins()
        let before = try everything(in: app)

        for command in [["edit", "Bank", "--totp-stdin"], ["add", "--title", "Shop", "--generate", "--totp-stdin"]] {
            let result = try await run(app, command, input: input)

            #expect(result.exitCode == 64)
            #expect(result.text == "")
            #expect(!result.errorText.contains("JBSWY3DPEHPK3PXP"))
            #expect(!result.errorText.contains("not a secret"))
        }
        #expect(try everything(in: app) == before)
    }

    @Test(arguments: [
        [], ["--new-title", ""], ["--new-title", " "], ["--new-title", "\u{200B}"], ["--title", "x"],
        ["--password", "hunter3"],
        ["--generate", "--password-stdin"], ["--generate", "--password-prompt"],
        ["--password-prompt", "--password-stdin"], ["--password-stdin", "--notes-stdin"],
        ["--totp-stdin", "--clear-totp"], ["--notes-stdin", "--clear-notes"], ["--length", "20"],
        ["--new-username", "x", "--length", "20"], ["--new-username", "x", "--allow-duplicate"],
        ["--new-username", "x", "--vault", "x"],
    ])
    func wrongUsageOfEditChangesNothingAndAsksNobody(options: [String]) async throws {
        let app = try await appWithSampleLogins()
        let before = try everything(in: app)

        let result = try await run(app, ["edit", "Bank"] + options, input: "typed-secret\n")

        #expect(result.exitCode == 64)
        #expect(result.text == "")
        #expect(try everything(in: app) == before)
        #expect(app.asked.isEmpty)
    }

    @Test(arguments: [(["nobody"], 13), (["Mail"], 14), (["Bank", "--username", "bob"], 13)])
    func aNameThatDoesNotMeanOneLoginChangesNothing(name: [String], code: Int) async throws {
        let app = try await appWithSampleLogins()
        let before = try everything(in: app)

        let result = try await app.vaultkeep(["edit"] + name + ["--new-title", "Other"])

        #expect(result.exitCode == code)
        #expect(result.text == "")
        #expect(try everything(in: app) == before)
    }

    @Test func clearingTheOnlyNameOfALoginIsWrongUsageAlsoWithAWebsite() async throws {
        let app = try await appWithSampleLogins()
        let id = try app.session.add(CredentialDraft(username: "only")).id
        let before = try everything(in: app)

        let result = try await app.vaultkeep("edit", id.uuidString, "--new-username", "", "--url", "shop.test")

        #expect(result.exitCode == 64)
        #expect(result.text == "")
        #expect(try everything(in: app) == before)
    }

    @Test func usernameNarrowsTheName() async throws {
        let app = try await appWithSampleLogins()

        let result = try await app.vaultkeep("edit", "Mail", "--username", "bob", "--new-title", "Post")

        #expect(result.exitCode == 0)
        #expect(try login("Post", in: app).username.value == "bob")
    }

    @Test func aChangeToTheSameValuesSaysThatNothingWasChanged() async throws {
        let app = try await appWithSampleLogins()
        let id = try login("Bank", in: app).id
        let before = try everything(in: app), sequence = app.session.vault?.sequence

        let result = try await run(app, ["edit", "Bank", "--new-username", "ann", "--password-stdin"],
                                   input: "hunter2-secret")

        #expect(result.exitCode == 0)
        #expect(result.text == "\(id.uuidString)\n")
        #expect(result.errorText.contains("Nothing was changed"))
        #expect(!result.errorText.contains("vaultkeep copy"))
        #expect(try everything(in: app) == before)
        #expect(app.session.vault?.sequence == sequence)
    }

    /// An earlier version saved links that are refused now.
    @Test func aRefusedSecretAlreadyThereDoesNotStopOtherChanges() async throws {
        let app = try await appWithSampleLogins()
        let refused = "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&algorithm=MD5"
        try app.session.add(CredentialDraft(title: "Old", password: "pw", totpSecret: refused))

        let result = try await app.vaultkeep("edit", "Old", "--new-username", "me")

        #expect(result.exitCode == 0)
        #expect(try login("Old", in: app).totpSecret.value == refused)
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct WriteTests {
    @Test(arguments: [["add", "--title", "Shop", "--generate"], ["edit", "Bank", "--new-title", "Shop"]])
    func aFailedSaveIsNotReportedAsSuccess(command: [String]) async throws {
        let app = try await appWithSampleLogins()
        try app.setVaultWritable(false)

        let result = try await app.vaultkeep(command)

        #expect(result.exitCode == 1)
        #expect(result.text == "")
        #expect(result.errorText.contains("not on disk"))
        #expect(!result.errorText.contains("vaultkeep copy"))
        #expect(app.session.failedSave != nil)
        // Held in the app.
        #expect(try login("Shop", in: app).title.value == "Shop")
        #expect(try !app.titlesOnDisk().contains("Shop"))

        // Trying again: the app has the change, the disk still does not.
        let again = try await app.vaultkeep(command[0] == "edit" ? ["edit", "Shop", "--new-title", "Shop"] : command)
        #expect(again.exitCode == 1)
        #expect(again.text == "")
        #expect(try everything(in: app).filter { $0.title.value == "Shop" }.count == 1)

        try app.setVaultWritable(true)
        let saved = try await app.vaultkeep("edit", "Shop", "--new-title", "Shop")
        #expect(saved.exitCode == 0)
        #expect(try app.titlesOnDisk().contains("Shop"))
    }

    @Test(arguments: [["add", "--title", "Shop", "--generate"], ["edit", "Bank", "--new-title", "Shop"]])
    func aRefusalOrALockedVaultWritesNothing(command: [String]) async throws {
        let app = try await appWithSampleLogins()
        app.user = .refuses

        #expect(try await app.vaultkeep(command).exitCode == 12)
        app.session.lock()
        #expect(try await app.vaultkeep(command).exitCode == 11)
        #expect(try !app.titlesOnDisk().contains("Shop"))
    }

    @Test(arguments: [["add", "--title", "Shop", "--generate"], ["edit", "Bank", "--new-title", "Shop"]])
    func aLockWhileAWriteWaitsWritesNothing(command: [String]) async throws {
        let app = try await appWithSampleLogins()
        app.user = .ignores
        let waiting = Task { try await app.vaultkeep(command) }
        let prompt = try await app.prompt()

        app.session.lock()
        app.commands.answer(prompt.id, allow: true)

        #expect(try await waiting.value.exitCode == 11)
        #expect(try !app.titlesOnDisk().contains("Shop"))
    }

    @Test func aLoginDeletedWhileTheUserIsAskedIsNotBroughtBack() async throws {
        let app = try await appWithSampleLogins()
        let id = try login("Bank", in: app).id
        app.user = .ignores
        let waiting = Task { try await app.vaultkeep("edit", id.uuidString, "--new-title", "Shop") }
        let prompt = try await app.prompt()

        try app.session.delete(id)
        app.commands.answer(prompt.id, allow: true)

        let result = try await waiting.value
        #expect(result.exitCode == 13)
        #expect(result.text == "")
        #expect(app.session.vault?[id] == nil)
        #expect(try !app.titlesOnDisk().contains("Shop"))
    }

    /// The change is made to the login as it is when the answer comes.
    @Test func aChangeMadeWhileTheUserIsAskedIsKept() async throws {
        let app = try await appWithSampleLogins()
        let id = try login("Bank", in: app).id
        app.user = .ignores
        let first = try await app.startCommand("edit", "Bank", "--new-username", "bea")
        let prompt = try await app.prompt()
        let second = try await app.startCommand("edit", "Bank", "--tag", "late")

        var draft = CredentialDraft(try #require(app.session.vault?[id]))
        draft.notes = "written in the app"
        try app.session.update(id, to: draft)
        app.commands.answer(prompt.id, allow: true)

        #expect(try await first.value.exitCode == 0)
        #expect(try await second.value.exitCode == 0)
        let after = try #require(app.session.vault?[id])
        #expect(after.username.value == "bea")
        #expect(after.tags.value == ["late"])
        #expect(after.notes.value == "written in the app")
    }

    @Test(arguments: [StandardOutput.unwritable, .closedPipe])
    func anIdentifierThatCannotBeWrittenIsNotReadAsNotSaved(output: StandardOutput) async throws {
        let app = try await appWithSampleLogins()

        let result = try await app.vaultkeep(["add", "--title", "Shop", "--generate"], standardOutput: output)

        #expect(result.exitCode == 1)
        #expect(result.errorText.contains("The login is saved"))
        #expect(try app.titlesOnDisk().contains("Shop"))
    }

    @Test func writingIsNotUseOfTheApp() async throws {
        let app = try await appWithSampleLogins()
        #expect(try await app.vaultkeep("edit", "Bank", "--tag", "one").exitCode == 0)
        app.session.autoLockInterval = nil
        try await Task.sleep(for: .seconds(2))

        #expect(try await app.vaultkeep("edit", "Bank", "--tag", "two").exitCode == 0)
        #expect(try await app.vaultkeep("add", "--title", "Shop", "--generate").exitCode == 0)

        // Two idle seconds have passed since the vault was last used, though not since the writes.
        app.session.autoLockInterval = .seconds(2)
        app.session.lockIfIdle()
        #expect(app.session.vault == nil)
    }
}
#endif
