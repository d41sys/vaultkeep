import Testing
import VaultCore
import VaultPlatform

/// What the menu bar asks of the main window, which may not be open yet.
@MainActor
@Suite struct MainWindowRequestsTests {
    let folder = TemporaryVaultFolder()

    private func unlocked() async throws -> (VaultSession, MainWindowRequests) {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        return (session, MainWindowRequests(session: session))
    }

    @Test(arguments: [MainWindowRequest.newLogin, .newNote, .newCard, .newWithFields(.passport), .findItems, .paste, .importFile,
                     .exportFile(.csv), .exportFile(.keePass), .saveCopy, .manageTags, .search("bank")])
    func aRequestWaitsForTheWindowAndIsCarriedOutOnce(_ request: MainWindowRequest) async throws {
        let (_, requests) = try await unlocked()

        requests.make(request)

        #expect(requests.take() == request)
        #expect(requests.take() == nil)
    }

    @Test func nothingIsAskedForWhileTheVaultIsLocked() async throws {
        let (session, requests) = try await unlocked()
        session.lock()

        requests.make(.newLogin)
        try await session.unlock(password: TemporaryVaultFolder.password)

        #expect(requests.count == 0)
        #expect(requests.take() == nil)
    }

    @Test func aLockDropsARequestForGood() async throws {
        let (session, requests) = try await unlocked()
        requests.make(.importFile)

        session.lock()
        try await session.unlock(password: TemporaryVaultFolder.password)

        #expect(requests.take() == nil)
    }

    /// To unlock the vault there. It is not a request that the window would carry out afterwards.
    @Test func theWindowAloneCanBeAskedForWhileTheVaultIsLocked() async throws {
        let (session, requests) = try await unlocked()
        session.lock()
        #expect(!requests.takeWindow())

        requests.showWindow()

        #expect(requests.count == 1)
        #expect(requests.takeWindow())
        #expect(!requests.takeWindow())
        try await session.unlock(password: TemporaryVaultFolder.password)
        #expect(requests.take() == nil)
    }

    @Test func theSameRequestAgainIsToldApart() async throws {
        let (_, requests) = try await unlocked()

        requests.make(.paste)
        let first = requests.count
        requests.make(.paste)

        #expect(requests.count != first)
    }
}
