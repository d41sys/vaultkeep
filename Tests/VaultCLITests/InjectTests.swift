import Foundation
import Testing
@testable import VaultCore

/// A folder that is gone once nothing holds it.
private final class Folder {
    let url = FileManager.default.temporaryDirectory.appending(path: "vaultkeep-inject-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
    deinit { try? FileManager.default.removeItem(at: url) }

    func path(_ name: String) -> String { url.appending(path: name).path(percentEncoded: false) }
    func write(_ data: Data, _ name: String) throws -> String {
        try data.write(to: url.appending(path: name))
        return path(name)
    }
    func write(_ text: String, _ name: String = "in") throws -> String { try write(Data(text.utf8), name) }
    func read(_ name: String) throws -> Data { try Data(contentsOf: url.appending(path: name)) }
    var names: [String] { get throws { try FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false)).sorted() } }
}

@Suite(.timeLimit(.minutes(1))) struct InjectUsageTests {
    /// None gets as far as looking for the app, which would end with 10.
    @Test(arguments: ["{{ vaultkeep:Bank", "{{vaultkeep:}}", "{{ vaultkeep:/username }}", "{{ vaultkeep:Bank\n}}"])
    func aPlaceholderThatIsNotCompleteIsToldByItsLineAlone(placeholder: String) async throws {
        let folder = try Folder()
        let input = try folder.write("hunter2-secret\n\n\(placeholder)\n")

        let result = try await vaultkeep(["inject", "-i", input, "-o", folder.path("out")])

        #expect(result.exitCode == 64)
        #expect(result.errorText.contains("Line 3 of"))
        #expect(!result.errorText.contains("hunter2-secret"))
        #expect(try folder.names == ["in"])
    }

    @Test func aFileWithoutPlaceholdersNeedsNoVault() async throws {
        let folder = try Folder()
        let bytes = Data([0xFF, 0x0A, 0x0D]) + Data("{{ other }} vaultkeep:Bank {{ x vaultkeep:Bank }}".utf8)

        let result = try await vaultkeep(["inject", "-i", folder.write(bytes, "in"), "-o", folder.path("out")])

        #expect(result.exitCode == 0)
        #expect(result.errorText.contains("no placeholder"))
        #expect(try folder.read("out") == bytes)
    }

    @Test func whatIsThereIsNotReplacedUnasked() async throws {
        let folder = try Folder()
        let input = try folder.write("new"), output = try folder.write("old", "out")

        #expect(try await vaultkeep(["inject", "-i", input, "-o", output]).exitCode == 1)
        #expect(try folder.read("out") == Data("old".utf8))
        #expect(try await vaultkeep(["inject", "-i", input, "-o", input, "--force"]).exitCode == 64)
        #expect(try await vaultkeep(["inject", "-i", input, "-o", output, "--force"]).exitCode == 0)
        #expect(try folder.read("out") == Data("new".utf8))
        #expect(try folder.names == ["in", "out"])
    }
}

#if DEBUG
@Suite(.timeLimit(.minutes(1))) @MainActor struct InjectTests {
    private func run(_ app: RunningApp, _ arguments: [String]) async throws -> CLIResult {
        try await vaultkeep(["inject"] + arguments, socket: app.socket)
    }

    @Test func everyPlaceholderGetsItsValueAndNothingElseChanges() async throws {
        let app = try await appWithSampleLogins()
        let folder = try Folder()
        func file(_ user: String, _ password: String, _ pin: String) -> Data {
            Data([0xEF, 0xBB, 0xBF]) + Data("a: \(user)\r\n\tb: \"\(password)\" # {{ .Values.x }}\r\n".utf8) + Data([0xE9])
                + Data("{\(pin)}\(password)".utf8)
        }
        let input = try folder.write(file("{{ vaultkeep:Bank/username }}", "{{vaultkeep:bank}}", "{{\tvaultkeep:Bank/custom:PIN }}"), "in")

        let result = try await run(app, ["-i", input, "-o", folder.path("out")])

        #expect(result.exitCode == 0)
        #expect(result.output.isEmpty && result.errorText == "Waiting for approval in VaultKeep…\n")
        #expect(try folder.read("out") == file("ann", "hunter2-secret", "pin-secret"))
        #expect(try FileManager.default.attributesOfItem(atPath: folder.path("out"))[.posixPermissions] as? Int == 0o600)
        #expect(app.asked.count == 1)
        #expect(app.asked[0].action.contains("the username of the login “Bank”"))
        #expect(app.asked[0].action.contains("the custom field “PIN” of the login “Bank”"))
    }

    @Test func standardInputGoesToStandardOutput() async throws {
        let app = try await appWithSampleLogins()
        let result = try await vaultkeep(["inject"], input: Data("x={{ vaultkeep:Bank }}".utf8), socket: app.socket)
        #expect(result.text == "x=hunter2-secret")
        #expect(result.exitCode == 0)
    }

    @Test func aTitleAndACustomFieldCanHaveSlashes() async throws {
        let app = try await appWithSampleLogins()
        try app.session.add(CredentialDraft(title: "AC/DC", username: "angus", password: "bell-secret",
                                            customFields: [CustomField(name: "a/b", value: "slash-secret", isSecret: true)]))
        let text = "{{ vaultkeep:AC/DC }} {{ vaultkeep:AC/DC/username }} {{ vaultkeep:AC/DC/custom:a/b }}"
        let result = try await vaultkeep(["inject"], input: Data(text.utf8), socket: app.socket)
        #expect(result.text == "bell-secret angus slash-secret")
    }

    /// The exit codes are those of `get`.
    @Test(arguments: [("No such", 13), ("Mail", 14), ("Bank/pasword", 13)] as [(String, Int32)])
    func oneNameThatIsWrongLeavesTheOldFile(item: String, code: Int32) async throws {
        let app = try await appWithSampleLogins()
        let folder = try Folder()
        let input = try folder.write("{{ vaultkeep:Bank }}\n{{ vaultkeep:\(item) }}"), output = try folder.write("old", "out")

        let result = try await run(app, ["-i", input, "-o", output, "--force"])

        #expect(result.exitCode == code)
        #expect(result.errorText.contains("because of \(item) in line 2"))
        #expect(!result.errorText.contains("hunter2-secret"))
        #expect(try folder.read("out") == Data("old".utf8))
        #expect(try folder.names == ["in", "out"])
    }

    @Test func aRefusalWritesNothing() async throws {
        let app = try await appWithSampleLogins()
        app.user = .refuses
        let folder = try Folder()

        let result = try await run(app, ["-i", folder.write("{{ vaultkeep:Bank }}"), "-o", folder.path("out")])

        #expect(result.exitCode == 12)
        #expect(result.output.isEmpty)
        #expect(try folder.names == ["in"])
    }

    @Test func aValueWithSeveralLinesIsPutInWithAWarning() async throws {
        let app = try await appWithSampleLogins()
        let result = try await vaultkeep(["inject"], input: Data("\n{{ vaultkeep:Bank/notes }}".utf8), socket: app.socket)
        #expect(result.text == "\nfirst line\nsecond")
        #expect(result.errorText.contains("Bank/notes in line 2 has more than one line"))
        #expect(!result.errorText.contains("first line"))
    }
}
#endif
