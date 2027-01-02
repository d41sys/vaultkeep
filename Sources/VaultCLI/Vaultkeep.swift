import ArgumentParser
import Foundation
import VaultCore

/// Wrong usage, here and in every subcommand, exits with 64 (`EX_USAGE`), as ArgumentParser does by itself.
@main
struct Vaultkeep: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vaultkeep",
        abstract: "VaultKeep from the terminal.",
        version: VaultKeepVersion.current,
        subcommands: [Status.self, Lock.self, List.self, Get.self, Totp.self, Copy.self, Run.self, Inject.self, ImportEnv.self, Add.self, Edit.self,
                      Archive.self, Unarchive.self, Delete.self, Check.self, Generate.self, GitCredential.self, DockerCredential.self,
                      AWSCredential.self])

    /// Docker finds its helpers by the name of the program.
    static func main() {
        let isForDocker = CommandLine.arguments.first.map { URL(filePath: $0).lastPathComponent } == DockerCredential.programName
        main(isForDocker ? [DockerCredential.configuration.commandName!] + CommandLine.arguments.dropFirst() : nil)
    }

    /// Without this, `vaultkeep` alone prints the help on standard output and succeeds, which a script that lost
    /// its command would take for a result.
    func run() throws {
        throw ValidationError("Missing command.")
    }
}
