import Foundation
import Testing
@testable import VaultCore

@Suite struct InsecureWebsiteTests {
    private let vault: UnlockedVault

    init() throws {
        vault = try UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1,
                                                                        salt: randomBytes(16)))
    }

    private func add(_ urls: String..., password: String = "k7#Qv-9pLw2x") -> UUID {
        vault.add(CredentialDraft(title: "A", urls: urls, password: password)).id
    }

    private func found(_ id: UUID) -> [InsecureWebsite] { InsecureWebsite.all(of: vault[id]!) }
    private func urls(_ id: UUID) -> [String] { vault[id]!.urls.value }

    /// Makes the changes as the store does.
    private func make(_ batch: LoginBatch) throws {
        for update in batch.updated { try vault.update(update.id, to: update.draft) }
    }

    @Test(arguments: [
        ("http://example.com", "https://example.com"), ("HTTP://www.Example.com/a?b=http://c", "https://www.Example.com/a?b=http://c"),
        ("http://example.com:80/login", "https://example.com/login"), ("http://example.com/a:80", "https://example.com/a:80"),
        ("http://example.com:8080/", "https://example.com:8080/"), (" http://example.com", "https://example.com"),
        ("http://8.8.8.8/", "https://8.8.8.8/"), ("http://172.32.0.1", "https://172.32.0.1"), ("http://10.example.com", "https://10.example.com"),
    ])
    func anAddressOnTheInternetIsListedWithWhatItBecomes(address: String, secure: String) {
        let websites = found(add(address))
        #expect(websites.map(\.address) == [address] && websites.map(\.secure) == [secure])
        #expect(websites.first?.hasPort == address.contains(":8080"))
    }

    @Test(arguments: [
        "https://example.com", "example.com", "", "ftp://example.com", "http://localhost:3000", "http://app.localhost", "http://127.0.0.1",
        "http://10.0.0.1", "http://172.16.0.1", "http://172.31.255.1", "http://192.168.1.1:8080/admin", "http://169.254.1.1",
        "http://[::1]:8080", "http://[fe80::1]", "http://[fd00::1]", "http://router", "http://nas.local", "http://fritz.box.home.arpa",
    ])
    func otherAddressesAreNot(address: String) {
        #expect(found(add(address)).isEmpty)
    }

    @Test func theCheckListsEachAddressOfLoginsWithAPassword() {
        let both = add("http://a.example", "http://b.example")
        _ = add("http://c.example", password: "")
        let check = PasswordCheck(vault.credentials)
        #expect(check.insecure.map(\.login.id) == [both, both])
        #expect(check.insecure.map(\.website.address) == ["http://a.example", "http://b.example"])
    }

    @Test func aChangeKeepsTheOrderAndCanBeTakenBack() throws {
        let a = add("https://first.example", "http://example.com/a", "last.example"), b = add("http://other.example")
        let (batch, done) = vault.secure(found(a) + found(b))
        try make(batch)
        #expect(done.count == 2)
        #expect(urls(a) == ["https://first.example", "https://example.com/a", "last.example"])
        #expect(urls(b) == ["https://other.example"])
        #expect(vault[a]!.fills(on: "https://example.com") && !vault[a]!.fills(on: "http://example.com"))
        try make(vault.undo(done))
        #expect(urls(a) == ["https://first.example", "http://example.com/a", "last.example"])
        #expect(urls(b) == ["http://other.example"])
    }

    @Test func anAddressIsNotKeptTwice() throws {
        let id = add("http://example.com", "https://example.com", "http://example.com:80")
        let (batch, done) = vault.secure(found(id))
        try make(batch)
        #expect(urls(id) == ["https://example.com"] && done.count == 2)
        try make(vault.undo(done))
        #expect(urls(id) == ["http://example.com", "https://example.com", "http://example.com:80"])
    }

    @Test func whatChangedMeanwhileStays() throws {
        let id = add("http://example.com"), websites = found(id)
        let (batch, done) = vault.secure(websites)
        try make(batch)
        #expect(vault.secure(websites).0.isEmpty && vault.secure(websites).1.count == 0)
        var draft = CredentialDraft(vault[id]!)
        draft.urls.append("https://new.example")
        try vault.update(id, to: draft)
        #expect(vault.undo(done).isEmpty)
    }
}
