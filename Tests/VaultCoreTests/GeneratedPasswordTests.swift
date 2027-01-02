import Foundation
import Testing
@testable import VaultCore

@Suite final class GeneratedPasswordTests {
    static let password = "correct horse"
    static let kdf = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16))

    let store = VaultStore(directory: FileManager.default.temporaryDirectory
        .appending(path: "GeneratedPasswordTests-\(UUID().uuidString)", directoryHint: .isDirectory))

    deinit {
        try? setWritable(true)
        try? FileManager.default.removeItem(at: store.directory)
    }

    private func setWritable(_ writable: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500],
                                              ofItemAtPath: store.directory.path(percentEncoded: false))
    }

    private func savedVault() throws -> UnlockedVault {
        let vault = try UnlockedVault.create(password: Self.password, kdf: Self.kdf)
        try store.save(vault)
        return vault
    }

    private func opened() throws -> UnlockedVault {
        try UnlockedVault.open(store.load(), password: Self.password)
    }

    private func keep(_ password: String, in vault: UnlockedVault, site: String = "https://example.com") throws {
        try store.save(vault, adding: (password, site))
    }

    @Test func aKeptPasswordIsInTheFileWithItsSiteAndDateNewestFirst() throws {
        let vault = try savedVault()
        let before = Date()
        try keep("first", in: vault, site: "https://one.example")
        try keep("second", in: vault, site: "")

        let kept = try opened().generatedPasswords

        #expect(kept.map(\.password) == ["second", "first"])
        #expect(kept.map(\.site) == ["", "https://one.example"])
        #expect(kept.allSatisfy { abs($0.date.timeIntervalSince(before)) < 5 })
        #expect(vault.generatedPasswords == kept && !vault.hasUnsavedChanges)
        let file = String(decoding: try store.load(), as: UTF8.self)
        #expect(!file.contains("second") && !file.contains("one.example"))
    }

    @Test func onePasswordFromTheAppIsToldFromOneOfAnUnknownSite() throws {
        let vault = try savedVault()
        try store.save(vault, adding: ("000000", nil))
        try keep("from a page", in: vault, site: "")

        let kept = try opened().generatedPasswords
        #expect(kept.map(\.madeInApp) == [nil, true] && kept.map(\.site) == ["", ""])
        // As in a file from before there was a generator in the app.
        let old = #"{"id":"\#(UUID())","password":"p","site":"","stamp":\#(String(decoding: try JSONEncoder().encode(kept[0].stamp), as: UTF8.self))}"#
        #expect(try JSONDecoder().decode(GeneratedPassword.self, from: Data(old.utf8)).madeInApp == nil)
    }

    @Test func aPasswordThatCannotBeStoredIsNotKept() throws {
        let vault = try savedVault()
        try keep("stored", in: vault)
        try setWritable(false)

        #expect(throws: (any Error).self) { try keep("lost", in: vault) }

        #expect(vault.generatedPasswords.map(\.password) == ["stored"])
        #expect(!vault.hasUnsavedChanges)
        try setWritable(true)
        try store.save(vault)
        #expect(try opened().generatedPasswords.map(\.password) == ["stored"])
    }

    @Test func theNewestFiftyAreKept() throws {
        let vault = try savedVault()
        for i in 1...52 { try keep("p\(i)", in: vault) }

        #expect(try opened().generatedPasswords.map(\.password) == (3...52).reversed().map { "p\($0)" })
    }

    @Test func twoProcessesAddingLoseNeitherAndShareTheLimit() throws {
        _ = try savedVault()
        let app = try opened(), other = try opened()

        try keep("from the app", in: app)
        try keep("from the other", in: other)
        try keep("again from the app", in: app)

        // Two processes can stamp in the same millisecond, so only the set is certain here.
        #expect(Set(try opened().generatedPasswords.map(\.password))
            == ["again from the app", "from the other", "from the app"])
        for i in 1...49 { try keep("p\(i)", in: other) }
        try store.save(app)
        #expect(app.generatedPasswords.count == 50)
        #expect(app.generatedPasswords == (try opened().generatedPasswords))
    }

    /// Another process whose clock ran ahead filled the list with entries dated later than this one's clock.
    @Test func aNewPasswordIsStoredAlsoWhenTheListIsFullOfLaterDates() throws {
        _ = try savedVault()
        let ahead = try opened(), behind = try opened()
        let tomorrow = UInt64(Date().timeIntervalSince1970 * 1000) + 86_400_000
        for i in 0..<50 {
            ahead.markSaved(adding: GeneratedPassword(id: UUID(), password: "ahead\(i)", site: "",
                                                      stamp: Stamp(millis: tomorrow, counter: UInt32(i), node: UUID())))
        }
        try store.save(ahead)

        try keep("new", in: behind)

        #expect(try opened().generatedPasswords.first?.password == "new")
    }

    @Test func theyDoNotSync() throws {
        let vault = try savedVault()
        let sequence = vault.sequence
        try keep("local", in: vault)

        #expect(vault.sequence == sequence)
        #expect(vault.changes(since: 0).isEmpty)
        #expect(UnlockedVault.join(vault.identity).generatedPasswords.isEmpty)
    }

    /// A build from before the list existed rewrites the file without it; a process that holds the list puts it back.
    @Test func aFileWrittenWithoutTheListGetsItBack() throws {
        let vault = try savedVault()
        try keep("kept", in: vault)
        var file = try #require(try JSONSerialization.jsonObject(with: store.load()) as? [String: Any])
        #expect(file.removeValue(forKey: "generated") != nil)
        try JSONSerialization.data(withJSONObject: file).write(to: store.vaultURL)

        try vault.absorb(store.load())
        #expect(vault.hasUnsavedChanges)
        try store.save(vault)

        #expect(try opened().generatedPasswords.map(\.password) == ["kept"])
    }

    @Test func aBackupHasTheListItWasMadeWith() throws {
        let vault = try savedVault()
        try keep("kept", in: vault)
        let backup = try #require(try store.makeBackup(of: vault))

        let copy = try #require(try vault.openCopy(Data(contentsOf: backup.url)))

        #expect(copy.generatedPasswords.map(\.password) == ["kept"])
    }

    /// Written before the file could hold generated passwords, with the password "pw".
    @Test func aVaultFileFromBeforeTheListStillOpens() throws {
        let vault = try UnlockedVault.open(Data(Self.earlierFile.utf8), password: "pw")

        #expect(vault.credentials.map(\.title.value) == ["Kept"])
        #expect(vault.generatedPasswords.isEmpty)
        #expect(!String(decoding: try vault.serialized(), as: UTF8.self).contains("\"generated\""))
    }

    private static let earlierFile = #"""
    {"clock":{"last":{"counter":0,"millis":1798145668746,"node":"EC0104DB-813E-47FC-B4DB-C84FC1DCB405"},"node":"EC0104DB-813E-47FC-B4DB-C84FC1DCB405"},"format":1,"keyCheck":"duGLFAZwiRYyE565wE\/b3IINnwGT8YvT7CSTVw==","passwordKey":{"stamp":{"counter":0,"millis":1798145668744,"node":"EC0104DB-813E-47FC-B4DB-C84FC1DCB405"},"value":{"kdf":{"iterations":1,"memoryKiB":8,"parallelism":1,"salt":"AQEBAQEBAQEBAQEBAQEBAQ=="},"sealed":"mnYd3XhxcDlEDTy1jYVwRr\/gT0bXSA7a7SGdD\/dCuhSlTaIHEYbUq6VHPcM4l1Yv9LYeGxOEPA067sUx","tag":"f8iqXIgOgLEh\/UQSUzaEsnTD3Ekdz4wcsDb50Z\/empg="}},"records":[{"box":"VHrdNxTQv7AfrRwTy8Ma\/K3KqhDribOK3u9ikU8p3VXMdqeEcBJqlKHmQlMTwgpUHlGadgJiAiaf3LVRi8r773FeKPF7m+INPfheJclgQ5I7ssUTPSEYDgHGUUYMlMIq5qJRie9v++HlOEOSLBzbGSr9qxeBSWTPeA98Tw4o+a0Ok3iRDbYbrZS\/lVqsFpukgFh5k2kuvIifclVOyjQ25nrpEmQROEry2phE9\/ZTiftOi+bozUYLO414ot2MG7j0tLSakLBKAPo6VSCcEkA+JpI6ulnRM7JN0ORqLZwp+oyGUPR3YYR2ZWs7fr5RHJ14JdGRXZw0yGE0pdmoZFZSNO2KQs9w5eeVwOHEjlxrm++BQXF1b3L2PGti2OBx6euI1CiaJ8UTiicJt68oHwXPCUSzP4lkfWabfWWn7X9v0EGItMZJAT\/yN7cH95hsiJ6YsYk\/Z6ga3duDNseW6M0qYmXaSct30K4L9dbygmGO0x\/Bf9HD5yXpUy4hakgg2qf5mIQ1+aNtMVQXPGSiq4Z6ZchIJYf09NEde5HQC1MhWovHM2Lj3oRB3m8fPTlWo58CeV6KWLZOGCfLDjQwLxY9\/kEm2y+HG78F+t2j\/mavKtShizHqe8uuwz\/dvLk1aHaLl\/slrjWZIJbY\/uqMc1YG5inWo62eUaDG6KJQ4Wz9yHav8MUw9RjuzNZYPWWvQ0VvUZnJ7ImODWtI75ytumbLNg3no4HvO3SpqM01bDFDRtlmYtLekLxNcPsFWTJjzkzb59S4mPaF1VH2VYDaEz8t2iIzmi2AQxSdD9sSqbKegAiV2C5uOcjhrLZnCu1GNFDaRPHOze8zZIb7EbVuLZ7Wvv\/0fIoSt3xEhheXIFsuulEhbe+Ff5CzCcFVr80QHwSmgn+HSkaHrVkHOB1xlOKmqxdZsxcXyZzaMqs0C9Va\/ZtbzS9bQv+Fb0JMXNoPg3KoEBKIgDPrBoE4ljrgdTJRzah0GLMv6rwXFBHQzPBBBSWs52UzRpBL6q8cXvGqx18xW3Ar2erlM4jtOK7x27qFS9QUvlZAAZloCZ\/VHKLcrRBiXMVSFlQxwU9Fz+PvgkpE8bO5wsN5xKmvjYz4lHhmdNfy6NZWm+NzDSCBATodcu8bCjhlU46TzjC7WdTWXI1AE5CZrJpgs4G71YH2kfLj+BYa\/x3m\/XnkFf6YiIa4N4cZ6BrXmfvL0cfboxlNbhkTR3W7F\/S6xqxojhxNy+wBzaW\/HeY0rHQjnVJsUMKVPHbT6hVuZDfMk4T3hBXyE9PFGHqlhN3rfY3mrlvQYToOz0mwyZbpQ4+T+\/egciGWrUcfRF7SOgLM1OWjG7IJBizWekXuDsLp7YDW229ANKag\/aLOxcNVwy5YCsXsNAtJhHi4TavqYcjDAXSuwE6s938QEAe5qdtDcqm8\/ungd5LDrfYcdKdK8fw5OaMlHIQngLHih\/\/QHKWm4GS6aHr7lWrU\/8EM7pipfUuAOob4UcqmV3HvatXdL70zI0QVpDZOVJYFSif1jJA4EcIg3joOC2NTEga6dn3xiAPieNA8ZSuIW65Hb2pHLWrQW1skPeaIZafWHjaRfdfwEcAjQTlDVLyqtkcPbY7q\/btyGSpcchOvAX3nGXc9RYBjiELi0XDaLPb1GnW09xDnxOSoMNQpHoczJ0LyyAeUQBI=","id":"3D5F43EF-DCFC-495D-93B2-86108DBA5E30","sequence":1}],"sequence":1,"vaultID":"829586EA-EE0A-4763-B348-4304E4DE8DE3"}
    """#
}
