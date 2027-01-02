import Foundation
import Testing
@testable import VaultCore

/// Prints the variables a test sets. Nothing is printed for one that is not set.
private let show = ["--", "/bin/sh", "-c", #"printf '%s|%s|%s' "$FIRST" "$SECOND" "${THIRD-unset}""#]

/// A file that is gone once nothing holds it.
private final class EnvFile {
    let url = FileManager.default.temporaryDirectory.appending(path: "vaultkeep-run-\(UUID().uuidString).env")
    var path: String { url.path(percentEncoded: false) }

    init(_ text: String) throws { try Data(text.utf8).write(to: url) }
    deinit { try? FileManager.default.removeItem(at: url) }
}

@Suite(.timeLimit(.minutes(1))) struct RunUsageTests {
    /// None gets as far as looking for the app, which would end with 10.
    @Test(arguments: [
        ["run"], ["run", "--env", "A=Bank"], ["run", "--env", "A=Bank", "--"], ["run", "--", "true"],
        ["run", "--env", "A=Bank", "true"], ["run", "--env", "A", "--", "true"], ["run", "--env", "A=", "--", "true"],
        ["run", "--env", "1A=Bank", "--", "true"], ["run", "--env", "A B=Bank", "--", "true"],
        ["run", "--env", "A:nothing=Bank", "--", "true"], ["run", "--env", "A=Bank", "--env", "A=Mail", "--", "true"],
    ])
    func whatCannotBeMeantIsWrongUsage(arguments: [String]) async throws {
        let result = try await vaultkeep(arguments)
        #expect(result.exitCode == 64)
        #expect(result.output.isEmpty)
    }

    /// The file may be one for another program, with real secrets in it.
    @Test func aLineThatIsNoneIsToldByItsNumberAlone() async throws {
        let file = try EnvFile("# mine\n\nA=Bank\nhunter2-secret\n")
        let result = try await vaultkeep(["run", "--env-file", file.path, "--", "true"])
        #expect(result.exitCode == 64)
        #expect(result.errorText.contains("Line 4 of"))
        #expect(!result.errorText.contains("hunter2-secret"))
    }

    @Test func aFileThatIsMissingStartsNothing() async throws {
        let result = try await vaultkeep(["run", "--env-file", "/nonexistent/x.env", "--", "/bin/echo", "started"])
        #expect(result.exitCode == 1 && result.output.isEmpty)
    }
}

#if DEBUG
@Suite(.timeLimit(.minutes(1))) @MainActor struct RunTests {
    private func run(_ app: RunningApp, _ arguments: [String]) async throws -> CLIResult {
        try await vaultkeep(["run"] + arguments, socket: app.socket)
    }

    @Test func theCommandSeesTheValuesAndOneApprovalCoversThem() async throws {
        let app = try await appWithSampleLogins()

        let result = try await run(app, ["--env", "FIRST=bank", "--env", "SECOND:custom:PIN=Bank"] + show)

        #expect(result.text == "hunter2-secret|pin-secret|unset")
        #expect(result.exitCode == 0)
        #expect(app.asked.map(\.action) == [
            "Give a command the password of the login “bank” and the custom field “PIN” of the login “Bank”",
        ])
        for secret in sampleSecrets { #expect(!result.errorText.contains(secret)) }
    }

    @Test func aFileNamesValuesToo() async throws {
        let app = try await appWithSampleLogins()
        let file = try EnvFile("# of the bank\r\n\r\n  FIRST:username=Bank  \r\nSECOND:urls=Bank\r\n")

        let result = try await run(app, ["--env-file", file.path, "--env", "THIRD:notes=Bank"] + show)

        #expect(result.text == "ann|https://bank.example.com\nhttps://old.bank.test|first line\nsecond")
    }

    @Test func cardsAreTakenByTheirFieldsAndNotesByTheirIdentifier() async throws {
        let app = try await appWithSampleLogins()
        try app.session.add(CredentialDraft(title: "Visa", kind: .card, card: CardDetails(number: "4111 1111", code: "032")))
        try app.session.add(CredentialDraft(title: "Door", notes: "code 9", kind: .note))
        let note = try #require(app.session.vault?.items.first { $0.title.value == "Door" }).id.uuidString

        let result = try await run(app, ["--env", "FIRST:number=Visa", "--env", "SECOND:notes=\(note)"] + show)

        #expect(result.text == "4111 1111|code 9|unset")
    }

    /// The exit codes are those of `get`.
    @Test(arguments: [("No such", 13), ("Mail", 14), ("Visa", 13), ("bank:", 13)] as [(String, Int32)])
    func ifOneValueIsMissingNothingIsStarted(item: String, code: Int32) async throws {
        let app = try await appWithSampleLogins()
        try app.session.add(CredentialDraft(title: "Visa", kind: .card, card: CardDetails(number: "4111 1111")))

        let result = try await run(app, ["--env", "FIRST=Bank", "--env", "SECOND=\(item)", "--", "/bin/echo", "started"])

        #expect(result.exitCode == code)
        #expect(result.output.isEmpty)
        #expect(result.errorText.contains("Nothing was started, because of SECOND:"))
        for secret in sampleSecrets { #expect(!result.errorText.contains(secret)) }
    }

    @Test func withoutApprovalNothingIsStarted() async throws {
        let app = try await appWithSampleLogins()
        app.user = .refuses

        let result = try await run(app, ["--env", "FIRST=Bank", "--", "/bin/echo", "started"])

        #expect(result.exitCode == 12 && result.output.isEmpty)
    }

    @Test func aValueNoVariableCanHoldStartsNothing() async throws {
        let app = try await appWithSampleLogins()
        try app.session.add(CredentialDraft(title: "Nul", password: "a\0b"))

        let result = try await run(app, ["--env", "FIRST=Nul", "--", "/bin/echo", "started"])

        #expect(result.exitCode == 13 && result.output.isEmpty)
    }

    // MARK: --hide

    private func hiding(_ script: String, in app: RunningApp) async throws -> CLIResult {
        try await run(app, ["--hide", "--env", "FIRST=Bank", "--", "/bin/sh", "-c", script])
    }

    @Test func aPrintedSecretIsHiddenHoweverItIsCut() async throws {
        let app = try await appWithSampleLogins()
        let result = try await hiding("""
            echo "a $FIRST b $FIRST$FIRST"; printf hunter2-; sleep 0.2; echo secret; echo "error $FIRST" >&2; printf hunter2-sec
            """, in: app)
        let note = "<hidden by VaultKeep>"
        #expect(result.text == "a \(note) b \(note)\(note)\n\(note)\nhunter2-sec")
        #expect(result.errorText == "Waiting for approval in VaultKeep…\nerror \(note)\n")
        #expect(result.exitCode == 0)
    }

    @Test func theExitCodeIsThatOfTheCommand() async throws {
        let app = try await appWithSampleLogins()
        #expect(try await hiding("exit 3", in: app).exitCode == 3)
        let missing = try await run(app, ["--hide", "--env", "FIRST=Bank", "--", "/nonexistent/command"])
        #expect(missing.exitCode == 127 && missing.output.isEmpty)
        await #expect(throws: Crashed(signal: SIGTERM)) { try await hiding("kill -TERM $$", in: app) }
    }

    @Test func aLotOfOutputArrivesWhole() async throws {
        let app = try await appWithSampleLogins()
        let result = try await hiding("head -c 3000000 /dev/zero; echo $FIRST", in: app)
        #expect(result.output == Data(count: 3_000_000) + Data("<hidden by VaultKeep>\n".utf8))
    }

    @Test func outputThatCannotBeWrittenIsNoSuccess() async throws {
        let app = try await appWithSampleLogins()
        let result = try await app.vaultkeep(["run", "--hide", "--env", "FIRST=Bank", "--", "/bin/echo", "hi"], standardOutput: .unwritable)
        #expect(result.exitCode == 1)
        #expect(result.errorText.contains("cut short"))
    }

    @Test func aShortValueIsNamedAndNotHidden() async throws {
        let app = try await appWithSampleLogins()
        let result = try await run(app, ["--hide", "--env", "FIRST:username=Bank", "--env", "SECOND=Bank"] + show)
        #expect(result.text == "ann|<hidden by VaultKeep>|unset")
        #expect(result.errorText.contains("Not hidden, because shorter than 4 characters: FIRST"))
    }
}
#endif

@Suite(.timeLimit(.minutes(1))) struct RunFromAFileTests {
    private static let password = "correct horse"

    private func withVault(_ body: (String) async throws -> Void) async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "vaultkeep-run-\(UUID().uuidString).vaultkeep")
        defer { try? FileManager.default.removeItem(at: file) }
        let vault = try UnlockedVault.create(
            password: Self.password, kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16)))
        vault.add(CredentialDraft(title: "My API", username: "ann", password: "Đ-secret \"$HOME\" `x`\n"))
        try vault.serialized().write(to: file)
        try await body(file.path(percentEncoded: false))
    }

    private func run(_ vault: String, _ command: [String]) async throws -> CLIResult {
        try await vaultkeep(["run", "--env", "FIRST=My API", "--env", "SECOND:username=my api", "--vault", vault, "--password-stdin"]
                            + command, input: Data(Self.password.utf8))
    }

    @Test func theValuesComeFromTheFileAsTheyAre() async throws {
        try await withVault { vault in
            let result = try await run(vault, show)
            #expect(result.text == "Đ-secret \"$HOME\" `x`\n|ann|unset")
        }
    }

    @Test(arguments: [0, 3, 77] as [Int32]) func theExitCodeIsThatOfTheCommand(code: Int32) async throws {
        try await withVault { vault in
            let result = try await run(vault, ["--", "/bin/sh", "-c", "exit \(code)"])
            #expect(result.exitCode == code)
        }
    }

    /// Everything after `--` is the command's, also what looks like an option of ours, and it is found as a shell finds it.
    @Test func theArgumentsAreLeftAlone() async throws {
        try await withVault { vault in
            let result = try await run(vault, ["--", "printf", "%s\n", "--env", "--", "a b", "$FIRST"])
            #expect(result.text == "--env\n--\na b\n$FIRST\n")
        }
    }

    @Test func theValuesAreNotInTheArguments() async throws {
        try await withVault { vault in
            let result = try await run(vault, ["--", "/bin/sh", "-c", "/bin/ps -o args= -p $$; true"])
            #expect(result.exitCode == 0 && result.text.contains("/bin/sh"))
            #expect(!result.text.contains("Đ-secret"))
        }
    }

    @Test(arguments: [("/nonexistent/command", 127), ("/etc/hosts", 126)] as [(String, Int32)])
    func aCommandThatCannotBeStartedIsSaidToBe(command: String, code: Int32) async throws {
        try await withVault { vault in
            let result = try await run(vault, ["--", command])
            #expect(result.exitCode == code)
            #expect(result.errorText.contains("\(command) cannot be started"))
        }
    }

    /// The command is the process itself, so an interrupt at the terminal reaches it and nothing stays behind.
    @Test func aSignalEndsTheCommand() async throws {
        try await withVault { vault in
            await #expect(throws: (any Error).self) { try await run(vault, ["--", "/bin/sh", "-c", "kill -INT $$"]) }
        }
    }
}
