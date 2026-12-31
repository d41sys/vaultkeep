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
                case "minlength", "maxlength", "max-consecutive": numbers[name] = try #require(Int(values.first ?? ""))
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
        if required.contains(where: { $0.isDisjoint(with: password) }) { return "misses a required kind" }
        var pool = required.reduce(allowed) { $0.union($1) }
        if pool.isEmpty { pool = Self.printable }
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
            let options = try #require(PasswordRules.listed(for: "https://\(domain)/"), "\(domain)").options()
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
        #expect(short.password?.count == 12 && short.length == 12)
        // A page cannot go below 8 this way either.
        #expect(try await generate("https://1800flowers.com/", .init(maxLength: 7), in: h).password?.count == 20)
        // ea.com states 64, which wins over the field.
        #expect(try await generate("https://ea.com/", .init(maxLength: 12), in: h).password?.count == 20)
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

    private func generate(length: Int, _ url: String) async throws -> BrowserResult.GeneratedPassword {
        try await Harness().send(.generatePassword, BrowserPayload.GeneratePassword(length: length, url: url),
                                 as: BrowserResult.GeneratedPassword.self)
    }
}
