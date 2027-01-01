import Foundation
import Testing
@testable import VaultCore
import VaultPlatform

private let password = "correct horse"

/// A folder with a vault file and a backup, as `--vault` is pointed at. No app runs.
private final class VaultFolder {
    let folder = FileManager.default.temporaryDirectory.appending(path: "vaultkeep-direct-\(UUID().uuidString)")
    let file: URL
    let backup: URL
    var path: String { file.path(percentEncoded: false) }

    init() throws {
        file = folder.appending(path: "vault.vaultkeep")
        backup = folder.appending(path: "Backups/vault-20260101T000000.000Z.vaultkeep")
        try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
        let vault = try UnlockedVault.create(
            password: password, kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16)))
        vault.add(CredentialDraft(title: "Old", username: "ann", password: "old-secret"))
        try vault.serialized().write(to: backup)
        vault.add(CredentialDraft(title: "Bank", username: "ann", password: "hunter2-secret",
                                  totpSecret: "JBSWY3DPEHPK3PXP"))
        try vault.serialized().write(to: file)
    }

    deinit {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        try? FileManager.default.removeItem(at: folder)
    }

    /// Every file and folder, with what would tell a change.
    func snapshot() throws -> [String] {
        let manager = FileManager.default
        let root = folder.path(percentEncoded: false)
        return try ([""] + manager.subpathsOfDirectory(atPath: root)).sorted().map { name in
            let path = name.isEmpty ? root : "\(root)/\(name)"
            let attributes = try manager.attributesOfItem(atPath: path)
            let contents = manager.contents(atPath: path)?.base64EncodedString() ?? ""
            return "\(name) \(attributes[.modificationDate]!) \(attributes[.posixPermissions]!) "
                + "\(attributes[.systemFileNumber]!) \(contents)"
        }
    }
}

/// `vaultkeep` in Direct Mode, with the master password on standard input.
private func direct(_ arguments: [String], file: String, password input: String = password + "\n",
                    standardOutput: StandardOutput = .file) async throws -> CLIResult {
    try await vaultkeep(arguments + ["--vault", file, "--password-stdin"], input: Data(input.utf8),
                        standardOutput: standardOutput)
}

/// Without what the passing of time changes.
private func steady(_ output: Data) -> String {
    String(decoding: output, as: UTF8.self)
        .replacing(/("remaining":|Seconds left: )[0-9]+/) { "\($0.1)…" }
}

#if DEBUG
/// The running app with access on, logins of every shape and a user who allows.
@MainActor
private func appToCompareWith() async throws -> RunningApp {
    let app = try RunningApp()
    app.turnOnAccess()
    try await app.createVault()
    try app.session.add(CredentialDraft(
        title: "Bank", urls: ["https://bank.example.com", "https://old.bank.test"], username: "ann",
        password: "hunter2-secret", notes: "first line\nsecond", totpSecret: "JBSWY3DPEHPK3PXP",
        customFields: [CustomField(name: "PIN", value: "pin-secret", isSecret: true),
                       CustomField(name: "Branch", value: "Main St")],
        tags: ["money", "home"]))
    try app.session.add(CredentialDraft(title: "Mail", urls: ["mail.test"], username: "bob",
                                        password: "swordfish-secret"))
    try app.session.add(CredentialDraft(title: "mail", username: "cat", totpSecret: "not base32!"))
    try app.session.add(CredentialDraft(title: "Odd\u{1B}[2J", username: "u\u{202E}", password: "p\u{7}q",
                                        notes: "a\tb\n\u{9B}c"))
    // Logins of one title, some of one username too: every process must give them in one order.
    for username in ["eve", "dan", "dan", "fay", "gil", "hal"] {
        try app.session.add(CredentialDraft(title: "Twin", urls: ["twin.test"], username: username))
    }
    app.user = .allows
    return app
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct DirectAndAppModeTests {
    /// Every read, its failures included.
    static let commands = [
        ["list"], ["list", "BANK"], ["list", "--url", "bank.example.com"], ["list", "--json"], ["list", "nothing"],
        ["get", "bank"], ["get", "Bank", "--reveal", "--field", "notes"], ["get", "Bank", "--field", "urls"],
        ["get", "Bank", "--field", "password"], ["get", "Bank", "--field", "custom:PIN"], ["get", "Bank", "--json"],
        ["get", "Mail", "--username", "BOB", "--reveal"], ["get", "Mail", "--username", "bob", "--json", "--reveal"],
        ["get", "Mail"], ["get", "No such"], ["get", "Bank", "--field", "custom:Nothing"],
        ["get", "Mail", "--username", "bob", "--field", "notes"], ["totp", "Bank"], ["totp", "Bank", "--json"],
        ["totp", "Mail", "--username", "bob"], ["totp", "Mail", "--username", "cat"],
        ["list", "--url", "twin.test", "--json"], ["get", "Twin"], ["get", "Twin", "--username", "dan"],
        ["get", "Odd\u{1B}[2J"], ["get", "Odd\u{1B}[2J", "--field", "notes"],
    ]

    @Test(arguments: [StandardOutput.file, .terminal])
    func theOutputAndExitCodesAreThoseOfTheAppMode(standardOutput: StandardOutput) async throws {
        let app = try await appToCompareWith()
        _ = try await app.vaultkeep("list")  // Approved, so that no run says it is waiting.
        let file = app.vaultFile.path(percentEncoded: false)

        for command in Self.commands {
            // A one-time code may change between two runs: one of the app's on either side then has the same.
            let before = try await app.vaultkeep(command, standardOutput: standardOutput)
            let read = try await direct(command, file: file, standardOutput: standardOutput)
            let after = try await app.vaultkeep(command, standardOutput: standardOutput)

            #expect([steady(before.output), steady(after.output)].contains(steady(read.output)), "\(command)")
            #expect(steady(read.errorOutput) == steady(after.errorOutput), "\(command)")
            #expect(read.exitCode == after.exitCode, "\(command)")
        }
    }

    @Test func theAppIsNotAskedForAnythingAndNeedNotBeUnlocked() async throws {
        let app = try await appToCompareWith()
        app.session.lock()

        let result = try await VaultCLITests.vaultkeep(
            ["get", "Bank", "--field", "password", "--vault", app.vaultFile.path(percentEncoded: false),
             "--password-stdin"],
            input: Data(password.utf8), socket: app.socket)

        #expect(result.text == "hunter2-secret\n")
        #expect(app.lookups == 0)
        #expect(app.asked.isEmpty)
    }
}
#endif

@Suite(.timeLimit(.minutes(1))) struct DirectModeTests {
    @Test @MainActor func anEncryptedCopyOpens() async throws {
        let vault = try VaultFolder()
        let copy = FileManager.default.temporaryDirectory.appending(path: "vaultkeep-copy-\(UUID().uuidString).vaultkeep")
        let settings = "vaultkeep-direct-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: FileManager.default.temporaryDirectory
            .appending(path: settings).path(percentEncoded: false)))
        defer {
            try? FileManager.default.removeItem(at: copy)
            try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory
                .appending(path: "\(settings).plist"))
        }
        let session = VaultSession(store: VaultStore(directory: vault.folder), biometrics: NoBiometrics(),
                                   defaults: defaults, publishesAutoFillIdentities: false, observesSystemEvents: false)
        try await session.unlock(password: password)
        try session.saveEncryptedCopy(to: copy)

        let result = try await direct(["list"], file: copy.path(percentEncoded: false))

        #expect(result.exitCode == 0)
        #expect(result.text == "Bank\tann\t\nOld\tann\t\n")
    }

    @Test func theFileThatIsNamedIsRead() async throws {
        let vault = try VaultFolder()

        #expect(try await direct(["list"], file: vault.path).text == "Bank\tann\t\nOld\tann\t\n")
        #expect(try await direct(["list"], file: vault.backup.path(percentEncoded: false)).text == "Old\tann\t\n")
    }

    @Test func nothingInTheFolderChanges() async throws {
        let vault = try VaultFolder()
        let before = try vault.snapshot()

        for command in [["list"], ["get", "Bank", "--reveal"], ["totp", "Bank"], ["get", "No such"]] {
            _ = try await direct(command, file: vault.path)
        }
        _ = try await direct(["list"], file: vault.path, password: "wrong")

        #expect(try vault.snapshot() == before)
    }

    /// One newline is taken off, and only one.
    @Test(arguments: [(password, 0), (password + "\n", 0), (password + "\n\n", 16), ("wrong-secret\n", 16),
                      (" " + password, 16)] as [(String, Int32)])
    func thePasswordOnStandardInputLosesOneNewline(input: String, exitCode: Int32) async throws {
        let vault = try VaultFolder()

        let result = try await direct(["list"], file: vault.path, password: input)

        #expect(result.exitCode == exitCode)
        if exitCode != 0 {
            #expect(result.output.isEmpty)
            #expect(result.errorText == "Wrong master password, or the file is damaged.\n")
        }
    }

    @Test(arguments: ["", "\n"])
    func nothingOnStandardInputIsWrongUsage(input: String) async throws {
        let vault = try VaultFolder()

        let result = try await direct(["list"], file: vault.path, password: input)

        #expect(result.exitCode == 64)
        #expect(result.output.isEmpty)
    }

    enum Damage: CaseIterable {
        case notAVault, empty, truncated, changedRecord, newerFormat, hugeKeyDerivation
    }

    @Test(arguments: Damage.allCases)
    func aFileThatCannotBeUsedExits16(damage: Damage) async throws {
        let vault = try VaultFolder()
        var data = try Data(contentsOf: vault.file)
        func changing(_ change: (inout [String: Any]) throws -> Void) throws -> Data {
            var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            try change(&object)
            return try JSONSerialization.data(withJSONObject: object)
        }
        switch damage {
        case .notAVault: data = Data("title,password\n".utf8)
        case .empty: data = Data()
        case .truncated: data = data.prefix(data.count / 2)
        case .changedRecord:
            data = try changing { object in
                var records = try #require(object["records"] as? [[String: Any]])
                records[0]["box"] = Data(repeating: 0, count: 64).base64EncodedString()
                object["records"] = records
            }
        case .newerFormat: data = try changing { $0["format"] = 3 }
        case .hugeKeyDerivation:
            data = Data(String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "\"memoryKiB\":8", with: "\"memoryKiB\":4000000000").utf8)
        }
        try data.write(to: vault.file)

        let result = try await direct(["list"], file: vault.path)

        #expect(result.exitCode == 16)
        #expect(result.output.isEmpty)
        #expect(result.errorText.contains(damage == .newerFormat ? "newer version" : "damaged"))
        #expect(try Data(contentsOf: vault.file) == data)
    }

    @Test(arguments: ["missing", "folder", "unreadable"])
    func aFileThatCannotBeReadExits1(kind: String) async throws {
        let vault = try VaultFolder()
        var path = vault.path
        switch kind {
        case "missing": path += ".gone"
        case "folder": path = vault.folder.path(percentEncoded: false)
        default: try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        }

        let result = try await direct(["list"], file: path)

        #expect(result.exitCode == 1)
        #expect(result.output.isEmpty)
        #expect(result.errorText.hasPrefix("The file cannot be read: "))
    }

    @Test(arguments: [
        // Complete commands: what is missing would be complained about first.
        ["status"], ["lock"], ["generate"], ["add", "--title", "x"], ["edit", "x", "--new-title", "y"], ["copy", "x"],
    ])
    func otherCommandsDoNotTakeAFile(command: [String]) async throws {
        let vault = try VaultFolder()

        let result = try await vaultkeep(command + ["--vault", vault.path])

        #expect(result.exitCode == 64)
        #expect(result.errorText.contains("--vault"))
        #expect(result.output.isEmpty)
    }

    @Test(arguments: [
        ["list", "--password-stdin"], ["get", "Bank", "--password-stdin"], ["totp", "Bank", "--password-stdin"],
        ["list", "--vault", ""],
    ])
    func thereIsNoFileUnlessOneIsNamed(arguments: [String]) async throws {
        let result = try await vaultkeep(arguments, input: Data(password.utf8))

        #expect(result.exitCode == 64)
        #expect(result.output.isEmpty)
    }

    @Test func withoutATerminalThePasswordMustComeOnStandardInput() async throws {
        let vault = try VaultFolder()

        let result = try await DetachedVaultkeep(["list", "--vault", vault.path], terminal: false).end()

        #expect(result.exitCode == 64)
        #expect(result.output.isEmpty)
        #expect(result.errorText.contains("--password-stdin"))
    }

    /// Also when `--password-stdin` is given and standard input is the terminal: what is typed is never shown.
    @Test(arguments: [[], ["--password-stdin"]])
    func theTerminalAsksForThePasswordWithoutShowingIt(extra: [String]) async throws {
        let vault = try VaultFolder()
        let command = try DetachedVaultkeep(["list", "--vault", vault.path] + extra, terminal: true)

        try await command.wait(until: "Master password: ")
        #expect(!command.echoes)
        command.type(password + "\n")
        let result = try await command.end()

        #expect(result.exitCode == 0)
        #expect(result.output == "Bank\tann\t\nOld\tann\t\n")
        #expect(!command.screenText.contains(password))
        #expect(command.echoes)
    }

    @Test func anInterruptAtThePromptLeavesTheTerminalAsItWas() async throws {
        let vault = try VaultFolder()
        let command = try DetachedVaultkeep(["list", "--vault", vault.path], terminal: true)

        try await command.wait(until: "Master password: ")
        command.type("corr\u{3}")
        let result = try await command.end()

        #expect(result.signal == SIGINT)
        #expect(result.output.isEmpty)
        #expect(command.echoes)
    }
}
