import Foundation

/// How a note is laid out from the signs in it: a small part of Markdown. Notes are typed as plain text, and older ones
/// were written before this, so a sign counts only where it can hardly be part of a password or a key. Everything else
/// stays as typed, line breaks too.
struct NoteFormat: Equatable {
    enum Block: Equatable {
        /// `level` is 1 to 6.
        case heading(level: Int, [Run])
        case text([Line])
        case quote([Line])
        case code(String)
    }

    struct Line: Equatable {
        var marker: Marker?
        var runs: [Run] = []
    }

    struct Marker: Equatable {
        enum Kind: Equatable {
            case bullet
            /// As typed: "3." or "3)".
            case number(String)
            case tick(Bool)
        }

        var kind: Kind
        /// How far in it is, from 0.
        var level: Int
    }

    struct Run: Equatable {
        var text: String
        var style: Style = []
        var link: URL?
    }

    struct Style: OptionSet {
        let rawValue: Int
        static let bold = Style(rawValue: 1), italic = Style(rawValue: 2), code = Style(rawValue: 4)
    }

    private(set) var blocks: [Block] = []
    /// Whether the note looks the same without any of this.
    private(set) var isPlain = true

    init(_ note: String) {
        let lines = note.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let fences = lines.indices.filter { lines[$0].hasPrefix("```") }
        var nextFence = 0
        var index = 0
        while index < lines.count {
            let line = lines[index]
            while nextFence < fences.count, fences[nextFence] < index { nextFence += 1 }
            if nextFence + 1 < fences.count, fences[nextFence] == index, !line.dropFirst(3).contains("`") {
                let end = fences[nextFence + 1]
                if lines[end].dropFirst(3).allSatisfy(\.isWhitespace), end > index + 1 {
                    add(.code(lines[(index + 1)..<end].joined(separator: "\n")))
                    index = end + 1
                    continue
                }
            }
            index += 1
            if let (level, words) = Self.heading(line) {
                add(.heading(level: level, Self.runs(words)))
            } else if line.hasPrefix("> ") || line == ">" {
                isPlain = false
                let quoted = Self.line(line.dropFirst(2))
                if case .quote(let before)? = blocks.last {
                    blocks[blocks.count - 1] = .quote(before + [quoted])
                } else {
                    add(.quote([quoted]))
                }
            } else {
                let line = Self.line(line)
                if line.marker != nil || line.runs.contains(where: { !$0.style.isEmpty || $0.link != nil }) { isPlain = false }
                text.append(line)
            }
        }
        endText()
        text = []
    }

    /// The lines of the text block that is being read.
    private var text: [Line] = []

    private mutating func add(_ block: Block) {
        isPlain = false
        endText()
        blocks.append(block)
    }

    /// The space around the other blocks takes the place of empty lines there.
    private mutating func endText() {
        var lines = text[...]
        if !blocks.isEmpty { lines = lines.drop { $0 == Line() } }
        // At the end of the note too: nothing stands below.
        while lines.count > 1 || !blocks.isEmpty, lines.last == Line() { lines.removeLast() }
        if !lines.isEmpty { blocks.append(.text(Array(lines))) }
        text = []
    }

    // MARK: Lines

    /// "# Words". Not "#1", and not a line of signs.
    private static func heading(_ line: Substring) -> (level: Int, words: Substring)? {
        let level = line.prefix { $0 == "#" }.count
        guard (1...6).contains(level) else { return nil }
        let rest = line.dropFirst(level)
        guard rest.first == " " else { return nil }
        let words = rest.drop(while: \.isWhitespace)
        guard let first = words.first, first != "#" else { return nil }
        return (level, words)
    }

    private static func line(_ line: Substring) -> Line {
        let space = line.prefix { $0 == " " || $0 == "\t" }
        let rest = line[space.endIndex...]
        let level = min(space.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } / 2, 6)
        if rest.hasPrefix("- ") || rest.hasPrefix("* ") {
            var words = rest.dropFirst(2)
            var kind = Marker.Kind.bullet
            for (sign, isDone) in [("[ ] ", false), ("[x] ", true), ("[X] ", true)] where words.hasPrefix(sign) {
                kind = .tick(isDone)
                words = words.dropFirst(4)
            }
            // "- - -" is a line someone drew.
            if let first = words.first, first != "-", first != "*" || words.dropFirst().first != " ", !first.isWhitespace {
                return Line(marker: Marker(kind: kind, level: level), runs: runs(words))
            }
        }
        let digits = rest.prefix(4).prefix { ("0"..."9").contains($0) }
        let after = rest[digits.endIndex...]
        if (1...3).contains(digits.count), let sign = after.first, sign == "." || sign == ")",
           after.dropFirst().first == " ", let first = after.dropFirst(2).first, !first.isWhitespace {
            return Line(marker: Marker(kind: .number(digits + String(sign)), level: level), runs: runs(after.dropFirst(2)))
        }
        return Line(runs: runs(line))
    }

    // MARK: Words

    /// Longer ones are not looked for, so that no text takes long to read.
    private static let longest = 500

    private static func runs(_ text: Substring, style: Style = []) -> [Run] {
        let signs = Array(text.unicodeScalars)
        var runs: [Run] = []
        var plain = 0, index = 0
        /// The next "]", or the end. Found once, and not again for every "[" before it.
        var bracket = -1
        func words(_ range: Range<Int>) -> String {
            var words = String.UnicodeScalarView()
            words.append(contentsOf: signs[range])
            return String(words)
        }
        func add(_ new: [Run], over range: Range<Int>) {
            if plain < range.lowerBound { runs.append(Run(text: words(plain..<range.lowerBound), style: style)) }
            runs += new
            (plain, index) = (range.upperBound, range.upperBound)
        }
        while index < signs.count {
            let sign = signs[index]
            guard "*_`[hmHM".unicodeScalars.contains(sign), index == 0 || opens(after: signs[index - 1]) else {
                index += 1
                continue
            }
            switch sign {
            case "*", "_":
                let count = index + 1 < signs.count && signs[index + 1] == sign ? 2 : 1
                // "__init__" is a name.
                guard sign == "*" || count == 1,
                      let end = end(of: sign, count: count, in: signs, from: index + count) else { break }
                let inner = words((index + count)..<end)
                guard isProse(inner) else { break }
                add(Self.runs(inner[...], style: style.union(count == 2 ? .bold : .italic)), over: index..<(end + count))
                continue
            case "`":
                guard let end = end(of: sign, count: 1, in: signs, from: index + 1) else { break }
                add([Run(text: words((index + 1)..<end), style: style.union(.code))], over: index..<(end + 1))
                continue
            case "[":
                if bracket < index { bracket = signs[index...].firstIndex(of: "]") ?? signs.count }
                guard let (label, address, end) = link(in: signs, at: index, middle: bracket), let url = safe(words(address)),
                      !signs[label].contains(where: turnsText) else { break }
                add(linked(words(label), to: url, style: style), over: index..<end)
                continue
            default:
                let end = addressEnd(in: signs, from: index)
                guard let end, let url = safe(words(index..<end)) else { break }
                add(linked(words(index..<end), to: url, style: style), over: index..<end)
                continue
            }
            // All the signs of "**" at once: its second one is not the start of anything.
            repeat { index += 1 } while index < signs.count && signs[index] == sign && (sign == "*" || sign == "_")
        }
        if plain < signs.count { runs.append(Run(text: words(plain..<signs.count), style: style)) }
        return runs
    }

    private static func isSpace(_ sign: Unicode.Scalar) -> Bool {
        // Looking up the properties takes much longer.
        sign.isASCII ? sign == " " || (0x09...0x0D).contains(sign.value) : sign.properties.isWhitespace
    }

    /// A sign inside a word or a password starts nothing.
    private static func opens(after sign: Unicode.Scalar) -> Bool {
        isSpace(sign) || "([{<\"'“‘«—–:,;*_".unicodeScalars.contains(sign)
    }

    private static func closes(before sign: Unicode.Scalar) -> Bool {
        isSpace(sign) || ")]}>\"'”’».,:;!?…—–*_".unicodeScalars.contains(sign)
    }

    /// Where the signs are that end what began before `start`.
    private static func end(of sign: Unicode.Scalar, count: Int, in signs: [Unicode.Scalar], from start: Int) -> Int? {
        guard start < signs.count, signs[start] != sign, !isSpace(signs[start]) else { return nil }
        var index = start + 1
        let limit = min(signs.count, start + longest)
        while index < limit {
            guard signs[index] == sign else { index += 1; continue }
            var after = index
            while after < signs.count, signs[after] == sign { after += 1 }
            if after - index == count, !isSpace(signs[index - 1]), after == signs.count || closes(before: signs[after]) {
                return index
            }
            index = after
        }
        return nil
    }

    /// One word between the signs must be a word of a language: "*Xk9!*" is rather a password.
    private static func isProse(_ words: String) -> Bool {
        if words.contains(where: \.isWhitespace) { return true }
        var word = words[...]
        while let last = word.last, ".,:;!?".contains(last) { word.removeLast() }
        return !word.isEmpty && word.allSatisfy { $0.isLetter || $0 == "-" || $0 == "'" || $0 == "’" }
    }

    // MARK: Links

    /// `[words](address)` at `start` with the "]" at `middle`, and where it ends.
    private static func link(in signs: [Unicode.Scalar], at start: Int, middle: Int) -> (Range<Int>, Range<Int>, Int)? {
        let limit = min(signs.count, start + longest * 4)
        guard middle > start + 1, middle + 1 < limit, signs[middle + 1] == "(" else { return nil }
        var index = middle + 2, depth = 1
        while index < limit, !isSpace(signs[index]) {
            if signs[index] == "(" { depth += 1 }
            if signs[index] == ")" { depth -= 1 }
            if depth == 0 { return ((start + 1)..<middle, (middle + 2)..<index, index + 1) }
            index += 1
        }
        return nil
    }

    /// Signs that write text backwards: the address behind the words could be made to read like another.
    private static func turnsText(_ sign: Unicode.Scalar) -> Bool {
        switch sign.value {
        case 0x200E, 0x200F, 0x061C, 0x202A...0x202E, 0x2066...0x2069: true
        default: false
        }
    }

    /// Where an address that stands in the text by itself ends; nil if there is none.
    private static func addressEnd(in signs: [Unicode.Scalar], from start: Int) -> Int? {
        let schemes = ["https://", "http://", "mailto:"]
        guard schemes.contains(where: { scheme in
            signs[start...].prefix(scheme.utf8.count).elementsEqual(scheme.unicodeScalars) { $0.properties.lowercaseMapping == String($1) }
        }) else { return nil }
        var end = start, open = 0
        while end < signs.count, !isSpace(signs[end]), !"<>\"“”«»".unicodeScalars.contains(signs[end]) {
            if signs[end] == "(" { open += 1 }
            if signs[end] == ")" {
                // It belongs to the sentence.
                guard open > 0 else { break }
                open -= 1
            }
            end += 1
        }
        while end > start, ".,:;!?'’*_…".unicodeScalars.contains(signs[end - 1]) { end -= 1 }
        return end
    }

    /// The address if it may be opened from a note. One with a user name is left as text: that name can read like
    /// another website.
    static func safe(_ address: String) -> URL? {
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased() else { return nil }
        switch scheme {
        case "https", "http":
            return url.host()?.isEmpty == false && url.user() == nil && url.password() == nil ? url : nil
        case "mailto":
            return address.contains("@") ? url : nil
        default:
            return nil
        }
    }

    /// The words, and the address behind them unless they are that address.
    private static func linked(_ words: String, to url: URL, style: Style) -> [Run] {
        let address = url.absoluteString
        var runs = [Run(text: words, style: style, link: url)]
        let isShown = words == address || safe(words).map { $0 == url && words.contains(url.host() ?? address) } == true
        if !isShown { runs.append(Run(text: " (\(address))", style: style)) }
        return runs
    }
}
