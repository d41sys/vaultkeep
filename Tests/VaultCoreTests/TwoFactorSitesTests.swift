import Foundation
import Testing
@testable import VaultCore

@Suite struct TwoFactorSitesTests {
    @Test func theListIsWhole() {
        #expect(TwoFactorSite.pages.count > 1000)
        for (domain, page) in TwoFactorSite.pages {
            #expect(URLMatcher.site(domain)?.host == domain, "\(domain)")
            #expect(page.isEmpty || page == "-" || URL(string: String(page))?.scheme == "https", "\(domain): \(page)")
        }
        for (domain, service) in TwoFactorSite.signIn {
            #expect(TwoFactorSite.pages[service]?.hasPrefix("https://") == true, "\(domain)")
        }
    }

    @Test(arguments: [
        ("https://github.com/login", "github.com"), ("github.com", "github.com"), ("http://gist.github.com", "github.com"),
        ("https://www.github.com", "github.com"), ("https://accounts.google.com/signin", "google.com"), ("https://login.live.com", "live.com"),
    ])
    func aSiteIsFoundByTheRuleForFilling(address: String, domain: String) {
        let site = TwoFactorSite.listed(for: address)
        #expect(site?.domain == domain && site?.instructions?.scheme == "https")
    }

    @Test(arguments: ["https://evil-github.com", "https://github.com.evil.example", "https://com", "", "https://example.com",
                      "https://nb.fidelity.com"])
    func anotherSiteIsNot(address: String) {
        #expect(TwoFactorSite.listed(for: address) == nil)
    }

    @Test func loginsWithoutACodeAreListedUntilTheyHaveOneOrAreHidden() throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1,
                                                                            salt: randomBytes(16)))
        func add(_ url: String, code: String = "") -> UUID {
            vault.add(CredentialDraft(title: url, urls: ["https://example.com", url], password: "k7#Qv-9pLw2x", totpSecret: code)).id
        }
        let first = add("https://github.com"), second = add("https://dropbox.com")
        _ = add("https://github.com", code: "JBSWY3DPEHPK3PXP")
        _ = add("https://nowhere.example")
        let check = PasswordCheck(vault.credentials)
        #expect(Set(check.withoutCode.map(\.login.id)) == [first, second])
        #expect(check.hiding(codesOf: [first]).withoutCode.map(\.site.domain) == ["dropbox.com"])
        var draft = CredentialDraft(vault[second]!)
        draft.totpSecret = "JBSWY3DPEHPK3PXP"
        try vault.update(second, to: draft)
        #expect(PasswordCheck(vault.credentials).withoutCode.map(\.login.id) == [first])
    }
}
