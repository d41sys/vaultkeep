import Foundation
import Testing
@testable import VaultBrowser
@testable import VaultCore

/// Reads rules and checks passwords on its own, so that a mistake in the app's reading of them cannot hide itself.
/// The classes are those of Apple's "Password Rules" documentation.
private struct Checker {
    static let lower = Set("abcdefghijklmnopqrstuvwxyz")
    static let upper = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
    static let digit = Set("0123456789")
    static let special = Set("-~!@#$%^&*_+=`|(){}[:;\"'<>,.? ]")
    static let printable = Set((0x20...0x7E).map { Character(Unicode.Scalar(UInt8($0))) })

    var required: [Set<Character>] = []
    var allowed: Set<Character> = []
    var numbers: [String: Int] = [:]

    init(_ text: String) throws {
        // A custom class ends at the `]` that a separator or the end follows, so it may hold `]`, `;` and `,`.
        let token = try Regex(#"\[.*?\](?=\s*(?:[,;]|$))|[a-z0-9-]+|[:;,]"#)
        var name = "", values: [String] = [], expectsName = true
        for match in text.matches(of: token).map({ String(text[$0.range]) }) + [";"] {
            switch match {
            case ":": expectsName = false
            case ",": break
            case ";":
                guard !name.isEmpty else { continue }
                let set = values.reduce(into: Set<Character>()) { set, value in
                    switch value {
                    case "lower": set.formUnion(Self.lower)
                    case "upper": set.formUnion(Self.upper)
                    case "digit": set.formUnion(Self.digit)
                    case "special": set.formUnion(Self.special)
                    case "ascii-printable", "unicode": set.formUnion(Self.printable)
                    default: if value.hasPrefix("[") { set.formUnion(value.dropFirst().dropLast()) }
                    }
                }
                switch name {
                case "required": required.append(set)
                case "allowed": allowed.formUnion(set)
                case "minlength", "maxlength", "max-consecutive": numbers[name] = try #require(Int(values.first ?? "") as Int?)
                default: Issue.record("unknown property \(name) in \(text)")
                }
                (name, values, expectsName) = ("", [], true)
            default:
                if expectsName { name = match } else { values.append(match) }
            }
        }
    }

    /// What is wrong with `password` as the site's answer to "give me 20 characters", or nil.
    func objection(to password: String) -> String? {
        let longest = min(numbers["maxlength"] ?? 128, 128), shortest = numbers["minlength"] ?? 1
        if password.count != max(min(20, longest), shortest) { return "has \(password.count) characters" }
        // A site that names no characters gets one of each usual kind. A kind named twice is wanted twice.
        var kinds = required, pool = required.reduce(allowed) { $0.union($1) }
        if pool.isEmpty {
            pool = Self.printable
            kinds = [Self.lower, Self.upper, Self.digit, Self.special]
        }
        for (kind, times) in Dictionary(kinds.map { ($0, 1) }, uniquingKeysWith: +)
        where password.filter(kind.contains).count < times {
            return "has fewer than \(times) of a required kind"
        }
        if !password.allSatisfy(pool.contains) || password.contains(" ") { return "has a character the site refuses" }
        if let most = numbers["max-consecutive"] {
            var run = 0, last: Character?
            for character in password {
                run = character == last ? run + 1 : 1
                last = character
                if run > most { return "repeats \(character) too often" }
            }
        }
        return nil
    }
}

@MainActor
@Suite struct SiteRulesTests {
    private func generate(_ url: String, _ rules: BrowserPayload.PageRules? = nil,
                          in h: Harness) async throws -> BrowserResult.GeneratedPassword {
        try await h.send(.generatePassword, BrowserPayload.GeneratePassword(url: url, rules: rules),
                         as: BrowserResult.GeneratedPassword.self)
    }

    @Test func everyListedSiteGetsAPasswordThatMeetsItsRules() async throws {
        let list = try #require(try JSONSerialization.jsonObject(with: Data(PasswordRulesList.json.utf8))
            as? [String: [String: Any]])
        #expect(list.count >= 478)
        let h = try Harness()
        var rng = SystemRandomNumberGenerator()
        for (domain, entry) in list {
            let checker = try Checker(try #require(entry["password-rules"] as? String))
            let sent = try #require(try await generate("https://\(domain)/signup", in: h).password, "\(domain)")
            // One password can meet the rules by luck.
            let listed = try #require(PasswordRules.listed(for: "https://\(domain)/"), "\(domain)")
            let options = listed.listedOptions(preferredLength: 20, page: PasswordRules()).options
            let more = try (0..<20).map { _ in try PasswordGenerator.password(options, using: &rng) }
            for password in [sent] + more {
                if let wrong = checker.objection(to: password) {
                    Issue.record("\(domain): \(password) \(wrong)")
                    break
                }
            }
        }
    }

    @Test func aListedDomainAndItsSubdomainsGetItsRulesAndLookAlikesDoNot() async throws {
        let h = try Harness()
        // Deutsche Bank takes exactly 5 characters.
        for url in ["https://deutsche-bank.de/pin", "https://www.Deutsche-Bank.de./pin",
                    "https://meine.deutsche-bank.de/", "http://deutsche-bank.de:8443/"] {
            let result = try await generate(url, in: h)
            #expect(result.password?.count == 5 && result.length == 5 && result.rulesIgnored == nil, "\(url)")
        }
        for url in ["https://meine-deutsche-bank.de/", "https://deutsche-bank.de.evil.example/",
                    "https://deutsche-bank.dev/", "https://d\u{0435}utsche-bank.de/", "https://bank.de/",
                    "https://deutsche-bank.de@evil.example/"] {
            #expect(try await generate(url, in: h).password?.count == 20, "\(url)")
        }
        #expect(h.provider.generated.first?.password.count == 5)
    }

    @Test func theCloserListedDomainCounts() throws {
        #expect(PasswordRules.listed(for: "https://signin.ea.com/")?.allowed
            != PasswordRules.listed(for: "https://ea.com/")?.allowed)
        #expect(PasswordRules.listed(for: "https://a.signin.ea.com/") == PasswordRules.listed(for: "https://signin.ea.com/"))
    }

    @Test func anEntryForTheExactDomainOnlyDoesNotReachSubdomains() throws {
        let list = try JSONDecoder().decode([String: ListedPasswordRules].self, from: Data(#"""
        {"example.com": {"password-rules": "maxlength: 30;"},
         "a.example.com": {"password-rules": "maxlength: 5;", "exact-domain-match-only": true}}
        """#.utf8))
        #expect(PasswordRules.listed(for: "https://a.example.com/", in: list)?.maxLength == 5)
        #expect(PasswordRules.listed(for: "https://www.a.example.com/", in: list)?.maxLength == 5)
        // The domain above still has its say.
        #expect(PasswordRules.listed(for: "https://b.a.example.com/", in: list)?.maxLength == 30)
    }

    @Test func theListWinsOverThePage() async throws {
        let h = try Harness()
        // The page asks for long letters; Deutsche Bank's entry says 5 letters and digits.
        let page = BrowserPayload.PageRules(passwordRules: "required: special;", minLength: 30, maxLength: 40)
        let bank = try await generate("https://deutsche-bank.de/", page, in: h)
        #expect(bank.password?.count == 5 && bank.password?.allSatisfy { $0.isLetter || $0.isNumber } == true)
        // Nothing of the page's was ignored as untrustworthy, so there is nothing to warn about.
        #expect(bank.length == 5 && bank.rulesIgnored == false)

        // ea.com allows up to 64; a page that wants digits only, or 4 of them, changes nothing.
        for rules in [BrowserPayload.PageRules(passwordRules: "required: digit;"), .init(maxLength: 4), .init(tooLong: true)] {
            let result = try await generate("https://ea.com/", rules, in: h)
            #expect(result.password?.count == 20 && result.password?.contains(where: \.isUppercase) == true)
            #expect(result.length == nil && result.rulesIgnored == false)
        }
    }

    @Test func whereTheListStatesNoMaximumTheFieldsStillHolds() async throws {
        let h = try Harness()
        // 1800flowers.com: minlength 6, no maximum.
        let short = try await generate("https://1800flowers.com/", .init(maxLength: 12), in: h)
        #expect(short.password?.count == 12 && short.length == 12 && short.rulesIgnored == false)
        // A page cannot go below 8 this way either, and the menu says that its maximum was not taken.
        let refused = try await generate("https://1800flowers.com/", .init(maxLength: 7), in: h)
        #expect(refused.password?.count == 20 && refused.rulesIgnored == true)
        // access.service.gov.uk: minlength 10, no maximum.
        let below = try await generate("https://access.service.gov.uk/", .init(maxLength: 9), in: h)
        #expect(below.password?.count == 20 && below.rulesIgnored == true)
        // ea.com states 64, which wins over the field.
        #expect(try await generate("https://ea.com/", .init(maxLength: 12), in: h).password?.count == 20)
    }

    @Test func whereTheListStatesNoMinimumOrLongestRunThePagesHold() async throws {
        let h = try Harness()
        // ssa.gov states characters only.
        #expect(try await generate("https://ssa.gov/", .init(minLength: 24), in: h).password?.count == 24)
        #expect(try await generate("https://ssa.gov/", .init(minLength: 1_000_000), in: h).password?.count == PasswordGenerator.maxLength)
        // twitter.com states a minimum only.
        let rules = BrowserPayload.PageRules(passwordRules: "required: digit; max-consecutive: 1;")
        for _ in 0..<20 {
            let password = Array(try #require(try await generate("https://twitter.com/", rules, in: h).password))
            #expect(zip(password, password.dropFirst()).allSatisfy { $0 != $1 })
        }
    }

    @Test func pageRulesThatAreNotTakenAreReportedOnAListedSiteToo() async throws {
        let h = try Harness()
        // microsoft.com names characters and no maximum, which the text that was too long may have held.
        #expect(try await generate("https://microsoft.com/", .init(tooLong: true), in: h).rulesIgnored == true)
        // allianz.com.br takes 4 characters: three required sets would decide most of them.
        let pin = try await generate("https://allianz.com.br/", .init(passwordRules: "required: lower; required: upper; required: digit;"), in: h)
        #expect(pin.password?.count == 4 && pin.rulesIgnored == true)
    }

    @Test func aListedSiteThatNamesNoCharactersGetsEveryUsualKind() async throws {
        let h = try Harness()
        // twitter.com states lengths only.
        for _ in 0..<50 {
            let password = try #require(try await generate("https://twitter.com/", in: h).password)
            #expect(password.contains(where: \.isLowercase) && password.contains(where: \.isUppercase))
            #expect(password.contains { $0.isNumber })
            #expect(password.contains { PasswordCharacters.special.contains($0) })
            #expect(password.allSatisfy { PasswordCharacters.asciiPrintable.contains($0) })
        }
    }

    @Test func aListedSiteThatNamesNoCharactersTakesThePagesAsFarAsAPageIsTrusted() async throws {
        let h = try Harness()
        let digits = try await generate("https://twitter.com/", .init(passwordRules: "required: digit;"), in: h)
        #expect(digits.password?.allSatisfy(\.isNumber) == true && digits.rulesIgnored == false)
        // allianz.com.br takes exactly 4 characters and names none: the length is the list's, the digits the page's.
        let pin = try await generate("https://allianz.com.br/", .init(passwordRules: "required: digit;"), in: h)
        #expect(pin.password?.count == 4 && pin.password?.allSatisfy(\.isNumber) == true && pin.rulesIgnored == false)
        for rules in [BrowserPayload.PageRules(passwordRules: "allowed: [ab];"), .init(tooLong: true)] {
            let result = try await generate("https://twitter.com/", rules, in: h)
            #expect(result.password?.contains(where: \.isUppercase) == true && result.rulesIgnored == true)
        }
        // A site that names its characters keeps them.
        let bank = try await generate("https://deutsche-bank.de/", .init(passwordRules: "required: special;"), in: h)
        #expect(bank.password?.allSatisfy { $0.isLetter || $0.isNumber } == true && bank.rulesIgnored == false)
    }

    @Test func aLongerPasswordAskedForStopsAtTheSitesMaximum() async throws {
        let result = try await generate(length: 40, "https://ea.com/")
        #expect(result.password?.count == 40)
        #expect(try await generate(length: 40, "https://deutsche-bank.de/").password?.count == 5)
    }

    /// Run on a copy of the repository with a `curl` that hands out the list and licence that are checked in.
    @Test func theUpdateScriptWritesTheBuiltInListAndItsLicenceFromOneCommit() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = "scripts/update-password-rules.sh"
        let generated = ["Sources/VaultCore/PasswordRulesList.swift", "Sources/VaultCore/PasswordRulesList-LICENSE.txt"]
        let shipped = try generated.map { try String(contentsOf: root.appending(path: $0), encoding: .utf8) }
        let commit = try #require(shipped[1].firstMatch(of: /at commit ([0-9a-f]{40})\n/)).1
        #expect(shipped[0].contains("at commit \(commit)"))
        let licence = try #require(shipped[1].range(of: "Copyright 2020"))

        let copy = FileManager.default.temporaryDirectory.appending(path: "vk-rules-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: copy) }
        for folder in ["scripts", "Sources/VaultCore", "bin"] {
            try FileManager.default.createDirectory(at: copy.appending(path: folder), withIntermediateDirectories: true)
        }
        try FileManager.default.copyItem(at: root.appending(path: script), to: copy.appending(path: script))
        try PasswordRulesList.json.appending("\n").write(to: copy.appending(path: "password-rules.json"),
                                                         atomically: true, encoding: .utf8)
        try String(shipped[1][licence.lowerBound...]).write(to: copy.appending(path: "LICENSE.md"),
                                                            atomically: true, encoding: .utf8)
        let curl = copy.appending(path: "bin/curl")
        // Called as `curl -fsSL <url> -o <file>`; it serves that commit only.
        try """
        #!/bin/sh
        case $2 in *"/\(commit)/"*) cp "\(copy.path)/${2##*/}" "$4" ;; *) exit 22 ;; esac

        """.write(to: curl, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: curl.path)

        func run(_ argument: String) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(filePath: "/bin/sh")
            process.arguments = [copy.appending(path: script).path, argument]
            process.environment = ["PATH": "\(copy.path)/bin:/usr/bin:/bin"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        // A name that moves is not a source version.
        #expect(try run("main") != 0)
        #expect(try run(String(commit)) == 0)
        for (file, expected) in zip(generated, shipped) {
            #expect(try String(contentsOf: copy.appending(path: file), encoding: .utf8) == expected, "\(file)")
        }
    }

    @Test func theRulesOfASiteWinOverChoices() throws {
        let list = [
            "ten.example": "minlength: 6; maxlength: 10; required: lower; required: upper; required: digit;",
            "symbol.example": "minlength: 8; required: lower; required: [!#$];",
            "either.example": "minlength: 8; required: lower; required: [!#$], digit; allowed: ascii-printable;",
            // Signs that the app does not use by itself, as on chase.com and apple.com.
            "slash.example": "minlength: 8; required: lower; required: [!#$%+/=@~];",
            "printable.example": "minlength: 8; required: lower; required: digit; allowed: ascii-printable;",
        ].mapValues { PasswordRules(parsing: $0) }
        func chosen(_ name: String, symbols: Bool = true, lookAlikes: Bool = true) throws -> (Set<Character>, isKept: Bool) {
            let rules = try #require(list[name])
            let (options, isKept) = rules.listedOptions(preferredLength: 20, page: PasswordRules()).options
                .choosing(symbols: symbols, lookAlikes: lookAlikes)
            return (Set(options.required.joined() + options.allowed), isKept)
        }
        let special = Set(PasswordCharacters.asciiPrintable.filter { !$0.isLetter && !$0.isNumber })
        #expect(try chosen("ten.example").isKept == false)
        #expect(try chosen("ten.example", symbols: false).isKept)
        let required = try chosen("symbol.example", symbols: false)
        #expect(!required.isKept && !required.0.isDisjoint(with: special))
        let either = try chosen("either.example", symbols: false)
        #expect(either.isKept && either.0.isDisjoint(with: special))
        let slash = try chosen("slash.example", symbols: false)
        #expect(!slash.isKept && slash.0.isSuperset(of: "!#$%+/=@~"))
        let printable = try chosen("printable.example", symbols: false)
        #expect(printable.isKept && printable.0.isDisjoint(with: special))
        #expect(try chosen("either.example", lookAlikes: false).0.isDisjoint(with: PasswordCharacters.ambiguous))
    }

    @Test func choicesShapeThePasswordWhereNoRulesAreListed() async throws {
        typealias Choices = BrowserPayload.GeneratePassword.Choices
        let h = try Harness()
        func made(_ choices: Choices?, length: Int? = nil, url: String = "https://shop.example/") async throws -> BrowserResult.GeneratedPassword {
            try await h.send(.generatePassword, BrowserPayload.GeneratePassword(length: length, url: url, choices: choices),
                             as: BrowserResult.GeneratedPassword.self)
        }
        for _ in 0..<50 {
            let plain = try await made(Choices(symbols: false, lookAlikes: false), length: 12)
            let password = try #require(plain.password)
            #expect(password.count == 12 && password.allSatisfy { $0.isLetter || $0.isNumber })
            #expect(Set(password).isDisjoint(with: PasswordCharacters.ambiguous))
            #expect(plain.choicesKept == true && plain.length == nil)
        }
        // A page that only limits the length says nothing about symbols.
        let short = try await h.send(.generatePassword, BrowserPayload.GeneratePassword(
            url: "https://shop.example/", rules: .init(maxLength: 12), choices: Choices(symbols: false)),
                                     as: BrowserResult.GeneratedPassword.self)
        #expect(short.choicesKept == true && short.password?.count == 12)
        #expect(short.password?.allSatisfy { $0.isLetter || $0.isNumber } == true)
        for (asked, count) in [(4, 4), (1, 3), (500, 12)] {
            let words = try #require(try await made(Choices(words: asked)).password)
            // One of the words has a hyphen itself.
            #expect(words.replacing("Yo-yo", with: "Yoyo").split(separator: "-").count == count, "\(words)")
            #expect(h.provider.generated.last?.password == words)
        }
        #expect(try await made(nil).choicesKept == nil)
        // Words would break the rules of a listed site.
        let domain = try #require(ListedPasswordRules.bundled.first { $0.value.rules.contains("maxlength: 10;") }?.key)
        let listed = try await made(Choices(words: 4), url: "https://\(domain)/")
        #expect(listed.choicesKept == false && listed.length == 10 && listed.password?.count == 10)
    }

    private func generate(length: Int, _ url: String) async throws -> BrowserResult.GeneratedPassword {
        try await Harness().send(.generatePassword, BrowserPayload.GeneratePassword(length: length, url: url),
                                 as: BrowserResult.GeneratedPassword.self)
    }
}
