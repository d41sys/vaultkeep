import ArgumentParser
import Darwin
import Foundation
import VaultCore

/// A variable and the value it gets, as `--env` and a line of `--env-file` name them.
struct Variable: ExpressibleByArgument, Equatable {
    var name: String
    var value: NamedValue

    /// `NAME=<item>` or `NAME:<field>=<item>`. Nil for anything else.
    init?(argument: String) {
        // An item can be called anything, so the field stands with the name.
        guard let equals = argument.firstIndex(of: "=") else { return nil }
        let item = String(argument[argument.index(after: equals)...])
        let target = argument[..<equals].split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard !item.isEmpty, target[0].wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else { return nil }
        var field = LoginField.password
        if target.count == 2 {
            guard let named = LoginField(String(target[1])) else { return nil }
            field = named
        }
        name = String(target[0])
        value = NamedValue(LoginName(item, kind: field.isOfCard ? .card : nil), field)
    }
}

/// Becomes the command it starts, which so has the terminal, the signals and the exit code to itself, unless its output
/// is filtered. What it is given is never an argument, which every user of the Mac could read.
struct Run: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Start a command with values from the vault as environment variables.",
        usage: "vaultkeep run [--env <NAME=item> ...] [--env-file <file> ...] -- <command> [<argument> ...]",
        discussion: """
            NAME=<item> gives the variable the password of a login, named by its full title or its identifier. \
            NAME:<field>=<item> gives it another field: \(LoginField.names). Secure notes are named by their \
            identifier. If a value is missing, or a title fits more than one item, the command is not started.

            The command, and what it starts in turn, can read the values, and so can other programs of yours while it \
            runs. What the command prints is not changed, unless you use --hide: a secret it prints is shown. Needs VaultKeep running and \
            unlocked, with command-line access turned on, and your approval of the terminal. With --vault it reads \
            that file instead, with the master password.
            """)

    @Option(help: ArgumentHelp("Set this variable. Can be given more than once.", valueName: "NAME=item"))
    var env: [Variable] = []

    @Option(help: ArgumentHelp("Set the variables this file names, one NAME=<item> on each line. It holds names of items and no secrets.",
                               valueName: "file"), completion: .file())
    var envFile: [String] = []

    @Flag(help: ArgumentHelp("Hide these values in what the command prints.", discussion: """
        Prints \(SecretFilter.note) in their place. A value under \(SecretFilter.shortest) characters is shown, and so is \
        one in another form, such as Base64. The command does not see a terminal as its output, so it may leave out colors.
        """))
    var hide = false

    @OptionGroup var source: SourceOptions

    @Argument(parsing: .postTerminator, help: "The command to start, after --, and its arguments.")
    var command: [String] = []

    func validate() throws {
        if command.isEmpty { throw ValidationError("Name the command to start after --.") }
        if command[0].isEmpty { throw ValidationError("The command is empty.") }
        if env.isEmpty, envFile.isEmpty { throw ValidationError("Name what the command gets with --env or --env-file.") }
    }

    func run() throws {
        let variables = try env + envFile.flatMap(Self.variables)
        var names: Set<String> = []
        for variable in variables where !names.insert(variable.name).inserted {
            throw ValidationError("\(variable.name) is named twice. Nothing was started.")
        }
        var hidden: [String] = []
        // All of them before the command starts, and in one request, which the user is asked about once.
        if !variables.isEmpty {
            switch try source.send(.values(variables.map(\.value))) {
            case .eachValue(let values) where values.count == variables.count:
                for (variable, value) in zip(variables, values) {
                    guard !value.utf8.contains(0) else {
                        throw AppConnection.fail("The value for \(variable.name) has a NUL character, which a variable cannot have. "
                                                 + "Nothing was started.", code: 13)
                    }
                    guard setenv(variable.name, value, 1) == 0 else {
                        throw AppConnection.fail("\(variable.name) cannot be set. Nothing was started.", code: 1)
                    }
                }
                if hide {
                    hidden = values
                    let short = zip(variables, values).filter { !$1.isEmpty && $1.count < SecretFilter.shortest }.map(\.0.name)
                    if !short.isEmpty {
                        try? Output.write("Not hidden, because shorter than \(SecretFilter.shortest) characters: "
                                          + "\(short.joined(separator: ", "))", to: .standardError)
                    }
                }
            case .valueFailed(let index, let error) where variables.indices.contains(index):
                try? Output.write("Nothing was started, because of \(variables[index].name):", to: .standardError)
                throw AppConnection.fail(error)
            default:
                throw AppConnection.unexpectedAnswer()
            }
        }
        throw hide ? try FilteredCommand.run(command, hiding: hidden) : Self.become(command)
    }

    private static func variables(in file: String) throws -> [Variable] {
        let text: String
        do {
            text = try String(contentsOf: URL(filePath: file), encoding: .utf8)
        } catch {
            throw AppConnection.fail("\(file) cannot be read: \(error.localizedDescription) Nothing was started.", code: 1)
        }
        return try text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated().compactMap { index, line in
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
            // Not shown: the line can be a secret, in a file that was meant for another program.
            guard let variable = Variable(argument: line) else {
                throw ValidationError("Line \(index + 1) of \(file) is not NAME=<item> or NAME:<field>=<item>. Nothing was started.")
            }
            return variable
        }
    }

    /// Only returns if that fails, with the codes a shell uses.
    private static func become(_ command: [String]) -> ExitCode {
        var arguments = command.map { strdup($0) } + [nil]
        execvp(command[0], &arguments)
        return cannotStart(command[0], errno)
    }

    static func cannotStart(_ program: String, _ reason: Int32) -> ExitCode {
        AppConnection.fail("\(program) cannot be started: \(String(cString: strerror(reason))).", code: reason == ENOENT ? 127 : 126)
    }
}
