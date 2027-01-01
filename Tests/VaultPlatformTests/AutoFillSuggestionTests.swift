import AuthenticationServices
import Testing
import VaultCore
import VaultPlatform

@Suite struct AutoFillSuggestionTests {
    @Test func aSuggestionCarriesTheWholeAddressOfTheSite() throws {
        let vault = try UnlockedVault.create(password: "p", kdf: TemporaryVaultFolder.kdf)
        vault.add(CredentialDraft(title: "NAS", urls: ["https://nas.lan:5001/signin", "nas.lan:5001"], username: "me",
                                  password: "a"))
        vault.add(CredentialDraft(title: "Router", urls: ["http://router.lan/admin"], username: "admin", password: "a"))
        vault.add(CredentialDraft(title: "Shop", urls: ["www.shop.example", "androidapp://shop"], username: "me",
                                  password: "a", totpSecret: "GEZDGNBVGY3TQOJQ"))

        let published = AutoFillIdentities.entries(for: vault.credentials).map {
            let service = AutoFillIdentities.identity($0).serviceIdentifier
            #expect(service.type == .URL)
            return service.identifier
        }
        #expect(published.sorted() == [
            "http://router.lan", "https://nas.lan:5001", "https://shop.example", "https://shop.example",
        ])
    }

    @Test func aListRequestSaysWhichPageItIsFor() {
        func pages(_ identifiers: [(String, ASCredentialServiceIdentifier.IdentifierType)]) -> [String] {
            AutoFillIdentities.pages(of: identifiers.map { ASCredentialServiceIdentifier(identifier: $0.0, type: $0.1) })
        }
        #expect(pages([("shop.example", .domain)]) == ["shop.example"])
        // The domain beside an address would stand for https on the default port.
        #expect(pages([("http://nas.lan:5001/x", .URL), ("nas.lan", .domain)]) == ["http://nas.lan:5001/x"])
    }
}
