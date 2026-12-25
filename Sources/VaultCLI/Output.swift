import Foundation
import VaultCore

/// Writing what may hold text from a login. A terminal is shown control and text-direction characters as escapes;
/// a pipe or a file gets the exact bytes. Each stream is looked at on its own.
enum Output {
    /// One line. `fields` are set apart by tabs, which are ours and are not escaped.
    static func write(_ fields: [String], to stream: FileHandle = .standardOutput) {
        let terminal = isatty(stream.fileDescriptor) == 1
        let fields = terminal ? fields.map(TerminalText.escaped) : fields
        stream.write(Data((fields.joined(separator: "\t") + "\n").utf8))
    }

    static func write(_ line: String, to stream: FileHandle = .standardOutput) {
        write([line], to: stream)
    }

    static func json(_ value: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var json = String(decoding: try encoder.encode(value), as: UTF8.self)
        if isatty(STDOUT_FILENO) == 1 { json = TerminalText.escapedJSON(json) }
        FileHandle.standardOutput.write(Data((json + "\n").utf8))
    }
}
