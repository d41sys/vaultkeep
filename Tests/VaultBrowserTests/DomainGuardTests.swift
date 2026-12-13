import Foundation
import Testing
@testable import VaultBrowser
@testable import VaultCore

@Suite struct DomainGuardTests {
    @Test func exactSubdomainSchemeAndPortMismatchesEmitNoWarnings() {
        let saved = ["https://github.com", "https://example.co.uk"]
        #expect(DomainGuard.warnings(for: "https://github.com/login", against: saved).isEmpty)
        #expect(DomainGuard.warnings(for: "https://www.github.com/login", against: saved).isEmpty)
        #expect(DomainGuard.warnings(for: "https://gist.github.com", against: saved).isEmpty)
        // Scheme or port mismatch on the exact same host must NOT trigger a distance-0 typosquat warning.
        #expect(DomainGuard.warnings(for: "http://github.com/login", against: saved).isEmpty)
        #expect(DomainGuard.warnings(for: "https://github.com:8443/login", against: saved).isEmpty)
        #expect(DomainGuard.warnings(for: "http://sub.github.com:8080", against: saved).isEmpty)
        #expect(DomainGuard.warnings(for: "https://portal.example.co.uk", against: saved).isEmpty)
    }

    @Test func skipsLocalhostDotLocalIPAddressesAndInvalidURLs() {
        let saved = ["https://localhost:3000", "https://myserver.local", "https://127.0.0.1", "https://github.com"]
        for url in [
            "",
            "not a url",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "https://localhost/login",
            "https://dev.localhost",
            "https://printer.local",
            "https://127.0.0.1/login",
            "http://192.168.1.10/admin",
            "https://[::1]:8443/login",
            "https://example..com",
            "https://\(String(repeating: "a", count: 64)).com",
            "https://\(Array(repeating: String(repeating: "a", count: 50), count: 6).joined(separator: ".")).com",
        ] {
            #expect(DomainGuard.warnings(for: url, against: saved).isEmpty, "Unexpected warning for \(url)")
        }
    }

    @Test func punycodeDecoderHandlesRFC3492AndRejectsHostileInputs() {
        #expect(DomainGuard.decodePunycode("xn--bcher-kva") == "bücher")
        #expect(DomainGuard.decodePunycode("xn--80ak6aa92e") == "аррӏе")
        #expect(DomainGuard.decodePunycode("xn--pple-43d") == "аpple")

        // Hostile / malformed / overflow inputs must return nil and never trap.
        for bad in [
            "plain",
            "xn--",
            "xn--999999999999999999999999999999",
            "xn--abc-99999999999999999999999999",
            "xn--bad!char",
            "xn--\(String(repeating: "z", count: 64))",
        ] {
            #expect(DomainGuard.decodePunycode(bad) == nil, "Expected nil for \(bad)")
        }
    }

    @Test func detectsPunycodeHomographAndMixedScriptLookAlikes() {
        let apple = ["https://apple.com"]
        let puny = DomainGuard.warnings(for: "https://xn--80ak6aa92e.com/signin", against: apple)
        #expect(puny.count == 1)
        #expect(puny[0].kind == .punycodeHomograph)
        #expect(puny[0].visitedHost == "xn--80ak6aa92e.com")
        #expect(puny[0].similarToHost == "apple.com")

        let punyMixed = DomainGuard.warnings(for: "https://xn--pple-43d.com", against: apple)
        #expect(punyMixed.count == 1)
        #expect(punyMixed[0].kind == .punycodeHomograph)
        #expect(punyMixed[0].similarToHost == "apple.com")

        // Raw Unicode mixed-script host (Cyrillic 'і' U+0456 inside Latin "github").
        let mixed = DomainGuard.warnings(for: "https://g\u{0456}thub.com/login", against: ["https://github.com"])
        #expect(mixed.count == 1)
        #expect(mixed[0].kind == .mixedScript)
        #expect(mixed[0].similarToHost == "github.com")

        // Saving an IDN and visiting its Punycode/Unicode twin must not warn against itself.
        #expect(DomainGuard.warnings(for: "https://xn--bcher-kva.de", against: ["https://bücher.de"]).isEmpty)
        #expect(DomainGuard.warnings(for: "https://bücher.de", against: ["https://xn--bcher-kva.de"]).isEmpty)
    }

    @Test func detectsDeceptiveSubdomainsAndHyphenatedAffixes() {
        let saved = ["https://github.com", "https://example.co.uk"]

        for url in [
            "https://github.com.evil.io/login",
            "https://login.github.com.evil.io",
            "https://github-com.evil.io",
            "https://login-github.com",
            "https://github-security.net",
        ] {
            let warnings = DomainGuard.warnings(for: url, against: saved)
            #expect(warnings.count == 1, "Expected warning for \(url)")
            #expect(warnings.first?.kind == .deceptiveSubdomain, "Expected deceptiveSubdomain for \(url)")
            #expect(warnings.first?.similarToHost == "github.com")
            // URLMatcher remains strictly conservative.
            #expect(URLMatcher.match(saved: "https://github.com", requested: url) == nil)
        }

        let ukSub = DomainGuard.warnings(for: "https://example.co.uk.phish.net", against: saved)
        #expect(ukSub.first?.kind == .deceptiveSubdomain)
        #expect(ukSub.first?.similarToHost == "example.co.uk")

        let ukAffix = DomainGuard.warnings(for: "https://login-example.co.uk", against: saved)
        #expect(ukAffix.first?.kind == .deceptiveSubdomain)
        #expect(ukAffix.first?.similarToHost == "example.co.uk")
    }

    @Test func detectsBoundedTyposquatsWithoutFlaggingShortOrDistantStems() {
        let saved = ["https://github.com", "https://widgetcraft.com", "https://bank.com", "https://example.co.uk"]

        // Stem length >= 5, Damerau-Levenshtein distance == 1 (substitution, deletion, insertion, transposition).
        for typo in ["https://githob.com", "https://githb.com", "https://githuub.com", "https://githbu.com"] {
            let w = DomainGuard.warnings(for: typo, against: saved)
            #expect(w.count == 1, "Expected typosquat for \(typo)")
            #expect(w.first?.kind == .typosquat)
            #expect(w.first?.similarToHost == "github.com")
        }

        // Stem length < 9 must NOT flag distance 2.
        #expect(DomainGuard.warnings(for: "https://gitxxb.com", against: saved).isEmpty)

        // Stem length >= 9 flags distance <= 2.
        let longTypo = DomainGuard.warnings(for: "https://widgtcarft.com", against: saved)
        #expect(longTypo.count == 1)
        #expect(longTypo.first?.kind == .typosquat)
        #expect(longTypo.first?.similarToHost == "widgetcraft.com")

        // Short stems (< 5) are skipped to avoid false positives.
        #expect(DomainGuard.warnings(for: "https://band.com", against: saved).isEmpty)

        // 2-label eTLD typosquatting.
        let ukTypo = DomainGuard.warnings(for: "https://exampel.co.uk", against: saved)
        #expect(ukTypo.first?.kind == .typosquat)
        #expect(ukTypo.first?.similarToHost == "example.co.uk")
    }

    @Test func deduplicatesSavedHostsAndCapsOutputToMaxWarnings() {
        let duplicateSaved = ["https://github.com/a", "https://github.com/b", "https://www.github.com/login"]
        #expect(DomainGuard.warnings(for: "https://githob.com", against: duplicateSaved).count == 1)

        // Visiting an exact saved host never warns against another similarly named saved host.
        let pair = ["https://service1.com", "https://service2.com"]
        #expect(DomainGuard.warnings(for: "https://service1.com", against: pair).isEmpty)

        // Cap at DomainGuard.maxWarnings (3).
        let manySaved = [
            "https://service1.com",
            "https://service2.com",
            "https://service3.com",
            "https://service4.com",
            "https://service5.com",
        ]
        let capped = DomainGuard.warnings(for: "https://service9.com", against: manySaved)
        #expect(capped.count == DomainGuard.maxWarnings)
    }
}
