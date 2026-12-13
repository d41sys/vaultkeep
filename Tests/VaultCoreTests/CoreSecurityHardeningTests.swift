import Foundation
import Testing
@testable import VaultCore

private func fastKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

@Suite struct CoreSecurityHardeningTests {
    // MARK: - URLMatcher host normalization & public suffixes

    @Test func stripsWWWOnlyWhenRemainderHasMultipleLabelsAndIsNotPublicSuffix() {
        #expect(URLMatcher.site("https://www.example.com/login")?.host == "example.com")
        #expect(URLMatcher.site("https://www.example.com.")?.host == "example.com")
        #expect(URLMatcher.site("https://example.com.")?.host == "example.com")
        #expect(URLMatcher.site("https://www.bbc.co.uk")?.host == "bbc.co.uk")

        // Single-label remainder must not lose "www." (would collapse to a TLD).
        #expect(URLMatcher.site("https://www.com")?.host == "www.com")
        #expect(URLMatcher.site("https://www.com.")?.host == "www.com")
        #expect(URLMatcher.match(saved: "https://www.com", requested: "https://evil.com") == nil)
        #expect(URLMatcher.match(saved: "https://www.com", requested: "https://www.com") == .exact)

        // Known 2-label public suffixes must not lose "www." (would match every domain under the suffix).
        let publicSuffixes = [
            "co.uk", "org.uk", "ac.uk", "gov.uk",
            "com.au", "net.au", "org.au",
            "co.jp", "ne.jp", "or.jp",
            "com.br", "com.cn", "co.nz", "co.in", "com.mx",
            "co.kr", "com.tw", "com.sg", "com.hk", "co.za",
            "co.il", "com.ar", "com.tr", "com.ua", "com.vn",
            "co.id", "co.th",
        ]
        for suffix in publicSuffixes {
            let url = "https://www.\(suffix)"
            #expect(URLMatcher.site(url)?.host == "www.\(suffix)", "must keep www. for \(suffix)")
            #expect(URLMatcher.match(saved: url, requested: "https://bank.\(suffix)") == nil)
        }
    }

    @Test func rejectsEmptyHostsAndEmptyLabels() {
        let invalid = [
            "",
            "   ",
            ".",
            "..",
            "...",
            "https://.",
            "https://..",
            "https://www..",
            "https://.example.com",
            "https://example..com",
            "https://example.com..",
            "https://a..b.example.com",
        ]
        for input in invalid {
            #expect(URLMatcher.site(input) == nil, "expected nil for \(input)")
        }

        // Valid single-label, IPv4, and IPv6 hosts still parse.
        #expect(URLMatcher.site("https://localhost:3000") == URLMatcher.Site(host: "localhost", isSecure: true, port: 3000))
        #expect(URLMatcher.site("http://127.0.0.1:8080") == URLMatcher.Site(host: "127.0.0.1", isSecure: false, port: 8080))
        let ipv6 = URLMatcher.site("https://[::1]:8443")
        #expect(ipv6 == URLMatcher.Site(host: "[::1]", isSecure: true, port: 8443))
        #expect(ipv6?.origin == "https://[::1]:8443")
    }

    // MARK: - HTTPS to HTTP downgrade protection in learn()

    @Test func learnRefusesHTTPDowngradeForOverlappingHTTPSHosts() throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let rootLogin = vault.add(CredentialDraft(title: "Bank", urls: ["https://bank.example"], username: "alice", password: "pw"))
        let subLogin = vault.add(CredentialDraft(title: "Portal", urls: ["https://auth.bank.example"], username: "alice", password: "pw"))
        let portLogin = vault.add(CredentialDraft(title: "Admin", urls: ["https://bank.example:8443"], username: "alice", password: "pw"))

        // Same host downgrade blocked.
        try vault.learn(url: "http://bank.example/login", for: rootLogin.id)
        #expect(vault[rootLogin.id]?.urls.value == ["https://bank.example"])

        // Subdomain HTTP downgrade blocked when parent HTTPS is saved.
        try vault.learn(url: "http://sub.bank.example/login", for: rootLogin.id)
        #expect(vault[rootLogin.id]?.urls.value == ["https://bank.example"])

        // Parent HTTP downgrade blocked when subdomain HTTPS is saved (prevents later matching http://auth.bank.example).
        try vault.learn(url: "http://bank.example/login", for: subLogin.id)
        #expect(vault[subLogin.id]?.urls.value == ["https://auth.bank.example"])
        #expect(URLMatcher.match(saved: "https://auth.bank.example", requested: "http://auth.bank.example") == nil)

        // Different port HTTP downgrade on same host blocked.
        try vault.learn(url: "http://bank.example:8080", for: portLogin.id)
        #expect(vault[portLogin.id]?.urls.value == ["https://bank.example:8443"])

        // Learning HTTPS parent or unrelated HTTP/HTTPS host still succeeds.
        try vault.learn(url: "https://bank.example/signin", for: subLogin.id)
        #expect(vault[subLogin.id]?.urls.value == ["https://auth.bank.example", "https://bank.example"])

        try vault.learn(url: "http://router.lan", for: rootLogin.id)
        #expect(vault[rootLogin.id]?.urls.value == ["https://bank.example", "http://router.lan"])
    }

    // MARK: - TOTP empty secret rejection

    @Test func totpRejectsEmptySecretsAcrossAllSchemes() throws {
        #expect(TOTP("") == nil)
        #expect(TOTP("   ") == nil)
        #expect(TOTP("====") == nil)
        #expect(TOTP("otpauth://totp/Test?secret=") == nil)
        #expect(TOTP("otpauth://totp/Test?secret====") == nil)
        #expect(TOTP("otpauth://totp/Test?secret=%20%20") == nil)
        #expect(TOTP("otpauth://totp/Test") == nil)
        #expect(TOTP("steam://") == nil)
        #expect(TOTP("steam://====") == nil)
        #expect(TOTP("steam://%20") == nil)

        let validSteam = try #require(TOTP("steam://GEZDGNBVGY3TQOJQ"))
        #expect(validSteam.isSteam)
        #expect(validSteam.digits == 5)
        #expect(validSteam.code(at: Date(timeIntervalSince1970: 59)).count == 5)

        let validOTP = try #require(TOTP("otpauth://totp/Test?secret=GEZDGNBVGY3TQOJQ"))
        #expect(!validOTP.isSteam)
        #expect(validOTP.digits == 6)
    }

    // MARK: - CRDT merge wipes incoming unknown tombstones

    @Test func mergeWipesSecretsOnIncomingUnknownTombstone() throws {
        let sender = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let receiver = UnlockedVault.join(sender.identity)

        let created = sender.add(CredentialDraft(
            title: "Secret Service",
            urls: ["https://secret.example"],
            username: "agent",
            password: "initial-password",
            notes: "private notes",
            totpSecret: "GEZDGNBVGY3TQOJQ",
            customFields: [CustomField(name: "PIN", value: "9876", isSecret: true)],
            tags: ["sensitive"],
            favorite: true
        ))
        var updatedDraft = CredentialDraft(created)
        updatedDraft.password = "rotated-password"
        try sender.update(created.id, to: updatedDraft)

        // Simulate a buggy peer sending a deleted record without wiping its payload first.
        var unwipedTombstone = try #require(sender[created.id])
        #expect(!unwipedTombstone.passwordHistory.isEmpty)
        var clock = HybridClock()
        clock.observe(unwipedTombstone.lastModified)
        unwipedTombstone.deleted = Versioned(value: true, stamp: clock.now())

        let changed = receiver.merge([unwipedTombstone])
        #expect(changed == [created.id])
        #expect(receiver[created.id] == nil)
        #expect(receiver.credentials.isEmpty)

        let stored = try #require(receiver.changes(since: 0).first(where: { $0.id == created.id }))
        #expect(stored.deleted.value)
        #expect(stored.title.value.isEmpty)
        #expect(stored.urls.value.isEmpty)
        #expect(stored.username.value.isEmpty)
        #expect(stored.password.value.isEmpty)
        #expect(stored.notes.value.isEmpty)
        #expect(stored.totpSecret.value.isEmpty)
        #expect(stored.customFields.value.isEmpty)
        #expect(stored.tags.value.isEmpty)
        #expect(!stored.favorite.value)
        #expect(stored.passwordHistory.isEmpty)

        // Re-merging the same unwiped tombstone is a no-op.
        #expect(receiver.merge([unwipedTombstone]).isEmpty)
    }
}
