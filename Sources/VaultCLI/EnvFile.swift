import Foundation

/// The variables of an `.env` file, in the forms that programs agree on: `export`, quotes, comments, and values over
/// several lines in quotes.
struct EnvFile {
    /// Its number alone: the line can be a secret.
    struct Malformed: Error {
        var line: Int
    }

    /// In the order of the file. Of a name that is set twice the last value counts, as for the programs that read it.
    private(set) var variables: [(name: String, value: String)] = []

    init(_ data: Data) throws(Malformed) {
        var reader = Reader(data)
        while let (name, value) = try reader.next() {
            if let index = variables.firstIndex(where: { $0.name == name }) { variables[index].value = value } else {
                variables.append((name, value))
            }
        }
    }

    private struct Reader {
        private let bytes: [UInt8]
        private var position = 0
        private var line = 1

        init(_ data: Data) {
            bytes = Array(data)
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { position = 3 }
        }

        mutating func next() throws(Malformed) -> (name: String, value: String)? {
            while let byte = current {
                if byte == UInt8(ascii: "\n") { advance() } else if byte == UInt8(ascii: "#") { skipLine() } else if isSpace(byte) { position += 1 } else {
                    return try variable()
                }
            }
            return nil
        }

        private mutating func variable() throws(Malformed) -> (name: String, value: String) {
            let start = line
            var name = word()
            if name == "export", let byte = current, isSpace(byte) {
                skipSpaces()
                name = word()
            }
            skipSpaces()
            guard let first = name.utf8.first, !(UInt8(ascii: "0")...UInt8(ascii: "9")).contains(first), current == UInt8(ascii: "=")
            else { throw Malformed(line: start) }
            position += 1
            skipSpaces()
            let value: [UInt8]
            if let quote = current, "\"'`".utf8.contains(quote) {
                position += 1
                guard let text = quoted(by: quote) else { throw Malformed(line: start) }
                value = text
                skipSpaces()
                if current == UInt8(ascii: "#") { skipLine() }
                guard current == nil || current == UInt8(ascii: "\n") else { throw Malformed(line: start) }
            } else {
                value = unquoted()
            }
            guard !value.contains(0), let text = String(bytes: value, encoding: .utf8) else { throw Malformed(line: start) }
            return (name, text)
        }

        /// To the closing quote, or nil if there is none. Only double quotes have escapes.
        private mutating func quoted(by quote: UInt8) -> [UInt8]? {
            var value: [UInt8] = []
            while let byte = current {
                advance()
                if byte == quote { return value }
                guard byte == UInt8(ascii: "\\"), quote == UInt8(ascii: "\""), let next = current else {
                    value.append(byte)
                    continue
                }
                let meant: UInt8? = switch next {
                case UInt8(ascii: "n"): UInt8(ascii: "\n")
                case UInt8(ascii: "r"): UInt8(ascii: "\r")
                case UInt8(ascii: "t"): UInt8(ascii: "\t")
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "$"): next
                default: nil
                }
                if let meant {
                    value.append(meant)
                    advance()
                } else {
                    value.append(byte)
                }
            }
            return nil
        }

        /// To the end of the line, or to a comment: a # with a space before it. Another # belongs to the value.
        private mutating func unquoted() -> [UInt8] {
            let start = position
            var end = position
            while let byte = current, byte != UInt8(ascii: "\n") {
                if byte == UInt8(ascii: "#"), isSpace(bytes[position - 1]) {
                    skipLine()
                    break
                }
                position += 1
                if !isSpace(byte) { end = position }
            }
            return Array(bytes[start..<end])
        }

        private mutating func word() -> String {
            let start = position
            while let byte = current, byte == UInt8(ascii: "_") || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                    || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20) { position += 1 }
            return String(decoding: bytes[start..<position], as: UTF8.self)
        }

        private var current: UInt8? { position < bytes.count ? bytes[position] : nil }

        private mutating func advance() {
            if bytes[position] == UInt8(ascii: "\n") { line += 1 }
            position += 1
        }

        private mutating func skipSpaces() { while let byte = current, isSpace(byte) { position += 1 } }
        private mutating func skipLine() { while let byte = current, byte != UInt8(ascii: "\n") { position += 1 } }

        /// The rest of a line ending of Windows counts as one.
        private func isSpace(_ byte: UInt8) -> Bool { byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\r") }
    }
}
