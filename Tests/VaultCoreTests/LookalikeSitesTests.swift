import Foundation
import Testing
@testable import VaultCore

@Suite struct LookalikeSitesTests {
    private let sites = LookalikeSites(addresses: [
        "https://www.paypal.com/signin", "google.com", "https://microsoft.com", "https://github.com", "http://channel4.example",
        "https://accounts.northwind.co.uk", "ebay.com", "https://apple.com", "https://münchen.de", "https://hsbc.com",
        "https://shop.pages.dev", "http://192.168.1.1", "http://localhost:8080", "androidapp://com.example", "not a site",
    ])

    @Test(arguments: [
        ("https://paypa1.com/signin", "paypal.com"), ("https://paypl.com", "paypal.com"), ("https://payypal.com", "paypal.com"),
        ("https://papyal.com", "paypal.com"), ("https://payqal.net", "paypal.com"), ("https://www.paypa1.com", "paypal.com"),
        // Cyrillic letters, as Chrome gives them and as they look.
        ("https://xn--pypal-4ve.com", "paypal.com"), ("https://p\u{430}ypal.com", "paypal.com"),
        ("https://xn--80ak6aa92e.com", "apple.com"), ("https://xn--eby-7cd.com", "ebay.com"),
        ("https://rnicrosoft.com", "microsoft.com"), ("https://g00gle.com", "google.com"), ("https://munchen.de", "münchen.de"),
        ("https://paypal.com.login.example", "paypal.com"), ("https://paypa1.com.login.example", "paypal.com"),
        ("https://paypal.com-login.example", "paypal.com"), ("https://paypal-login.example", "paypal.com"),
        ("https://secure-paypal.example", "paypal.com"), ("https://northwind.co.uk.evil.example", "northwind.co.uk"),
        ("https://northw1nd.co.uk", "northwind.co.uk"),
        // At hosts where everybody can take a name, one of which a login is saved for, and under endings of countries.
        ("https://paypal-login.pages.dev", "paypal.com"), ("https://paypal.com.evil.pages.dev", "paypal.com"),
        ("https://paypa1.github.io", "paypal.com"), ("https://paypal-login.ne.jp", "paypal.com"),
        ("https://secure-paypal.go.id", "paypal.com"), ("https://northwind-shop.myshopify.com", "northwind.co.uk"),
        // Also a short name, if all of it is there.
        ("https://hsbc.com.evil.net", "hsbc.com"), ("https://ebay.com.signin.example", "ebay.com"),
    ])
    func aNameThatLooksLikeASavedOneIsFound(address: String, original: String) {
        // Foundation may give the saved name in its ASCII spelling.
        let found = sites.original(of: address)
        #expect(found == original || found == URLMatcher.site(original)?.host)
    }

    @Test(arguments: [
        // A login is saved there, on whatever scheme and port.
        "https://paypal.com", "http://pay.paypal.com:8080", "https://login.northwind.co.uk",
        // The same company, a customer of a service, and names of others.
        "https://google.de", "https://google.co.uk", "https://northwind.slack.com", "https://gitlab.com",
        "https://northwind-dev.slack.com", "https://northwind-team.okta.com", "https://northwind-it.atlassian.net",
        "https://paypal-login.company.example",
        "https://shop.pages.dev/cart", "https://other.pages.dev",
        "https://channel5.example", "https://example.com",
        // Too short to tell.
        "https://hsbd.com", "https://ebax.com",
        // Not names, or broken ones.
        "http://192.168.1.2", "http://localhost", "http://[::1]", "about:blank", "", "https://xn--.com",
        "https://xn--99999999999.com", "https://xn--\(String(repeating: "9", count: 59)).com",
    ])
    func otherNamesAreNot(address: String) {
        #expect(sites.original(of: address) == nil)
    }

    @Test func onlyALoginInUseIsNamedAndEveryItemEndsAWarning() throws {
        let vault = try UnlockedVault.create(
            password: "correct horse", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16)))
        vault.add(CredentialDraft(title: "Old", urls: ["https://paypal.com"], username: "ann", archived: true))
        #expect(vault.savedSite(lookingLike: "https://paypa1.com") == nil)
        vault.add(CredentialDraft(title: "Shop", urls: ["https://northwind.example"], username: "ann"))
        vault.add(CredentialDraft(title: "Older", urls: ["https://n0rthwind.example"], username: "ann", archived: true))
        #expect(vault.savedSite(lookingLike: "https://n0rthwind.example") == nil)
        #expect(vault.savedSite(lookingLike: "https://northwlnd.example") == "northwind.example")
    }

    @Test func theSpellingOfOtherLettersIsReadAsTheStandardSays() {
        // From RFC 3492, section 7.1.
        #expect(Punycode.decoded("ihqwcrb4cv8a8dqg056pqjye") == "\u{4ED6}\u{4EEC}\u{4E3A}\u{4EC0}\u{4E48}\u{4E0D}\u{8BF4}\u{4E2D}\u{6587}")
        #expect(Punycode.decoded("3B-ww4c5e180e575a65lsy2b") == "3\u{5E74}B\u{7D44}\u{91D1}\u{516B}\u{5148}\u{751F}")
        #expect(Punycode.decoded("abc-!") == nil)
    }
}
