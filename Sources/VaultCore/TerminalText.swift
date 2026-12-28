import Foundation

/// Text from a login, or from another program, made safe to show. Control characters could drive a terminal or
/// start a row of their own, and text-direction characters could show a line in another order than it is written.
public enum TerminalText {
    /// `text` with each such character written out as an escape. With `keepingLines`, newlines and tabs stay.
    public static func escaped(_ text: String, keepingLines: Bool = false) -> String {
        escaped(text) {
            switch $0 {
            case "\n" where keepingLines: "\n"
            case "\t" where keepingLines: "\t"
            case "\n": "\\n"
            case "\r": "\\r"
            case "\t": "\\t"
            default: "\\u{\(String($0.value, radix: 16, uppercase: true))}"
            }
        }
    }

    /// The same for one line of JSON, without changing what it says: the encoder already escapes what is below
    /// U+0020 inside strings, and the rest is written as JSON's own escapes.
    public static func escapedJSON(_ json: String) -> String {
        escaped(json) { scalar in
            let hex = String(scalar.value, radix: 16)
            return "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
        }
    }

    private static func escaped(_ text: String, as escape: (Unicode.Scalar) -> String) -> String {
        guard text.unicodeScalars.contains(where: isUnsafe) else { return text }
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if isUnsafe(scalar) { result.append(contentsOf: escape(scalar).unicodeScalars) } else { result.append(scalar) }
        }
        return String(result)
    }

    private static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        // C0, delete and C1.
        case 0..<0x20, 0x7F..<0xA0: true
        // Marks, embeddings, overrides and isolates of text direction, and the line and paragraph separators.
        case 0x061C, 0x200E, 0x200F, 0x2028...0x202E, 0x2066...0x206F: true
        default: false
        }
    }
}
