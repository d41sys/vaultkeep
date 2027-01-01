#if os(macOS)
import Foundation
import PDFKit
import Testing
@testable import VaultCore
@testable import VaultPlatform

@MainActor
@Suite struct EmergencySheetTests {
    private static let paper = CGSize(width: 595, height: 842)
    private let folder = TemporaryVaultFolder()
    private let session: VaultSession
    private let sheet: EmergencySheet

    init() async throws {
        try folder.saveExampleVault()
        session = folder.session()
        sheet = EmergencySheet(session: session)
        try await session.unlock(password: TemporaryVaultFolder.password)
    }

    private func open(folder: String? = nil) { sheet.open(computer: "Mai’s Mac", folder: folder, paper: Self.paper) }

    private func check(_ password: String) async {
        sheet.check(password)
        await sheet.task?.value
    }

    /// Without line breaks and spaces: where a line is broken is not the point.
    private var text: String { (sheet.document?.string ?? "").filter { !$0.isWhitespace } }
    private func shows(_ value: String) -> Bool { text.contains(value.filter { !$0.isWhitespace }) }

    @Test func theFirstPageHasNoSecretAndSaysWhereEverythingIs() {
        open(folder: "/Volumes/Backup disk/VaultKeep")
        #expect(sheet.document?.pageCount == 1)
        #expect(sheet.document?.page(at: 0)?.bounds(for: .mediaBox).size == Self.paper)
        for value in ["Mai’s Mac", session.store.vaultURL.path(percentEncoded: false), session.store.backupsURL.path(percentEncoded: false),
                      "/Volumes/Backup disk/VaultKeep", "Start from a Backup File"] {
            #expect(shows(value), "\(value)")
        }
        for value in ["secret", TemporaryVaultFolder.password, "alice", "Example"] { #expect(!text.contains(value), "\(value)") }
    }

    @Test func itemsNeedTheMasterPassword() async throws {
        let id = try #require(session.vault?.credentials.first?.id)
        open()
        sheet.toggle(id)
        await check("wrong")
        #expect(sheet.problem as? VaultError == .wrongPasswordOrCorrupted && !sheet.showsItems)
        sheet.toggle(id)
        #expect(sheet.chosen.isEmpty)
        await check(TemporaryVaultFolder.password)
        #expect(sheet.showsItems && sheet.problem == nil)
        sheet.toggle(id)
        #expect(shows("Example") && shows("alice") && shows("secret"))
        sheet.toggle(id)
        #expect(!shows("alice"))
    }

    @Test func everyFieldIsOnThePageAndALongNoteGoesOn() async throws {
        let notes = (1...150).map { "Line \($0) of the note" }.joined(separator: "\n")
        let login = try session.add(CredentialDraft(
            title: "Mail", urls: ["https://mail.example"], username: "mai@example.com", password: "0O1lI pass", notes: notes,
            totpSecret: "JBSWY3DPEHPK3PXP", customFields: [CustomField(name: "Recovery", value: "k-77", isSecret: true)]))
        let card = try session.add(CredentialDraft(title: "Visa", kind: .card, card: CardDetails(
            holder: "MAI TRAN", number: "4111 1111 1111 1111", expiry: "08/29", code: "737", pin: "0042")))
        open()
        await check(TemporaryVaultFolder.password)
        sheet.toggle(login.id)
        sheet.toggle(card.id)
        #expect(try #require(sheet.document?.pageCount) >= 3)
        for value in ["https://mail.example", "mai@example.com", "0O1lI␣pass", "JBSWY3DPEHPK3PXP", "k-77", "Line 1 of the note",
                      "Line 150 of the note", "MAI TRAN", "4111 1111 1111 1111", "08/29", "737", "0042"] {
            #expect(shows(value), "\(value)")
        }
    }

    @Test func tenItemsAreTheMost() async throws {
        for number in 1...11 { try session.add(CredentialDraft(title: "Login \(number)", password: "p")) }
        open()
        await check(TemporaryVaultFolder.password)
        for login in session.vault!.credentials { sheet.toggle(login.id) }
        #expect(sheet.chosen.count == EmergencySheet.maxItems)
    }

    @Test func aDeletedItemLeavesThePageAndALockClosesIt() async throws {
        let id = try #require(session.vault?.credentials.first?.id)
        open()
        await check(TemporaryVaultFolder.password)
        sheet.toggle(id)
        try session.delete(id)
        #expect(sheet.chosen.isEmpty && !shows("alice"))
        session.lock()
        #expect(!sheet.isOpen && !sheet.showsItems && sheet.document == nil)
        open()
        #expect(!sheet.isOpen)
    }
}
#endif
