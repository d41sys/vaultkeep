import Foundation
import Testing
import VaultCore

/// A folder with an `.env` file, gone once nothing holds it.
private final class Project {
    let folder = FileManager.default.temporaryDirectory.appending(path: "vaultkeep-env-\(UUID().uuidString)")
    var file: String { path(".env") }
    var output: String { path("deploy.env") }

    init(_ text: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data(text.utf8).write(to: folder.appending(path: ".env"))
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func path(_ name: String) -> String { folder.appending(path: name).path(percentEncoded: false) }
    func text(_ name: String) throws -> String { try String(contentsOf: folder.appending(path: name), encoding: .utf8) }
}

private let sample = #"""
    # settings
    PLAIN=plain-secret
    export QUOTED="two words-secret" # a comment
    SINGLE='a\n$b #c-secret'
    SIGNS=a=b#c-secret   # a comment
    ESCAPED="line\none \"x\" \$y-secret"
    LINES="first-secret
    second-secret"
    SPACED = spaced-secret
    EMPTY=
    PLAIN=last-secret

    """#

@Suite(.timeLimit(.minutes(1))) struct ImportEnvUsageTests {
    @Test func aDryRunShowsTheNamesAlone() async throws {
        let project = try Project("\u{FEFF}" + sample.replacing("\n", with: "\r\n"))
        let result = try await vaultkeep(["import-env", project.file, "--dry-run"])
        #expect(result.exitCode == 0)
        #expect(result.text == "PLAIN\nQUOTED\nSINGLE\nSIGNS\nESCAPED\nLINES\nSPACED\n")
        #expect(!result.errorText.contains("secret"))
    }

    /// The line of each that is not understood.
    @Test(arguments: [
        ("A=1\nhunter2-secret\n", 2), ("A=\"open-secret\nB=2\n", 1), ("\n\n1A=x-secret", 3), ("A=\"x\" y-secret", 1),
        ("A B=x-secret", 1), ("A: x-secret", 1), ("A=\"1\n2\"\nexport X\n", 3),
    ])
    func aLineThatIsNotUnderstoodStopsAllWithItsNumberAlone(text: String, line: Int) async throws {
        let project = try Project(text)
        let result = try await vaultkeep(["import-env", project.file, "--title", "Shop"])
        #expect(result.exitCode == 64)
        #expect(result.errorText.contains("Line \(line) of"))
        #expect(!result.errorText.contains("secret"))
    }

    /// None gets as far as looking for the app, which would end with 10.
    @Test func whatCannotBeMeantIsWrongUsage() async throws {
        let project = try Project("A=x-secret\nB=\n")
        for (arguments, code) in [
            ([], 64), (["--title", " "], 64), (["--title", "Shop", "--only", "C"], 64), (["--title", "Shop", "--only", "B"], 64),
            (["--title", "Shop", "--output", project.file], 64), (["--title", "Shop", "--force"], 64),
        ] as [([String], Int32)] {
            #expect(try await vaultkeep(["import-env", project.file] + arguments).exitCode == code, "\(arguments)")
        }
        #expect(try await vaultkeep(["import-env", project.path("none"), "--title", "Shop"]).exitCode == 1)
        #expect(try project.text(".env") == "A=x-secret\nB=\n")
    }
}

#if DEBUG
@Suite(.timeLimit(.minutes(1))) @MainActor struct ImportEnvTests {
    private func emptyApp() async throws -> RunningApp {
        let app = try RunningApp()
        app.turnOnAccess()
        try await app.createVault()
        app.user = .allows
        return app
    }

    @Test func theValuesComeBackTheSameThroughRun() async throws {
        let app = try await emptyApp()
        let project = try Project(sample)

        let result = try await app.vaultkeep("import-env", project.file, "--title", "Shop, test", "--output", project.output)

        #expect(result.exitCode == 0)
        let login = try #require(app.session.vault?.credentials.first)
        #expect(result.text == login.id.uuidString + "\n")
        #expect(!result.errorText.contains("secret "))
        #expect(!result.errorText.contains("-secret"))
        #expect(result.errorText.hasSuffix("still holds the secrets. Delete it once everything works without it.\n"))
        #expect(app.asked.last?.action.hasPrefix("Add the login “Shop, test”, with the custom fields “PLAIN”") == true)
        #expect(login.customFields.value.allSatisfy { $0.isSecret })
        #expect(try project.text("deploy.env") == """
            PLAIN:custom:PLAIN=Shop, test
            QUOTED:custom:QUOTED=Shop, test
            SINGLE:custom:SINGLE=Shop, test
            SIGNS:custom:SIGNS=Shop, test
            ESCAPED:custom:ESCAPED=Shop, test
            LINES:custom:LINES=Shop, test
            SPACED:custom:SPACED=Shop, test
            # EMPTY had no value

            """)
        #expect(try project.text(".env") == sample)

        let shown = try await app.vaultkeep(
            "run", "--env-file", project.output, "--", "/bin/sh", "-c",
            #"printf '%s|' "$PLAIN" "$QUOTED" "$SINGLE" "$SIGNS" "$ESCAPED" "$LINES" "$SPACED""#)
        #expect(shown.text == #"last-secret|two words-secret|a\n$b #c-secret|a=b#c-secret|"# + "line\none \"x\" $y-secret|first-secret\nsecond-secret|spaced-secret|")
    }

    @Test func aTitleIsTakenOnce() async throws {
        let app = try await emptyApp()
        let project = try Project("A=1-secret\nB=2-secret\n")
        #expect(try await app.vaultkeep("import-env", project.file, "--title", "Shop", "--only", "A").exitCode == 0)
        let before = try app.titlesOnDisk()

        let again = try await app.vaultkeep("import-env", project.file, "--title", "shop", "--output", project.output)

        #expect(again.exitCode == 15)
        #expect(again.output.isEmpty)
        #expect(try app.titlesOnDisk() == before)
        #expect(app.session.vault?.credentials.first?.customFields.value.map(\.name) == ["A"])
        #expect(throws: (any Error).self) { try project.text("deploy.env") }
    }

    @Test func aRefusalSavesAndWritesNothing() async throws {
        let app = try await emptyApp()
        app.user = .refuses
        let project = try Project("A=1-secret\n")
        let result = try await app.vaultkeep("import-env", project.file, "--title", "Shop", "--output", project.output)
        #expect(result.exitCode == 12)
        #expect(app.session.vault?.credentials.isEmpty == true)
        #expect(throws: (any Error).self) { try project.text("deploy.env") }
    }

    @Test func aFileThatIsThereStaysUnlessItIsToBeReplaced() async throws {
        let app = try await emptyApp()
        let project = try Project("A=1-secret\nB=2-secret\n")
        try Data("mine".utf8).write(to: URL(filePath: project.output))
        #expect(try await app.vaultkeep("import-env", project.file, "--title", "Shop", "--output", project.output).exitCode == 1)
        #expect(try project.text("deploy.env") == "mine")
        #expect(app.asked.isEmpty)

        #expect(try await app.vaultkeep("import-env", project.file, "--title", "Shop", "--only", "A", "--output", project.output, "--force").exitCode == 0)
        #expect(try project.text("deploy.env") == "A:custom:A=Shop\n# B is not in the vault\n")
    }
}
#endif
