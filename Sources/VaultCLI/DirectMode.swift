import ArgumentParser
import Foundation
import VaultCore

/// Where a command that only reads gets its answer: the running app, or the file that `--vault` names.
struct SourceOptions: ParsableArguments {
    @Option(help: ArgumentHelp("Read this vault, backup or encrypted copy file, without the app.", valueName: "file"), completion: .file())
    var vault: String?

    @Flag(help: "With --vault: read the master password from standard input.")
    var passwordStdin = false

    func validate() throws {
        if vault?.isEmpty == true { throw ValidationError("--vault is empty.") }
        if passwordStdin, vault == nil { throw ValidationError("--password-stdin needs --vault.") }
    }

    func send(_ request: CommandRequest) throws -> CommandResponse {
        guard let vault else { return try AppConnection.send(request) }
        return try DirectMode.answer(request, from: URL(filePath: vault), passwordStdin: passwordStdin)
    }
}

/// Direct Mode: one file, opened with the master password. It is only read: no lock file, no backup, no write, so
/// that looking cannot make anything worse. The app replaces its file in one step, so a read never sees half a save.
enum DirectMode {
    static func answer(_ request: CommandRequest, from file: URL, passwordStdin: Bool) throws -> CommandResponse {
        try read(file, passwordStdin: passwordStdin) { vault throws(CommandError) in try vault.answer(request) }
    }

    /// What `body` makes of the vault in `file`. The vault and its key are gone when this returns.
    static func read<Answer>(_ file: URL, passwordStdin: Bool,
                             _ body: (UnlockedVault) throws(CommandError) -> Answer) throws -> Answer {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch {
            throw AppConnection.fail("The file cannot be read: \(error.localizedDescription)", code: 1)
        }
        let password = try SecretInput.read("Master password: ", fromStandardInput: passwordStdin)
        do {
            return try body(try UnlockedVault.open(data, password: password))
        } catch let error as CommandError {
            throw AppConnection.fail(error)
        } catch VaultError.wrongPasswordOrCorrupted {
            throw AppConnection.fail("Wrong master password, or the file is damaged.", code: 16)
        } catch VaultError.unsupportedFormat {
            throw AppConnection.fail("The file was written by a newer version of VaultKeep. Update VaultKeep.", code: 16)
        } catch VaultError.damaged, VaultError.unsupportedKDF {
            throw AppConnection.fail(VaultError.notAVaultFile, code: 16)
        }
    }
}
