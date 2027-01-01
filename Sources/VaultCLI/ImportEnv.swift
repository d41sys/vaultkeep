import ArgumentParser
import Foundation
import VaultCore

struct ImportEnv: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Move the secrets of an .env file into the vault.",
        discussion: """
            Saves one new login with the title you give, and each variable as a secret custom field of it. With --output \
            it also writes a file that names those fields in place of their values, for vaultkeep run --env-file. That file \
            holds no secret.

            Prints only the identifier of the login. The .env file is not changed: delete it yourself once the new one \
            works. Needs VaultKeep running and unlocked, with command-line access turned on, and your approval of the \
            terminal, which shows the names of the variables and no values.
            """)

    @Argument(help: "The .env file.", completion: .file())
    var file: String

    @Option(help: "The title of the new login. No other login may have it.")
    var title: String?

    @Option(help: "Take only these variables, with commas between them.")
    var only: String?

    @Option(name: .shortAndLong, help: ArgumentHelp("Write the file for vaultkeep run.", valueName: "file"), completion: .file())
    var output: String?

    @Flag(help: "Replace the output file if there is one.")
    var force = false

    @Flag(help: "Print the names of the variables that would be taken, and save nothing.")
    var dryRun = false

    private var name: String { (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    func validate() throws {
        if !dryRun, name.isEmpty { throw ValidationError("Give the new login a title with --title.") }
        if name.contains(where: \.isNewline) { throw ValidationError("--title has more than one line.") }
        if output?.isEmpty == true { throw ValidationError("--output is empty.") }
        if force, output == nil { throw ValidationError("--force needs --output.") }
    }

    func run() throws {
        let all = try variables()
        var taken = all.filter { !$0.value.isEmpty }
        if let only {
            let wanted = Set(only.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            for name in wanted.sorted() where !taken.contains(where: { $0.name == name }) {
                throw ValidationError("\(file) has no value for \(name). Nothing was saved.")
            }
            taken.removeAll { !wanted.contains($0.name) }
        }
        guard !taken.isEmpty else { throw ValidationError("There is no variable with a value to take. Nothing was saved.") }
        if dryRun {
            for variable in taken { try Output.write(variable.name) }
            return
        }
        // Before the user is asked for an approval that would be in vain.
        if let output {
            if OutputFile.isSame(file, output) {
                throw ValidationError("The output would replace the file with the secrets. Nothing was saved.")
            }
            if !force, OutputFile.exists(output) { throw OutputFile.alreadyThere(output) }
        }

        var changes = LoginChanges(title: name)
        changes.custom = taken.map { NewField(name: $0.name, value: $0.value, secret: true) }
        guard case .saved(let id, _) = try AppConnection.send(.add(changes, kind: .login, allowDuplicate: true, needsNewTitle: true))
        else { throw AppConnection.unexpectedAnswer() }
        // From here on the login is there, whatever else fails.
        func say(_ line: String) { try? Output.write(line, to: .standardError) }
        say("Saved \(taken.count) \(taken.count == 1 ? "value" : "values") as the login “\(name)”.")
        for variable in taken where variable.value.contains("${") {
            say("The value of \(variable.name) has ${…} in it. It was saved as it stands, and vaultkeep run does not replace that.")
        }
        if let output {
            let lines = all.map { variable in
                taken.contains { $0.name == variable.name } ? "\(variable.name):custom:\(variable.name)=\(name)"
                    : "# \(variable.name) \(variable.value.isEmpty ? "had no value" : "is not in the vault")"
            }
            try OutputFile.write(Data((lines.joined(separator: "\n") + "\n").utf8), to: output, force: force)
        }
        try Output.write(id.uuidString)
        say("\(file) still holds the secrets. Delete it once everything works without it.")
    }

    private func variables() throws -> [(name: String, value: String)] {
        let data: Data
        do {
            data = try Data(contentsOf: URL(filePath: file))
        } catch {
            throw AppConnection.fail("\(file) cannot be read: \(error.localizedDescription) Nothing was saved.", code: 1)
        }
        do {
            return try EnvFile(data).variables
        } catch {
            throw ValidationError("Line \(error.line) of \(file) is not understood. Nothing was saved.")
        }
    }
}
