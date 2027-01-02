import Foundation
import Testing
import VaultCore
@testable import VaultPlatform

@MainActor
@Suite struct CodeLinkRequestsTests {
    private static let secret = "JBSWY3DPEHPK3PXP"
    private static let other = "GEZDGNBVGY3TQOJQ"
    private let link = URL(string: "otpauth://totp/Example:alice?secret=\(secret)&issuer=Example")!
    private let folder = TemporaryVaultFolder()
    private let session: VaultSession
    private let requests: CodeLinkRequests

    init() throws {
        try folder.saveExampleVault()
        session = folder.session()
        requests = CodeLinkRequests(session: session)
    }

    private func unlock() async throws { try await session.unlock(password: TemporaryVaultFolder.password) }
    private var login: Credential { session.vault!.credentials[0] }

    private func code(of id: UUID) -> String? { session.vault?[id]?.totpSecret.value }

    private func setCode(_ secret: String) throws {
        var draft = CredentialDraft(login)
        draft.totpSecret = secret
        try session.update(login.id, to: draft)
    }

    @Test func aLockedVaultAsksToUnlockAndKeepsTheLink() async throws {
        requests.receive(link)
        #expect(requests.showsWindow)
        let pending = try #require(requests.pending)
        #expect(throws: VaultSession.SessionError.locked) { try requests.addNewLogin(pending.id) }
        #expect(requests.pending == pending)
        try await unlock()
        #expect(session.vault?.credentials.count == 1)
        #expect(requests.pending?.content == .code(try CodeSetup(link.absoluteString)))
    }

    @Test func aLinkThatCannotBeUsedMakesRoomForTheNext() throws {
        requests.receive(try #require(URL(string: "otpauth://hotp/Example:alice?secret=JBSWY3DPEHPK3PXP&counter=1")))
        guard case .refused = requests.pending?.content else { Issue.record("not refused"); return }
        requests.receive(link)
        #expect(requests.pending?.content == .code(try CodeSetup(link.absoluteString)))
        #expect(requests.askedAgainCount == 1)
    }

    @Test func nothingIsSavedUntilALoginIsChosen() async throws {
        try await unlock()
        requests.receive(link)
        #expect(session.vault?.credentials.count == 1)
        #expect(code(of: login.id) == "")
        let id = try #require(requests.pending?.id)
        #expect(try requests.add(id, to: login.id) == .saved(login.id, isOnDisk: true))
        #expect(code(of: login.id) == link.absoluteString)
        #expect(requests.pending == nil)
        #expect(try requests.add(id, to: login.id) == .gone)
        session.lock()
        try await unlock()
        #expect(code(of: login.id) == link.absoluteString)
    }

    @Test func aNewLoginTakesTheNamesFromTheLink() async throws {
        try await unlock()
        requests.receive(link)
        let outcome = try requests.addNewLogin(try #require(requests.pending?.id))
        guard case .saved(let id, true) = outcome else { Issue.record("\(outcome)"); return }
        let new = try #require(session.vault?[id])
        #expect(new.title.value == "Example")
        #expect(new.username.value == "alice")
        #expect(new.totpSecret.value == link.absoluteString)
        #expect(requests.pending == nil)
    }

    @Test func anotherCodeIsReplacedOnlyAfterAYesForThatCode() async throws {
        try await unlock()
        try setCode(Self.other)
        requests.receive(link)
        let id = try #require(requests.pending?.id)
        #expect(try requests.add(id, to: login.id) == .asksToReplace(over: Self.other))
        #expect(code(of: login.id) == Self.other)
        // Another code arrives while the question is open.
        try setCode("MFRGGZDFMZTWQ2LK")
        #expect(try requests.add(id, to: login.id, replacing: Self.other) == .asksToReplace(over: "MFRGGZDFMZTWQ2LK"))
        #expect(try requests.add(id, to: login.id, replacing: "MFRGGZDFMZTWQ2LK") == .saved(login.id, isOnDisk: true))
        #expect(code(of: login.id) == link.absoluteString)
    }

    @Test func theSameCodeNeedsNoQuestion() async throws {
        try await unlock()
        try setCode(Self.secret)
        requests.receive(link)
        #expect(try requests.add(try #require(requests.pending?.id), to: login.id) == .saved(login.id, isOnDisk: true))
    }

    @Test func aSaveThatDidNotReachTheDiskSaysSo() async throws {
        try await unlock()
        requests.receive(link)
        try folder.setWritable(false)
        #expect(try requests.add(try #require(requests.pending?.id), to: login.id) == .saved(login.id, isOnDisk: false))
    }

    @Test func aSecondLinkIsIgnoredWhileOneIsOpen() {
        requests.receive(link)
        let first = requests.pending
        requests.receive(URL(string: "otpauth://totp/Mallory?secret=\(Self.other)")!)
        #expect(requests.pending == first)
    }

    @Test func anotherClickAsksForTheWindowAgain() {
        requests.receive(link)
        #expect(requests.askedAgainCount == 0)
        requests.receive(URL(string: "otpauth://totp/Mallory?secret=\(Self.other)")!)
        #expect(requests.askedAgainCount == 1)
    }

    @Test func cancellingDropsTheLink() {
        requests.receive(link)
        requests.cancel(UUID())
        #expect(requests.pending != nil)
        requests.cancel(requests.pending!.id)
        #expect(requests.pending == nil)
        #expect(!requests.showsWindow)
    }

    @Test func aLockClosesTheWindowAndKeepsTheLinkForTheNextUnlock() async throws {
        try await unlock()
        requests.receive(link)
        session.lock()
        #expect(!requests.showsWindow)
        #expect(requests.pending != nil)
        try await unlock()
        #expect(requests.showsWindow)
    }

    @Test func aClickWhileLockedBringsBackTheLinkThatIsOpen() async throws {
        try await unlock()
        requests.receive(link)
        let first = requests.pending
        session.lock()
        requests.receive(URL(string: "otpauth://totp/Mallory?secret=\(Self.other)")!)
        #expect(requests.showsWindow)
        #expect(requests.pending == first)
    }

    @Test(arguments: [false, true]) func anOldLinkIsDroppedAlsoWhileLocked(unlocked: Bool) async throws {
        let requests = CodeLinkRequests(session: session, lifetime: .milliseconds(20))
        if unlocked { try await unlock() }
        requests.receive(link)
        if unlocked { session.lock() }
        await requests.expiry?.value
        #expect(requests.pending == nil)
    }

    @Test func aLinkThatCannotBeUsedSaysWhyAndOtherAddressesAreIgnored() {
        requests.receive(URL(string: "https://example.com")!)
        #expect(requests.pending == nil)
        requests.receive(URL(string: "otpauth://hotp/a?secret=\(Self.secret)&counter=1")!)
        #expect(requests.pending?.content == .refused(.counterBased))
    }

    @Test func onlyTheMacAppAsksForSetUpLinks() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../..")
        func schemes(_ app: String) throws -> [String] {
            let data = try Data(contentsOf: root.appending(path: "Apps/\(app)/Info.plist"))
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            let types = plist?["CFBundleURLTypes"] as? [[String: Any]] ?? []
            return types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        }
        #expect(try schemes("macOS") == ["otpauth"])
        #expect(try !schemes("iOS").contains("otpauth"))
    }

    // MARK: A window on the screen

    @Test func aCodeInTheWindowIsSavedToTheChosenLogin() async throws {
        try await unlock()
        requests.receiveScan(["https://example.com", link.absoluteString])
        let pending = try #require(requests.pending)
        #expect(pending.origin == .screen && requests.showsWindow)
        #expect(code(of: login.id) == "")
        #expect(try requests.add(pending.id, to: login.id) == .saved(login.id, isOnDisk: true))
        #expect(code(of: login.id) == link.absoluteString)
    }

    @Test func ofSeveralCodesOneIsChosenFirst() async throws {
        try await unlock()
        let second = "otpauth://totp/Other:bob?secret=\(Self.other)"
        requests.receiveScan([link.absoluteString, second])
        let id = try #require(requests.pending?.id)
        #expect(try requests.add(id, to: login.id) == .gone)
        #expect(code(of: login.id) == "")
        requests.choose(try CodeSetup("otpauth://totp/Not:shown?secret=KRSXG5DINFXGOIDP"), for: id)
        #expect(try requests.add(id, to: login.id) == .gone)
        requests.choose(try CodeSetup(second), for: id)
        #expect(try requests.add(id, to: login.id) == .saved(login.id, isOnDisk: true))
        #expect(code(of: login.id) == second)
    }

    @Test func aWindowWithoutACodeCanBeFollowedByAnother() {
        requests.receiveScan([])
        #expect(requests.pending?.content == .refused(.notACode))
        #expect(requests.mayScan() && requests.pending == nil)
        requests.receiveScan(nil)
        #expect(requests.pending?.content == .noPicture)
        requests.receiveScan([link.absoluteString])
        #expect(requests.pending?.content == .code(try! CodeSetup(link.absoluteString)))
    }

    /// A page cannot swap what the user is about to confirm, and neither can a scan.
    @Test func aWaitingCodeIsNotReplacedByAScan() throws {
        requests.receive(link)
        let pending = requests.pending
        #expect(!requests.mayScan() && requests.askedAgainCount == 1)
        requests.receiveScan(["otpauth://totp/Other:bob?secret=\(Self.other)"])
        #expect(requests.pending == pending)
    }
}
