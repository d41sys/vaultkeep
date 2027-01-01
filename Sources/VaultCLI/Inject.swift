import ArgumentParser
import Darwin
import Foundation
import VaultCore

/// A text file with `{{ vaultkeep:<item>/<field> }}` where values belong. It is handled as bytes, so that whatever
/// stands around the placeholders stays the same, in any encoding that has ASCII in it.
struct Template {
    struct Placeholder {
        var range: Range<Data.Index>
        var line: Int
        /// As it stands in the file.
        var name: String
        var value: NamedValue
    }

    struct Malformed: Error {
        var line: Int
    }

    let data: Data
    private(set) var placeholders: [Placeholder] = []

    init(_ data: Data) throws(Malformed) {
        self.data = data
        var line = 1, counted = data.startIndex, from = data.startIndex
        while let word = data[from...].range(of: Data("vaultkeep:".utf8)) {
            from = word.upperBound
            // Only spaces between the braces and the word. Anything else is a placeholder of another program.
            let before = data[..<word.lowerBound]
            let spaces = before.reversed().prefix { $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\t") }.count
            let start = before.endIndex - spaces - 2
            guard start >= data.startIndex, data[start..<(start + 2)].elementsEqual("{{".utf8) else { continue }
            line += data[counted..<start].count { $0 == UInt8(ascii: "\n") }
            counted = start
            let rest = data[word.upperBound...].prefix { $0 != UInt8(ascii: "\n") }
            guard let end = rest.range(of: Data("}}".utf8)),
                  let name = String(bytes: rest[..<end.lowerBound], encoding: .utf8)?.trimmingCharacters(in: .whitespaces),
                  let value = Self.value(name) else { throw Malformed(line: line) }
            placeholders.append(Placeholder(range: start..<end.upperBound, line: line, name: name, value: value))
            from = end.upperBound
        }
    }

    /// `<item>` or `<item>/<field>`. A title can have a slash in it, and so can the name of a custom field.
    private static func value(_ name: String) -> NamedValue? {
        var item = name[...], field = LoginField.password
        let slash = name.range(of: "/custom:")?.lowerBound ?? name.lastIndex(of: "/")
        if let slash, let named = LoginField(String(name[name.index(after: slash)...])) {
            item = name[..<slash]
            field = named
        }
        guard !item.isEmpty else { return nil }
        return NamedValue(LoginName(String(item), kind: field.isOfCard ? .card : nil), field)
    }

    /// The file with `value` of each placeholder in its place.
    func filled(with value: (Placeholder) -> String) -> Data {
        var filled = Data(), from = data.startIndex
        for placeholder in placeholders {
            filled += data[from..<placeholder.range.lowerBound]
            filled += Data(value(placeholder).utf8)
            from = placeholder.range.upperBound
        }
        return filled + data[from...]
    }
}

struct Inject: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Put values from the vault into a file that has placeholders for them.",
        discussion: """
            A placeholder is {{ vaultkeep:<item> }} for the password of a login, named by its full title or its \
            identifier, or {{ vaultkeep:<item>/<field> }} for another field: \(LoginField.names). Secure notes are \
            named by their identifier. Everything else in the file stays as it is. If one value is missing, or a title \
            fits more than one item, nothing is written.

            The new file has the secrets in plain text, and only you can read it. Keep it out of version control. Needs \
            VaultKeep running and unlocked, with command-line access turned on, and your approval of the terminal. With \
            --vault it reads that file instead, with the master password.
            """)

    @Option(name: .shortAndLong, help: ArgumentHelp("The file with the placeholders. Without it, standard input.", valueName: "file"), completion: .file())
    var input: String?

    @Option(name: .shortAndLong, help: ArgumentHelp("The file to write. Without it, standard output.", valueName: "file"), completion: .file())
    var output: String?

    @Flag(help: "Replace the output file if there is one.")
    var force = false

    @OptionGroup var source: SourceOptions

    func validate() throws {
        if input?.isEmpty == true { throw ValidationError("--input is empty.") }
        if output?.isEmpty == true { throw ValidationError("--output is empty.") }
        if force, output == nil { throw ValidationError("--force needs --output.") }
        if input == nil, source.passwordStdin { throw ValidationError("--password-stdin needs --input: both would read standard input.") }
    }

    func run() throws {
        // Before the user is asked for an approval that would be in vain.
        if let output {
            if let input, Self.isSameFile(input, output) {
                throw ValidationError("The output would replace the file with the placeholders. Nothing was written.")
            }
            if !force, Self.exists(output) { throw Self.alreadyThere(output) }
        }
        let template: Template
        do {
            template = try Template(read())
        } catch let error as Template.Malformed {
            throw ValidationError("Line \(error.line) of \(input ?? "standard input") has a placeholder that is not {{ vaultkeep:<item>/<field> }}. Nothing was written.")
        }
        try write(template.filled(with: values(for: template)))
    }

    private func read() throws -> Data {
        do {
            guard let input else { return try FileHandle.standardInput.readToEnd() ?? Data() }
            return try Data(contentsOf: URL(filePath: input))
        } catch {
            throw AppConnection.fail("\(input ?? "Standard input") cannot be read: \(error.localizedDescription) Nothing was written.", code: 1)
        }
    }

    /// All of them in one request, which the user is asked about once.
    private func values(for template: Template) throws -> (Template.Placeholder) -> String {
        var wanted: [NamedValue] = []
        for placeholder in template.placeholders where !wanted.contains(placeholder.value) { wanted.append(placeholder.value) }
        guard !wanted.isEmpty else {
            try? Output.write("There is no placeholder in it. It was written as it is.", to: .standardError)
            return { $0.name }
        }
        func first(_ index: Int) -> Template.Placeholder? { template.placeholders.first { $0.value == wanted[index] } }
        switch try source.send(.values(wanted)) {
        case .eachValue(let values) where values.count == wanted.count:
            for (index, value) in values.enumerated() where value.contains(where: \.isNewline) {
                guard let placeholder = first(index) else { continue }
                try? Output.write("The value for \(placeholder.name) in line \(placeholder.line) has more than one line. "
                                  + "Check that the file is still right.", to: .standardError)
            }
            return { values[wanted.firstIndex(of: $0.value)!] }
        case .valueFailed(let index, let error) where wanted.indices.contains(index):
            if let placeholder = first(index) {
                try? Output.write("Nothing was written, because of \(placeholder.name) in line \(placeholder.line):", to: .standardError)
            }
            throw AppConnection.fail(error)
        default:
            throw AppConnection.unexpectedAnswer()
        }
    }

    // MARK: Writing

    private func write(_ data: Data) throws {
        guard let output else {
            guard isatty(STDOUT_FILENO) == 0 else {
                return try FileHandle.standardOutput.write(contentsOf: Data(TerminalText.escaped(String(decoding: data, as: UTF8.self), keepingLines: true).utf8))
            }
            return try FileHandle.standardOutput.write(contentsOf: data)
        }
        // Beside the output, and moved there once it is whole: if anything fails, the old file is untouched.
        let whole = "\(output).\(UUID().uuidString)"
        let descriptor = open(whole, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Self.failed(output) }
        defer { unlink(whole) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.synchronize()
            try file.close()
        } catch {
            throw AppConnection.fail("\(output) cannot be written: \(error.localizedDescription)", code: 1)
        }
        // Not replacing it is left to the system, so that a file that came meanwhile is safe too.
        guard renamex_np(whole, output, force ? 0 : UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? Self.alreadyThere(output) : Self.failed(output)
        }
    }

    private static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    private static func isSameFile(_ a: String, _ b: String) -> Bool {
        var first = stat(), second = stat()
        return stat(a, &first) == 0 && stat(b, &second) == 0 && first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    private static func alreadyThere(_ path: String) -> ExitCode {
        AppConnection.fail("\(path) is already there. To replace it: --force. Nothing was written.", code: 1)
    }

    private static func failed(_ path: String) -> ExitCode {
        let reason = errno
        return AppConnection.fail("\(path) cannot be written: \(String(cString: strerror(reason))).", code: 1)
    }
}
