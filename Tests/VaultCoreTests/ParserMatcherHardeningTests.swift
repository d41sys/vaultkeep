import Foundation
import Testing
@testable import VaultCore

private func fastHardeningKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

@Suite struct URLMatcherHardeningTests {
    @Test func wwwComIsNeverStrippedToWildcardTLD() {
        #expect(URLMatcher.site("https://www.com")?.host == "www.com")
        #expect(URLMatcher.site("https://www.com.")?.host == "www.com")
        #expect(URLMatcher.site("www.com")?.host == "www.com")
        #expect(URLMatcher.match(saved: "https://www.com", requested: "https://bank.com") == nil)
        #expect(URLMatcher.match(saved: "https://www.com", requested: "https://www.com/login") == .exact)
        #expect(URLMatcher.match(saved: "https://www.com", requested: "https://sub.www.com") == .subdomain)
    }

    @Test func wwwPrefixIsStrippedAtMostOnce() {
        #expect(URLMatcher.site("https://www.example.com")?.host == "example.com")
        #expect(URLMatcher.site("https://www.www.example.com")?.host == "www.example.com")
        #expect(URLMatcher.site("https://www.www.com")?.host == "www.com")
        #expect(URLMatcher.match(saved: "https://www.www.example.com", requested: "https://example.com") == nil)
    }

    @Test func rejectsEmbeddedUserinfo() {
        #expect(URLMatcher.site("https://bank.com@evil.com") == nil)
        #expect(URLMatcher.site("https://alice:secret@evil.com/login") == nil)
        #expect(URLMatcher.site("https://@evil.com") == nil)
        #expect(URLMatcher.site("https://:secret@evil.com") == nil)
        #expect(URLMatcher.site("bank.com@evil.com") == nil)
        #expect(URLMatcher.match(saved: "https://bank.com", requested: "https://bank.com@evil.com") == nil)
        #expect(URLMatcher.match(saved: "https://evil.com", requested: "https://@evil.com") == nil)
    }

    @Test func validatesPortsAndMalformedHosts() {
        #expect(URLMatcher.site("https://example.com:0") == nil)
        #expect(URLMatcher.site("https://example.com:65536") == nil)
        #expect(URLMatcher.site("https://example.com:1")?.port == 1)
        #expect(URLMatcher.site("https://example.com:65535")?.port == 65535)

        // At most one trailing dot is stripped; double/leading/interior empty labels are rejected.
        #expect(URLMatcher.site("https://example.com.")?.host == "example.com")
        #expect(URLMatcher.site("https://example.com..") == nil)
        #expect(URLMatcher.site("https://.example.com") == nil)
        #expect(URLMatcher.site("https://a..b.com") == nil)
        #expect(URLMatcher.site("https://.") == nil)

        // Control characters and whitespace in raw or decoded hosts are rejected.
        #expect(URLMatcher.site("https://evil\n.com") == nil)
        #expect(URLMatcher.site("https://evil\u{0000}.com") == nil)
        #expect(URLMatcher.site("https://evil\t.com") == nil)
        #expect(URLMatcher.site("https://evil%0a.com") == nil)
        #expect(URLMatcher.site("https://evil%00.com") == nil)
        #expect(URLMatcher.site("https://evil%20.com") == nil)
        #expect(URLMatcher.site("https://evil%09.com") == nil)
    }

    @Test func bracketsIPv6OriginWithoutDoubleBracketing() throws {
        let parsed = try #require(URLMatcher.site("https://[::1]:8443/login"))
        #expect(parsed.origin == "https://[::1]:8443")

        let unbracketed = URLMatcher.Site(host: "2001:db8::1", isSecure: true, port: nil)
        #expect(unbracketed.origin == "https://[2001:db8::1]")

        let alreadyBracketed = URLMatcher.Site(host: "[2001:db8::1]", isSecure: false, port: 8080)
        #expect(alreadyBracketed.origin == "http://[2001:db8::1]:8080")
    }

    @Test func subdomainMatchingRejectsSingleLabelAndNumericHosts() {
        #expect(URLMatcher.isSubdomain("accounts.google.com", of: "google.com"))
        #expect(!URLMatcher.isSubdomain("google.com", of: "google.com"))
        #expect(!URLMatcher.isSubdomain("bank.com", of: "com"))
        #expect(!URLMatcher.isSubdomain("evil.localhost", of: "localhost"))
        #expect(!URLMatcher.isSubdomain("192.168.10.1", of: "10.1"))
        #expect(!URLMatcher.isSubdomain("1.127.0.0.1", of: "127.0.0.1"))
        #expect(!URLMatcher.isSubdomain("sub.0x7f.1", of: "0x7f.1"))
        #expect(!URLMatcher.isSubdomain("sub.::1", of: "::1"))
        #expect(!URLMatcher.isSubdomain("sub.host.123", of: "host.123"))

        #expect(URLMatcher.match(saved: "http://localhost", requested: "http://evil.localhost") == nil)
        #expect(URLMatcher.match(saved: "https://10.1", requested: "https://192.168.10.1") == nil)
        #expect(URLMatcher.match(saved: "https://127.0.0.1", requested: "https://1.127.0.0.1") == nil)
        #expect(URLMatcher.match(saved: "https://127.0.0.1", requested: "https://127.0.0.1/admin") == .exact)
    }

    @Test func vaultDuplicatesUseHardenedSubdomainRules() throws {
        let vault = try UnlockedVault.create(password: "master", kdf: fastHardeningKDF())
        let local = vault.add(CredentialDraft(title: "Local", urls: ["http://localhost"], username: "admin"))
        let ip = vault.add(CredentialDraft(title: "Router", urls: ["https://10.1"], username: "admin"))
        let wwwCom = vault.add(CredentialDraft(title: "WWW", urls: ["https://www.com"], username: "admin"))
        let github = vault.add(CredentialDraft(title: "GitHub", urls: ["https://github.com"], username: "admin"))

        #expect(vault.duplicates(of: CredentialDraft(urls: ["http://evil.localhost"], username: "admin")).isEmpty)
        #expect(vault.duplicates(of: CredentialDraft(urls: ["https://192.168.10.1"], username: "admin")).isEmpty)
        #expect(vault.duplicates(of: CredentialDraft(urls: ["https://bank.com"], username: "admin")).isEmpty)

        // Exact matches and legitimate subdomains still detect duplicates.
        #expect(vault.duplicates(of: CredentialDraft(urls: ["http://localhost"], username: "admin")).map(\.id) == [local.id])
        #expect(vault.duplicates(of: CredentialDraft(urls: ["https://10.1"], username: "admin")).map(\.id) == [ip.id])
        #expect(vault.duplicates(of: CredentialDraft(urls: ["https://www.com"], username: "admin")).map(\.id) == [wwwCom.id])
        #expect(vault.duplicates(of: CredentialDraft(urls: ["https://gist.github.com"], username: "admin")).map(\.id) == [github.id])
    }
}

@Suite struct PasteParserHardeningTests {
    @Test func dashSeparatedAndBulletedLabelsWorkWithoutBreakingColons() {
        let dash = PasteParser.parse("""
        - user - alice
        PW - hunter2
        """)
        #expect(dash == [CredentialDraft(username: "alice", password: "hunter2")])

        let mixed = PasteParser.parse("""
        * e-mail: a@b.com
        • Password: p@ss: word!
        """)
        #expect(mixed == [CredentialDraft(username: "a@b.com", password: "p@ss: word!")])

        let colonBeforeDash = PasteParser.parse("""
        user: a - b
        pass: x - y
        """)
        #expect(colonBeforeDash == [CredentialDraft(username: "a - b", password: "x - y")])

        let dashBeforeColon = PasteParser.parse("""
        # URL - https://example.com/login
        user - bob
        password - sec:ret=1
        """)
        #expect(dashBeforeColon == [CredentialDraft(title: "example.com", urls: ["https://example.com/login"],
                                                    username: "bob", password: "sec:ret=1")])
    }

    @Test func steamAndEmptySecretOTPURIsAreHandledSafely() throws {
        let steamURI = "steam://JBSWY3DPEHPK3PXP"
        let parsedSteam = PasteParser.parse(steamURI)
        #expect(parsedSteam == [CredentialDraft(totpSecret: steamURI)])
        let totp = try #require(TOTP(parsedSteam[0].totpSecret))
        #expect(totp.isSteam && !totp.secret.isEmpty)

        // Empty-secret steam:// and otpauth:// URIs must be ignored.
        #expect(PasteParser.parse("steam://").isEmpty)
        #expect(PasteParser.parse("otpauth://totp/Example:user?secret=").isEmpty)
    }

    @Test func stripsUserinfoFromLabeledFallbackAndBareURLs() {
        let labeledExplicit = PasteParser.parse("""
        url: https://alice:secret@github.com/login
        user: alice
        pass: hunter2
        """)
        #expect(labeledExplicit.first?.urls == ["https://github.com/login"])

        // Fallback path when normalizedURL returns nil (e.g. single-label localhost).
        let labeledLocalhost = PasteParser.parse("""
        url: https://alice:secret@localhost:3000/dashboard
        user: alice
        pass: hunter2
        """)
        #expect(labeledLocalhost.first?.urls == ["https://localhost:3000/dashboard"])

        // Schemeless URL with userinfo under url: label.
        let labeledSchemeless = PasteParser.parse("""
        url: alice:secret@localhost:3000
        user: alice
        pass: hunter2
        """)
        #expect(labeledSchemeless.first?.urls == ["localhost:3000"])

        // Bare URL with userinfo (both with and without path).
        let bareWithPath = PasteParser.parse("https://alice:secret@github.com/login\nalice\nhunter2")
        #expect(bareWithPath.first?.urls == ["https://github.com/login"])
        #expect(bareWithPath.first?.username == "alice")
        #expect(bareWithPath.first?.password == "hunter2")

        let bareNoPath = PasteParser.parse("https://alice:secret@github.com\nalice\nhunter2")
        #expect(bareNoPath.first?.urls == ["https://github.com"])
        #expect(bareNoPath.first?.username == "alice")
        #expect(bareNoPath.first?.password == "hunter2")

        #expect(PasteParser.normalizedURL("https://@evil.com/path") == "https://evil.com/path")
    }

    @Test func wwwComTitleFallbackAndWordTLDExclusion() {
        let wwwCom = PasteParser.parse("https://www.com/login\nalice\nhunter2")
        #expect(wwwCom == [CredentialDraft(title: "www.com", urls: ["https://www.com/login"],
                                           username: "alice", password: "hunter2")])

        // "word" must remain excluded from commonTLDs so passwords like "p4ss.word" stay passwords.
        #expect(PasteParser.normalizedURL("p4ss.word") == nil)
        #expect(PasteParser.parse("site.com\nuser\np4ss.word")
            == [CredentialDraft(title: "site.com", urls: ["https://site.com"], username: "user", password: "p4ss.word")])
    }

    @Test func capsLargeInputsCleanly() {
        // 5000 lines should be capped to maxLines (2000) without unbounded work.
        let manyLines = (0..<5000).map { "user\($0):pass\($0)" }.joined(separator: "\n")
        let parsedMany = PasteParser.parse(manyLines)
        #expect(parsedMany.count == PasteParser.maxLines)

        // A 10 KB single line skips the inline-label split regex instead of doing heavy regex work.
        let hugePrefix = String(repeating: "x", count: 10_000)
        let hugeLine = "\(hugePrefix) user: alice pass: hunter2"
        let parsedHuge = PasteParser.parse(hugeLine)
        #expect(parsedHuge.isEmpty)
    }
}

@Suite struct PasswordGeneratorHardeningTests {
    @Test func enforcesPasswordLengthAndPassphraseWordCountCaps() throws {
        #expect(PasswordGenerator.maxPasswordLength == 512)
        #expect(PasswordGenerator.maxPassphraseWords == 64)

        let maxPass = try PasswordGenerator.password(PasswordOptions(length: PasswordGenerator.maxPasswordLength))
        #expect(maxPass.count == PasswordGenerator.maxPasswordLength)

        #expect(throws: PasswordGenerator.Failure.invalidLength) {
            try PasswordGenerator.password(PasswordOptions(length: PasswordGenerator.maxPasswordLength + 1))
        }
        #expect(throws: PasswordGenerator.Failure.invalidLength) {
            try PasswordGenerator.password(PasswordOptions(length: -1))
        }

        let maxPhrase = try PasswordGenerator.passphrase(PassphraseOptions(wordCount: PasswordGenerator.maxPassphraseWords, separator: "-"))
        #expect(maxPhrase.split(separator: "-").count == PasswordGenerator.maxPassphraseWords)

        #expect(throws: PasswordGenerator.Failure.invalidLength) {
            try PasswordGenerator.passphrase(PassphraseOptions(wordCount: PasswordGenerator.maxPassphraseWords + 1))
        }
        #expect(throws: PasswordGenerator.Failure.invalidLength) {
            try PasswordGenerator.passphrase(PassphraseOptions(wordCount: -1))
        }
    }

    @Test func clampsRulesLengthCapsRequiredSetsAndBoundsHugeRuleStrings() throws {
        #expect(PasswordRules.maxInputLength == 4096)
        #expect(PasswordRules.maxRequiredSets == 32)

        let extreme = PasswordRules(parsing: "minlength: 999999999; maxlength: 999999999; required: lower;")
        #expect(extreme.minLength == PasswordGenerator.maxPasswordLength)
        #expect(extreme.maxLength == PasswordGenerator.maxPasswordLength)
        let extremeOptions = extreme.options()
        #expect(extremeOptions.length == PasswordGenerator.maxPasswordLength)
        #expect(try PasswordGenerator.password(extremeOptions).count == PasswordGenerator.maxPasswordLength)

        // Direct struct init and extreme preferredLength are also clamped in options().
        #expect(PasswordRules(minLength: 10_000).options().length == PasswordGenerator.maxPasswordLength)
        #expect(PasswordRules().options(preferredLength: 10_000).length == PasswordGenerator.maxPasswordLength)
        #expect(PasswordRules().options(preferredLength: 0).length == 1)
        #expect(PasswordRules().options(preferredLength: -50).length == 1)

        // Required sets cap at 32.
        let manyRequired = String(repeating: "required: lower; ", count: 60)
        let cappedRequired = PasswordRules(parsing: manyRequired)
        #expect(cappedRequired.required.count == PasswordRules.maxRequiredSets)

        // 100 KB rule string is truncated to maxInputLength (4096) before scanning.
        let hugeRulesText = String(repeating: " ", count: 100_000) + "minlength: 40; required: digit;"
        let parsedHuge = PasswordRules(parsing: hugeRulesText)
        #expect(parsedHuge.minLength == nil)
        #expect(parsedHuge.required.isEmpty)
    }
}
