import Foundation

/// Tells whether a website's name only looks like the name of a saved one, as that of a page that wants to steal a
/// password does. This is for a warning: `URLMatcher` alone decides what is filled where.
struct LookalikeSites {
    private let saved: [Name]
    /// Sites that only end a warning.
    private let quiet: [Name]

    /// No site of `known` is named in a warning, and there is none about it.
    init(addresses: some Sequence<String>, known: some Sequence<String> = []) {
        var domains = Set<String>()
        saved = addresses.compactMap(Name.init).filter { domains.insert($0.domain).inserted }
        quiet = known.compactMap(Name.init).filter { domains.insert($0.domain).inserted }
    }

    /// The saved domain that the site at `address` looks like, and is not. Nil also where a login is saved for that
    /// domain, whatever the scheme and port, and for the same name in another country: google.de is no lookalike of
    /// google.com.
    func original(of address: String) -> String? {
        guard let page = Name(address) else { return nil }
        let isKnown = { (name: Name) in name.domain == page.domain || name.label == page.label }
        guard !saved.contains(where: isKnown), !quiet.contains(where: isKnown) else { return nil }
        let found = saved.first { page.hasShape(of: $0) } ?? saved.first { page.contains($0) }
            ?? saved.first { page.isOneLetter(from: $0) }
        return found?.domain
    }

    private struct Name {
        /// What somebody registered: "example.co.uk" of "www.example.co.uk", "shop.github.io" of "www.shop.github.io".
        let domain: String
        /// The first part of it, in the letters a person sees.
        let label: String
        /// `label` with every letter that is easily taken for another one as that other one.
        let shape: [Character]
        /// The same of all that stands before the ending of the address, its parts between dots.
        let wholeShape: String
        /// The same of each of these parts that has a hyphen.
        let hyphenated: [String]
        /// The same of `domain`.
        let domainShape: String

        init?(_ address: String) {
            guard let host = URLMatcher.site(address)?.host, !host.contains(":") else { return nil }
            let parts = host.split(separator: ".").map(String.init)
            // "localhost", and the number of a computer in place of a name.
            guard parts.count > 1, let last = parts.last, !last.allSatisfy(\.isNumber) else { return nil }
            let isShared = parts.count > 2 && (Self.sharedEndings.contains(parts.suffix(2).joined(separator: "."))
                || last.count == 2 && URLMatcher.secondLevelNames.contains(parts[parts.count - 2][...]))
            let ending = isShared ? 2 : 1
            domain = parts.suffix(ending + 1).joined(separator: ".")
            label = Self.readable(parts[parts.count - ending - 1])
            shape = Array(Self.shape(label))
            wholeShape = Self.parted(parts.dropLast(ending))
            hyphenated = parts.dropLast(ending).filter { $0.contains("-") }.map { Self.parted([$0]) }
            domainShape = Self.parted(parts.suffix(ending + 1)[...])
        }

        /// paypa1.com, and the same name in the letters of another script.
        func hasShape(of other: Name) -> Bool { other.shape.count >= 4 && shape == other.shape }

        /// paypal.com.login.example and paypal-login.example. A name that is only one part in front, as in
        /// northwind.slack.com, is what many services give their customers.
        func contains(_ other: Name) -> Bool {
            guard other.shape.count >= 5 else { return false }
            if wholeShape.contains(other.domainShape) { return true }
            let name = Self.parted([other.label])
            return hyphenated.contains { $0.contains(name) }
        }

        /// One letter is another one, too many, missing or has changed places with the next.
        func isOneLetter(from other: Name) -> Bool {
            // Shorter ones are too often one letter from the name of somebody else.
            guard other.shape.count >= 5, shape.count >= 5, abs(shape.count - other.shape.count) <= 1,
                  !isOnlyAnotherNumber(than: other) else { return false }
            var a = shape[...], b = other.shape[...]
            while let first = a.first, first == b.first { a.removeFirst(); b.removeFirst() }
            while let last = a.last, last == b.last { a.removeLast(); b.removeLast() }
            if a.count <= 1 && b.count <= 1 { return true }
            return a.count == 2 && b.count == 2 && a.first == b.last && a.last == b.first
        }

        /// channel4.example and channel5.example are each a name of their own.
        private func isOnlyAnotherNumber(than other: Name) -> Bool {
            let (a, b) = (label.filter { !$0.isNumber }, other.label.filter { !$0.isNumber })
            return a == b && a.count < label.count && b.count < other.label.count
        }

        private static func parted(_ parts: some Sequence<String>) -> String {
            let words = parts.map { shape(readable($0)).replacing("-", with: ".") }
            return ".\(words.joined(separator: "."))."
        }

        private static func readable(_ part: String) -> String {
            guard part.hasPrefix("xn--") else { return part }
            return Punycode.decoded(part.dropFirst(4))?.lowercased() ?? part
        }

        private static func shape(_ text: String) -> String {
            // Most names have only these letters, and there can be thousands of them.
            let isPlain = text.utf8.allSatisfy { $0 < 128 }
            let folded = isPlain ? text : text.folding(options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive], locale: nil)
            var shape = String(folded.map { same[$0] ?? $0 })
            if shape.contains("rn") { shape = shape.replacing("rn", with: "m") }
            if shape.contains("vv") { shape = shape.replacing("vv", with: "w") }
            return shape
        }

        /// Endings under which each name has an owner of its own, besides those like "co.uk": what hosts give to everybody,
        /// and some of countries. There are thousands. One that is missing here counts as one owner.
        private static let sharedEndings: Set<String> = [
            "amplifyapp.com", "appspot.com", "azurewebsites.net", "blogspot.com", "cloudfront.net", "duckdns.org",
            "firebaseapp.com", "fly.dev", "framer.app", "framer.website", "github.io", "gitlab.io", "glitch.me", "herokuapp.com",
            "lovable.app", "myshopify.com", "netlify.app", "ngrok-free.app", "ngrok.app", "ngrok.io", "onrender.com", "pages.dev",
            "r2.dev", "replit.app", "surge.sh", "trycloudflare.com", "vercel.app", "web.app", "webflow.io", "weebly.com",
            "wixsite.com", "wordpress.com", "workers.dev",
            "go.id", "my.id", "or.id", "sch.id", "web.id", "firm.in", "gen.in", "ind.in", "ad.jp", "ed.jp", "go.jp", "gr.jp",
            "lg.jp", "ne.jp", "or.jp", "go.ke", "ne.ke", "or.ke", "go.kr", "ne.kr", "or.kr", "pe.kr", "re.kr", "gob.ar", "gob.cl",
            "gob.es", "gob.mx", "gob.pe", "nom.es", "gouv.fr", "govt.nz", "school.nz", "go.th", "in.th", "or.th", "bel.tr", "gen.tr",
            "web.tr", "idv.tw", "ltd.uk", "me.uk", "nhs.uk", "plc.uk", "sch.uk", "id.vn", "info.vn", "name.vn", "pro.vn", "web.za",
        ]

        /// Digits, and Cyrillic, Greek and other letters that look like one of a to z.
        private static let same: [Character: Character] = [
            "0": "o", "1": "l",
            "а": "a", "с": "c", "ԁ": "d", "е": "e", "һ": "h", "і": "i", "ј": "j", "к": "k", "ӏ": "l", "м": "m", "о": "o",
            "р": "p", "ԛ": "q", "г": "r", "ѕ": "s", "т": "t", "ѵ": "v", "ԝ": "w", "х": "x", "у": "y", "ү": "y",
            "α": "a", "ε": "e", "ι": "i", "κ": "k", "η": "n", "ν": "v", "ο": "o", "ρ": "p", "τ": "t", "υ": "u", "χ": "x", "γ": "y",
            "ı": "i", "ɑ": "a", "ɡ": "g", "ł": "l", "ø": "o", "đ": "d",
        ]
    }
}

/// The spelling of other letters in an address, as RFC 3492 has it. Without "xn--".
enum Punycode {
    static func decoded(_ text: Substring) -> String? {
        let parts = text.lastIndex(of: "-").map { (text[..<$0], text[text.index(after: $0)...]) } ?? ("", text)
        var output = Array(parts.0.unicodeScalars)
        var code = 128, index = 0, bias = 72, isFirst = true
        var rest = parts.1.unicodeScalars[...]
        // A part of an address has at most 63 characters, so no number below gets near its limit.
        guard text.utf8.count <= 63, !rest.isEmpty else { return nil }
        while !rest.isEmpty {
            let before = index
            var weight = 1, k = 36
            while true {
                guard let digit = rest.popFirst().flatMap(value) else { return nil }
                let (step, tooMuch) = digit.multipliedReportingOverflow(by: weight)
                guard !tooMuch, step < 1 << 40 else { return nil }
                index += step
                let threshold = min(max(k - bias, 1), 26)
                if digit < threshold { break }
                weight *= 36 - threshold
                guard weight < 1 << 40 else { return nil }
                k += 36
            }
            let count = output.count + 1
            bias = adapted(index - before, count: count, isFirst: isFirst)
            isFirst = false
            code += index / count
            index %= count
            guard code <= 0x10FFFF, let scalar = Unicode.Scalar(UInt32(code)) else { return nil }
            output.insert(scalar, at: index)
            index += 1
        }
        var result = String.UnicodeScalarView()
        result.append(contentsOf: output)
        return String(result)
    }

    private static func value(_ scalar: Unicode.Scalar) -> Int? {
        switch scalar {
        case "a"..."z": Int(scalar.value) - 97
        case "A"..."Z": Int(scalar.value) - 65
        case "0"..."9": Int(scalar.value) - 48 + 26
        default: nil
        }
    }

    private static func adapted(_ delta: Int, count: Int, isFirst: Bool) -> Int {
        var delta = isFirst ? delta / 700 : delta / 2
        delta += delta / count
        var k = 0
        while delta > 455 {
            delta /= 35
            k += 36
        }
        return k + 36 * delta / (delta + 38)
    }
}

extension UnlockedVault {
    /// The domain of a login in use that the site at `url` only looks like. Nil where an item is saved for that site, also
    /// one in the archive.
    public func savedSite(lookingLike url: String) -> String? {
        LookalikeSites(addresses: credentials.lazy.flatMap(\.urls.value), known: items.lazy.flatMap(\.urls.value)).original(of: url)
    }
}
