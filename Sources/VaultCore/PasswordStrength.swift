import Foundation

/// How hard a password is to guess. The strength meter and Password Check both ask here, so that they always agree.
public struct PasswordStrength: Equatable, Sendable {
    public enum Level: Sendable {
        case weak, fair, good, strong
    }

    /// What someone who wants in would try first, whatever the estimate says.
    public enum Guess: Sendable {
        /// A common password with digits, symbols, capitals or swapped letters added.
        case commonPassword
        /// The login's own username or the name of its site, with the same additions.
        case ownName
    }

    /// A rough brute-force estimate: length times the bits of the character classes used.
    public let bits: Double
    public let guess: Guess?

    public var level: Level {
        guard guess == nil else { return .weak }
        return switch bits {
        case ..<40: .weak
        case ..<60: .fair
        case ..<80: .good
        default: .strong
        }
    }

    /// The name of the site is in `title` and in the hosts of `urls`.
    public init(_ password: String, username: String = "", title: String = "", urls: [String] = []) {
        bits = Self.estimate(password)
        guess = Self.guess(password, names: { Self.names(username: username, title: title, urls: urls) })
    }

    public init(_ login: Credential) {
        self.init(login.password.value, username: login.username.value, title: login.title.value, urls: login.urls.value)
    }

    public init(_ draft: CredentialDraft) {
        self.init(draft.password, username: draft.username, title: draft.title, urls: draft.urls)
    }

    private static func estimate(_ password: String) -> Double {
        var hasLower = false, hasUpper = false, hasDigit = false, hasSymbol = false, hasOther = false
        for scalar in password.unicodeScalars {
            switch scalar {
            case "a"..."z": hasLower = true
            case "A"..."Z": hasUpper = true
            case "0"..."9": hasDigit = true
            default: if scalar.isASCII { hasSymbol = true } else { hasOther = true }
            }
        }
        let pool = (hasLower ? 26 : 0) + (hasUpper ? 26 : 0) + (hasDigit ? 10 : 0) + (hasSymbol ? 33 : 0)
            + (hasOther ? 100 : 0)
        guard pool > 0 else { return 0 }
        // Repeating one character adds nothing; count distinct characters toward length past the first few.
        return Double(min(password.count, Set(password).count * 3)) * log2(Double(pool))
    }

    // MARK: Guesses

    /// Far longer than any entry of the list with something added. Limits the work for a huge imported value.
    private static let longestGuess = 256
    private static let longestName = 64

    private static let common: (words: Set<String>, longest: Int) = {
        let words = CommonPasswordsList.text.split(separator: "\n").map { Plain(String($0)).text }.filter { $0.count > 2 }
        return (Set(words), words.map(\.count).max() ?? 0)
    }()

    private static func guess(_ password: String, names: () -> Set<String>) -> Guess? {
        guard password.utf8.count <= longestGuess else { return nil }
        let plain = Plain(password), names = names()
        let guess = guess(password, as: plain, names: names)
        guard guess != .ownName, plain.hasSymbolsAsLetters else { return guess }
        return self.guess(password, as: Plain(password, symbolsAsLetters: false), names: names) ?? guess
    }

    private static func guess(_ password: String, as plain: Plain, names: Set<String>) -> Guess? {
        let count = plain.characters.count
        guard count > 1 else { return nil }
        let longest = max(common.longest, names.map(\.count).max() ?? 0)
        if plain.letters == nil, let guess = guessNumber(password, names: names) { return guess }
        // What was added stands at the ends, and never holds a letter. Symbols alone have to be half a common password.
        let (first, last, shortest) = if let letters = plain.letters {
            (letters.lowerBound, letters.upperBound, 1)
        } else {
            (count - 1, 1, (password.unicodeScalars.count + 1) / 2)
        }
        var guess: Guess?
        for start in 0...first {
            let low = max(last, start + shortest), high = min(count, start + longest)
            guard low <= high else { continue }
            for end in low...high {
                let text = String(String.UnicodeScalarView(plain.characters[start..<end]))
                // Says more than that the name is also a common password.
                if names.contains(text) { return .ownName }
                if common.words.contains(text) { guess = .commonPassword }
            }
        }
        return guess
    }

    /// For a password of digits and symbols. Symbols that were added change nothing. Any long number has some common one in
    /// it, so that one needs at least half of the digits, side by side, and not only three of them.
    private static func guessNumber(_ password: String, names: Set<String>) -> Guess? {
        let runs = password.unicodeScalars.split { !("0"..."9").contains($0) }.map { Plain(String($0)).characters }
        let digits = runs.flatMap(\.self), half = (digits.count + 1) / 2
        guard !digits.isEmpty else { return nil }
        func has(_ run: [Unicode.Scalar], atLeast shortest: Int, in words: Set<String>, longest: Int) -> Bool {
            run.indices.contains { start in
                let lengths = shortest...max(shortest, min(longest, run.count - start))
                return start + shortest <= run.count
                    && lengths.contains { words.contains(String(String.UnicodeScalarView(run[start..<(start + $0)]))) }
            }
        }
        // A phone number can be written with spaces.
        if has(digits, atLeast: half, in: names, longest: names.map(\.count).max() ?? 0) { return .ownName }
        let shortest = max(half, min(4, digits.count))
        return runs.contains { has($0, atLeast: shortest, in: common.words, longest: common.longest) } ? .commonPassword : nil
    }

    /// What stands before the country in the address of a site, where anybody can have a name under it. Wider than the
    /// list of `URLMatcher`, which decides where a password may be filled: here a mistake only costs a hint.
    private static let registries: Set<Substring> = URLMatcher.secondLevelNames.union([
        "ad", "asso", "ed", "gen", "go", "gob", "gouv", "govt", "gr", "gv", "ind", "lg", "ltd", "mil", "ne", "nhs", "nom",
        "or", "pe", "plc", "re", "sch", "school", "web",
    ])

    private static func names(username: String, title: String, urls: [String]) -> Set<String> {
        var names = [username, title]
        if let at = username.lastIndex(of: "@") { names.append(String(username[..<at])) }
        for host in urls.compactMap({ URLMatcher.site($0)?.host }) {
            names.append(host)
            let labels = host.split(separator: ".")
            guard labels.count > 1, Int(labels[labels.count - 1]) == nil else { continue }
            let isCountrySite = labels.count > 2 && labels[labels.count - 1].count == 2
                && registries.contains(labels[labels.count - 2])
            let site = labels.suffix(isCountrySite ? 3 : 2)
            names.append(String(site[site.startIndex]))
            names.append(site.joined(separator: "."))
            // "web.de" is a site, "web.id" is not.
            if isCountrySite, labels[labels.count - 2].count > 2 {
                names += [String(labels[labels.count - 2]), labels.suffix(2).joined(separator: ".")]
            }
        }
        var result: Set<String> = []
        for name in names where name.utf8.count <= longestName {
            for plain in [Plain(name), Plain(name, symbolsAsLetters: false)] {
                result.insert(plain.text)
                // "mai88" is also "mai".
                if let letters = plain.letters {
                    result.insert(String(String.UnicodeScalarView(plain.characters[letters])))
                }
            }
        }
        return result.filter { $0.count > 1 }
    }
}

/// A text without what people change to make a password of it: capitals, accents, letters swapped for a digit or symbol
/// that looks like them, and every other symbol.
private struct Plain {
    private(set) var characters: [Unicode.Scalar] = []
    /// From the first to the last character that is a letter in the original. Nil if there is none.
    private(set) var letters: Range<Int>?
    /// A symbol was read as the letter it looks like. It can also be only an addition, as in "pass!word".
    private(set) var hasSymbolsAsLetters = false

    init(_ original: String, symbolsAsLetters: Bool = true) {
        let isASCII = original.utf8.allSatisfy { $0 < 0x80 }
        let text = isASCII ? original : original.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
        characters.reserveCapacity(text.utf8.count)
        for scalar in text.lowercased().unicodeScalars {
            let isLetter = scalar.properties.isAlphabetic
            if "!|@$+".unicodeScalars.contains(scalar) {
                guard symbolsAsLetters else { continue }
                hasSymbolsAsLetters = true
            }
            guard let plain = Self.plain(scalar, isLetter: isLetter) else { continue }
            if isLetter { letters = (letters?.lowerBound ?? characters.count)..<(characters.count + 1) }
            characters.append(plain)
        }
    }

    var text: String { String(String.UnicodeScalarView(characters)) }

    /// A "1" can stand for "i" and for "l", so these two are one here.
    private static func plain(_ scalar: Unicode.Scalar, isLetter: Bool) -> Unicode.Scalar? {
        switch scalar {
        case "l", "1", "!", "|": "i"
        case "0": "o"
        case "3": "e"
        case "4", "@": "a"
        case "5", "$": "s"
        case "7", "+": "t"
        case "8": "b"
        case "9": "g"
        // No accent to Unicode.
        case "đ": "d"
        case "2", "6": scalar
        default: isLetter ? scalar : nil
        }
    }
}
