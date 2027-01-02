import Foundation
import Testing
import VaultCore
@testable import VaultKeepUI
@testable import VaultPlatform

@MainActor
@Suite struct PasteConversationTests {
    private let found = SmartPasteParser.Result(drafts: [CredentialDraft(username: "ada", password: "pw")], source: .rules)

    @Test func whatIsTypedStaysWhenTheClipboardIsRead() async throws {
        let conversation = PasteConversation(), found = found
        conversation.input = "user: bob"
        await conversation.read("user: ada\npass: pw") { _ in found }?.value
        #expect(conversation.input == "user: bob" && conversation.entries.count == 2)
        await conversation.read(conversation.input) { _ in found }?.value
        #expect(conversation.input.isEmpty && conversation.entries.count == 4)
    }

    @Test func whatIsBeingReadDoesNotComeBackAfterClearing() async throws {
        let conversation = PasteConversation(), found = found, (answer, done) = AsyncStream<Void>.makeStream()
        let reading = try #require(conversation.read("user: ada\npass: pw") { _ in
            for await _ in answer {}
            return found
        })
        #expect(conversation.isParsing && conversation.read("other") == nil)
        conversation.clear()
        #expect(!conversation.isParsing && conversation.entries.isEmpty)
        done.finish()
        await reading.value
        #expect(conversation.entries.isEmpty)
    }
}
