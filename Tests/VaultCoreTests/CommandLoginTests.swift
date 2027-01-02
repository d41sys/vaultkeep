import Foundation
import Testing
@testable import VaultCore

@Suite struct CommandLoginTests {
    /// `vaultkeep list` prints these without asking.
    @Test func noPasswordInAnAddressIsListed() {
        let login = Credential(id: UUID(), draft: CredentialDraft(title: "A", urls: ["https://ada:hunter2@example.com/x"], username: "ada"),
                               stamp: Stamp(millis: 1, counter: 0, node: UUID()))
        let urls = CommandLogin(login).urls
        #expect(urls.count == 1 && !urls[0].contains("hunter2") && urls[0].contains("example.com"))
    }
}
