import Foundation
import LocalTransport
import Testing
import VaultCore
import VaultPlatform

#if DEBUG
/// The running app with access on, an unlocked vault and a user who allows.
@MainActor
func appWithSampleLogins() async throws -> RunningApp {
    let app = try RunningApp()
    app.turnOnAccess()
    try await app.createVault()
    try app.session.add(CredentialDraft(
        title: "Bank", urls: ["https://bank.example.com", "https://old.bank.test"], username: "ann",
        password: "hunter2-secret", notes: "first line\nsecond", totpSecret: "JBSWY3DPEHPK3PXP",
        customFields: [CustomField(name: "PIN", value: "pin-secret", isSecret: true),
                       CustomField(name: "Branch", value: "Main St")],
        tags: ["money", "home"]))
    try app.session.add(CredentialDraft(title: "Mail", username: "ann@example.com", password: "swordfish-secret"))
    try app.session.add(CredentialDraft(
        title: "mail", username: "bob",
        customFields: [CustomField(name: "Key", value: "one-secret", isSecret: true),
                       CustomField(name: "Key", value: "two-secret", isSecret: true)]))
    app.user = .allows
    return app
}

let sampleSecrets = ["hunter2-secret", "JBSWY3DPEHPK3PXP", "pin-secret", "swordfish-secret", "one-secret", "two-secret"]

@MainActor
private func id(of title: String, in app: RunningApp) throws -> String {
    try #require(app.session.vault?.credentials.first { $0.title.value == title }).id.uuidString
}

private func object(_ result: CLIResult) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: result.output) as? [String: Any])
}

/// The code for the sample secret now, and in the period just before, which a slow command may have answered in.
func currentCodes() throws -> [String] {
    let totp = try #require(TOTP("JBSWY3DPEHPK3PXP"))
    return [totp.code(), totp.code(at: Date(timeIntervalSinceNow: -30))]
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct GetTests {
    @Test func getShowsALoginWithItsSecretsHidden() async throws {
        let app = try await appWithSampleLogins()

        let result = try await app.vaultkeep("get", "bANK")

        #expect(result.exitCode == 0)
        #expect(result.text == """
            id: \(try id(of: "Bank", in: app))
            title: Bank
            username: ann
            urls: https://bank.example.com
            urls: https://old.bank.test
            tags: money
            tags: home
            password: (hidden)
            totp: (hidden)
            totp-secret: (hidden)
            custom:PIN: (hidden)
            custom:Branch: Main St
            notes:
            first line
            second

            """)
        #expect(app.asked.last?.action == "Show the login “bANK”, without its secrets")
    }

    @Test func revealShowsTheSecretsAndTheCurrentCode() async throws {
        let app = try await appWithSampleLogins()

        let before = try currentCodes()
        let result = try await app.vaultkeep("get", "Bank", "--reveal")
        let codes = before + (try currentCodes())

        #expect(result.exitCode == 0)
        #expect(result.text.contains("password: hunter2-secret\n"))
        #expect(result.text.contains("totp-secret: JBSWY3DPEHPK3PXP\n"))
        #expect(result.text.contains("custom:PIN: pin-secret\n"))
        #expect(codes.contains { result.text.contains("totp: \($0)\n") })
        #expect(app.asked.last?.action == "Show the login “Bank”, with its password and other secrets")
    }

    @Test func aLoginIsNamedByIdentifierOrByItsFullTitle() async throws {
        let app = try await appWithSampleLogins()
        let bank = try id(of: "Bank", in: app)

        for name in [bank, bank.lowercased()] {
            #expect(try await app.vaultkeep("get", name, "--field", "title").text == "Bank\n")
        }
        for name in ["Ban", "Bank ", "ann", UUID().uuidString] {
            let result = try await app.vaultkeep("get", name)
            #expect(result.exitCode == 13)
            #expect(result.text == "")
        }
    }

    @Test func thePromptNamesTheLoginAnIdentifierMeans() async throws {
        let app = try await appWithSampleLogins()

        _ = try await app.vaultkeep("get", try id(of: "Bank", in: app), "--field", "password")

        #expect(app.asked.last?.action == "Read the password of the login “Bank” with the username “ann”")
    }

    /// An unset variable in a script must not name the one login without a title.
    @Test(arguments: [["get", ""], ["totp", ""]]) func anEmptyNameIsWrongUsage(arguments: [String]) async throws {
        let app = try await appWithSampleLogins()
        try app.session.add(CredentialDraft(username: "nameless", password: "nameless-secret"))

        let result = try await app.vaultkeep(arguments)

        #expect(result.exitCode == 64)
        #expect(result.text == "")
        #expect(app.asked.isEmpty)
    }

    @Test func severalMatchesAreListedAndUsernameNarrowsThem() async throws {
        let app = try await appWithSampleLogins()

        let result = try await app.vaultkeep("get", "MAIL")

        #expect(result.exitCode == 14)
        #expect(result.text == "")
        let candidates = result.errorText
        #expect(candidates.contains("\(try id(of: "Mail", in: app))\tMail\tann@example.com\n"))
        #expect(candidates.contains("\(try id(of: "mail", in: app))\tmail\tbob\n"))
        for secret in sampleSecrets { #expect(!candidates.contains(secret)) }

        let narrowed = try await app.vaultkeep("get", "Mail", "--username", "BOB", "--field", "title")
        #expect(narrowed.text == "mail\n")
        #expect(app.asked.count == 1)
        // `--username` narrows an identifier and a single title too.
        #expect(try await app.vaultkeep("get", "Bank", "--username", "bob").exitCode == 13)
        let bank = try id(of: "Bank", in: app)
        #expect(try await app.vaultkeep("get", bank, "--username", "bob").exitCode == 13)
        #expect(try await app.vaultkeep("get", "Mail", "--username", "an").exitCode == 13)
    }

    @Test(arguments: [("title", "Bank\n"), ("username", "ann\n"), ("password", "hunter2-secret\n"),
                      ("urls", "https://bank.example.com\nhttps://old.bank.test\n"), ("notes", "first line\nsecond\n"),
                      ("tags", "money\nhome\n"), ("totp-secret", "JBSWY3DPEHPK3PXP\n"), ("custom:PIN", "pin-secret\n"),
                      ("custom:Branch", "Main St\n")])
    func fieldPrintsTheValueAndOneNewline(field: String, output: String) async throws {
        let app = try await appWithSampleLogins()

        let result = try await app.vaultkeep("get", "Bank", "--field", field)

        #expect(result.exitCode == 0)
        #expect(result.text == output)
    }

    @Test func fieldTOTPPrintsTheCurrentCode() async throws {
        let app = try await appWithSampleLogins()

        let before = try currentCodes()
        let result = try await app.vaultkeep("get", "Bank", "--field", "totp")

        #expect(try (before + currentCodes()).map { $0 + "\n" }.contains(result.text))
    }

    @Test(arguments: ["username", "password", "urls", "notes", "tags", "totp", "totp-secret", "custom:None",
                      "custom:Empty", "custom:pin"])
    func aFieldWithoutAValueExitsWith13(field: String) async throws {
        let app = try await appWithSampleLogins()
        try app.session.add(CredentialDraft(
            title: "Bare", customFields: [CustomField(name: "Empty", value: ""), CustomField(name: "PIN", value: "1")]))

        let result = try await app.vaultkeep("get", "Bare", "--field", field)

        #expect(result.exitCode == 13)
        #expect(result.text == "")
    }

    @Test func twoCustomFieldsWithOneNameExitWith14() async throws {
        let app = try await appWithSampleLogins()

        let result = try await app.vaultkeep("get", "mail", "--username", "bob", "--field", "custom:Key")

        #expect(result.exitCode == 14)
        #expect(result.text == "")
        #expect(!result.errorText.contains("one-secret"))
    }

    @Test(arguments: [["get"], ["get", "Bank", "--field", "secret"], ["get", "Bank", "--field", "Password"],
                      ["get", "Bank", "--json", "--field", "title"], ["totp"]])
    func wrongUsageExitsWith64(arguments: [String]) async throws {
        let app = try await appWithSampleLogins()

        let result = try await app.vaultkeep(arguments)

        #expect(result.exitCode == 64)
        #expect(result.text == "")
        #expect(app.asked.isEmpty)
    }

    @Test func jsonHasTheDocumentedKeysAndSaysWhatWasLeftOut() async throws {
        let app = try await appWithSampleLogins()

        let result = try await app.vaultkeep("get", "Bank", "--json")

        #expect(result.exitCode == 0)
        let json = try object(result)
        #expect(json.keys.sorted() == ["archived", "custom", "hidden", "id", "kind", "notes", "tags", "title", "urls",
                                       "username"])
        #expect(json["kind"] as? String == "login" && json["archived"] as? Bool == false)
        #expect(json["id"] as? String == (try id(of: "Bank", in: app)))
        #expect(json["notes"] as? String == "first line\nsecond")
        #expect(json["urls"] as? [String] == ["https://bank.example.com", "https://old.bank.test"])
        #expect(json["hidden"] as? [String] == ["password", "totp-secret", "totp", "custom:PIN"])
        let custom = try #require(json["custom"] as? [[String: Any]])
        #expect(custom.map { $0.keys.sorted() } == [["name", "secret"], ["name", "secret", "value"]])
        #expect(custom.map { $0["name"] as? String } == ["PIN", "Branch"])
        #expect(custom.map { $0["secret"] as? Bool } == [true, false])
        #expect(custom.last?["value"] as? String == "Main St")
        for secret in sampleSecrets { #expect(!result.text.contains(secret)) }
    }

    @Test func revealedJSONHasTheSecretsUnderTheirKeys() async throws {
        let app = try await appWithSampleLogins()

        let before = try currentCodes()
        let json = try object(try await app.vaultkeep("get", "Bank", "--json", "--reveal"))

        #expect(json.keys.sorted() == ["archived", "custom", "hidden", "id", "kind", "notes", "password", "tags", "title", "totp",
                                       "totp-secret", "urls", "username"])
        #expect(json["password"] as? String == "hunter2-secret")
        #expect(json["totp-secret"] as? String == "JBSWY3DPEHPK3PXP")
        #expect(try (before + currentCodes()).contains(try #require(json["totp"] as? String)))
        #expect(json["hidden"] as? [String] == [])
        let custom = try #require(json["custom"] as? [[String: Any]])
        #expect(custom.first?["value"] as? String == "pin-secret")

        // The same keys for a login without them.
        let empty = try object(try await app.vaultkeep("get", "mail", "--username", "bob", "--json", "--reveal"))
        #expect(empty["password"] as? String == "")
        #expect(empty["totp-secret"] as? String == "")
        #expect(empty["totp"] as? String == "")
    }

    /// What is not asked for does not leave the app, so it is looked at on the socket itself.
    @Test func aPlainGetCarriesNoSecretOverTheSocket() async throws {
        let app = try await appWithSampleLogins()
        let client = LocalSocketClient(path: app.socket, maxMessageLength: CommandProtocol.maxMessageLength)
        let request = CommandProtocol.encode(CommandRequest.get(LoginName("Bank"), reveal: false))

        // Off the main actor, which answers.
        let reply = try await blocking {
            try client.exchange(request) { String(decoding: $0, as: UTF8.self).contains("waitingForApproval") }
        }

        let text = String(decoding: reply, as: UTF8.self)
        #expect(text.contains("Main St"))
        for secret in try sampleSecrets + currentCodes() { #expect(!text.contains(secret)) }
    }

    @Test func totpPrintsTheCodeAndSaysHowLongItLasts() async throws {
        let app = try await appWithSampleLogins()

        let before = try currentCodes()
        let result = try await app.vaultkeep("totp", "bank")
        let codes = try before + currentCodes()

        #expect(result.exitCode == 0)
        #expect(codes.map { $0 + "\n" }.contains(result.text))
        #expect(result.errorText.contains("Seconds left: "))
        #expect(app.asked.last?.action == "Read the one-time code of the login “bank”")

        let json = try object(try await app.vaultkeep("totp", "bank", "--json"))
        #expect(json.keys.sorted() == ["code", "id", "remaining"])
        #expect(json["id"] as? String == (try id(of: "Bank", in: app)))
        #expect(try (before + currentCodes()).contains(try #require(json["code"] as? String)))
        #expect((1...30).contains(try #require(json["remaining"] as? Int)))
    }

    @Test func totpWithoutAUsableSecretExitsWith13() async throws {
        let app = try await appWithSampleLogins()
        #expect(try await app.vaultkeep("totp", "Mail", "--username", "bob").exitCode == 13)

        // Only an old or a synced vault can hold one.
        var draft = CredentialDraft(title: "Broken")
        draft.totpSecret = "not base32!"
        try app.session.add(draft)

        let result = try await app.vaultkeep("totp", "Broken")
        #expect(result.exitCode == 13)
        #expect(result.text == "")
        #expect(!result.errorText.contains("not base32"))
        #expect(try await app.vaultkeep("get", "Broken", "--field", "totp").exitCode == 13)
        #expect(try await app.vaultkeep("get", "Broken", "--field", "totp-secret").text == "not base32!\n")
    }

    @Test func notesAndFieldKeepNewlinesAndTabsInATerminalAndAPipeGetsExactBytes() async throws {
        let app = try await appWithSampleLogins()
        let value = "a\tb\r\nc\u{1B}[2J\u{202E}"
        try app.session.add(CredentialDraft(
            title: "Odd", username: value, password: value, notes: value,
            customFields: [CustomField(name: "n\nm", value: value)]))
        let escaped = "a\tb\\r\nc\\u{1B}[2J\\u{202E}"
        let oneLine = "a\\tb\\r\\nc\\u{1B}[2J\\u{202E}"

        for field in ["username", "password", "notes", "custom:n\nm"] {
            let piped = try await app.vaultkeep("get", "Odd", "--field", field)
            #expect(piped.output == Data("\(value)\n".utf8))
            let shown = try await app.vaultkeep(["get", "Odd", "--field", field], standardOutput: .terminal)
            #expect(shown.text == "\(escaped)\n")
        }

        let shown = try await app.vaultkeep(["get", "Odd", "--reveal"], standardOutput: .terminal)
        #expect(shown.text.hasSuffix("""
            username: \(oneLine)
            password: \(oneLine)
            custom:n\\nm: \(oneLine)
            notes:
            \(escaped)

            """))
        let piped = try await app.vaultkeep("get", "Odd", "--reveal")
        #expect(piped.text.hasSuffix("""
            username: \(value)
            password: \(value)
            custom:n\nm: \(value)
            notes:
            \(value)

            """))
        let json = try await app.vaultkeep(["get", "Odd", "--json", "--reveal"], standardOutput: .terminal)
        #expect(try object(json)["notes"] as? String == value)
        #expect(!json.text.contains("\u{202E}"))
    }

    @Test func thePromptNamesWhatIsReadAndCannotBeFaked() async throws {
        let app = try await appWithSampleLogins()
        app.user = .refuses

        let result = try await app.vaultkeep("get", "x”\nok", "--username", "u\u{202E}", "--field", "custom:“y”")

        #expect(result.exitCode == 12)
        #expect(result.text == "")
        #expect(app.asked.last?.action == "Read the custom field “\\u{201C}y\\u{201D}” of the login "
            + "“x\\u{201D}\\nok” with the username “u\\u{202E}”")
        app.commands.endPause()
        _ = try await app.vaultkeep("get", "Bank", "--field", "password")
        #expect(app.asked.last?.action == "Read the password of the login “Bank”")
    }

    @Test(arguments: [["get", "Bank"], ["get", "Bank", "--field", "password"], ["get", "nobody"], ["totp", "Bank"]])
    func aRefusalOrALockedVaultGivesNothing(arguments: [String]) async throws {
        let app = try await appWithSampleLogins()
        app.user = .refuses

        let refused = try await app.vaultkeep(arguments)
        #expect(refused.exitCode == 12)
        #expect(refused.text == "")

        app.session.lock()
        let locked = try await app.vaultkeep(arguments)
        #expect(locked.exitCode == 11)
        #expect(locked.text == "")
        #expect(app.asked.count == 1)
    }
}
#endif
