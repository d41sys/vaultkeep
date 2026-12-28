import Foundation
import Testing
import VaultCore

@Suite(.timeLimit(.minutes(1))) struct GenerateTests {
    /// The one line a successful `vaultkeep generate` prints.
    private func generated(_ options: [String]) async throws -> String {
        let result = try await vaultkeep(["generate"] + options)
        #expect(result.exitCode == 0)
        #expect(result.errorText == "")
        #expect(result.text.hasSuffix("\n"))
        let value = String(result.text.dropLast())
        #expect(!value.contains("\n"))
        return value
    }

    @Test func printsAPasswordOf20CharactersOfEveryKind() async throws {
        let password = try await generated([])
        #expect(password.count == 20)
        #expect(password.contains { $0.isLowercase })
        #expect(password.contains { $0.isUppercase })
        #expect(password.contains { $0.isNumber })
        #expect(password.contains { PasswordCharacters.special.contains($0) })
    }

    @Test(arguments: [8, 128]) func takesALength(length: Int) async throws {
        let password = try await generated(["--length", String(length)])
        #expect(password.count == length)
    }

    @Test func leavesOutSymbols() async throws {
        let password = try await generated(["--no-symbols", "--length", "128"])
        #expect(password.allSatisfy { $0.isLetter || $0.isNumber })
    }

    @Test func leavesOutCharactersThatAreEasyToMisread() async throws {
        let password = try await generated(["--no-ambiguous", "--length", "128"])
        #expect(!password.contains { PasswordCharacters.ambiguous.contains($0) })
    }

    @Test(arguments: [3, 20]) func printsAPassphrase(words: Int) async throws {
        // One word of the list has the separator in it.
        let phrase = try await generated(["--words", String(words)]).replacingOccurrences(of: "yo-yo", with: "yoyo")
        let parts = phrase.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        #expect(parts.count == words)
        #expect(parts.allSatisfy { PasswordGenerator.wordList.contains($0) })
    }

    @Test(arguments: [
        ["generate", "--length", "7"], ["generate", "--length", "129"], ["generate", "--length", "many"],
        ["generate", "--length"], ["generate", "--words", "2"], ["generate", "--words", "21"],
        ["generate", "--words", "5", "--length", "20"], ["generate", "--words", "5", "--no-symbols"],
        ["generate", "--words", "5", "--no-ambiguous"], ["generate", "--symbols"], ["generate", "extra"],
        ["frobnicate"], ["--frobnicate"], [],
    ]) func wrongUsageExitsWith64(arguments: [String]) async throws {
        let result = try await vaultkeep(arguments)
        #expect(result.exitCode == 64)
        #expect(result.text == "")
        #expect(result.errorText != "")
    }

    @Test func helpDescribesTheCommandAndItsOptions() async throws {
        let root = try await vaultkeep(["--help"])
        #expect(root.exitCode == 0)
        #expect(root.text.contains("generate"))

        let generate = try await vaultkeep(["generate", "--help"])
        #expect(generate.exitCode == 0)
        for option in ["--length", "--no-symbols", "--no-ambiguous", "--words"] {
            #expect(generate.text.contains(option))
        }
    }

    @Test func printsTheVersion() async throws {
        let result = try await vaultkeep(["--version"])
        #expect(result.exitCode == 0)
        #expect(result.text == VaultKeepVersion.current + "\n")
        #expect(result.errorText == "")
    }
}
