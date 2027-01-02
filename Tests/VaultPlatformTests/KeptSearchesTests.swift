import Foundation
import Testing
import VaultCore
@testable import VaultPlatform

@MainActor
struct KeptSearchesTests {
    private static let key = "VaultKeepKeptSearches"

    let folder = TemporaryVaultFolder()
    let defaults = TemporaryDefaults()
    let session: VaultSession
    let searches: KeptSearches

    init() async throws {
        try folder.saveExampleVault()
        session = folder.session()
        searches = KeptSearches(session: session, defaults: defaults)
        try await session.unlock(password: TemporaryVaultFolder.password)
    }

    private var texts: [String] { searches.all.map(\.text) }

    @Test func aSearchSurvivesARestartAndIsReadableOnlyWhileUnlocked() async throws {
        try searches.keep("tag:work -has:code", as: " Work, no code ")
        #expect(searches.all.map(\.name) == ["Work, no code"] && texts == ["tag:work -has:code"])
        let kept = searches.all
        session.lock()
        #expect(searches.all.isEmpty)
        #expect(throws: VaultSession.SessionError.locked) { try searches.keep("a", as: "A") }

        let next = folder.session()
        let after = KeptSearches(session: next, defaults: defaults)
        #expect(after.all.isEmpty)
        try await next.unlock(password: TemporaryVaultFolder.password)
        #expect(after.all == kept)
    }

    @Test func theSettingsHoldNeitherTheNameNorTheWords() throws {
        try searches.keep("tag:work -has:code", as: "Payroll")
        let saved = try #require(defaults.data(forKey: Self.key))
        for text in ["Payroll", "tag:work", "has:code", "name", searches.all[0].id.uuidString] {
            #expect(saved.range(of: Data(text.utf8)) == nil)
        }
    }

    @Test func aSearchOfAnotherVaultIsNoneHere() async throws {
        try searches.keep("tag:work", as: "Work")
        let other = TemporaryVaultFolder()
        let another = other.session()
        try await another.createVault(password: "another", enableBiometrics: false, kdf: TemporaryVaultFolder.kdf)
        #expect(KeptSearches(session: another, defaults: defaults).all.isEmpty)
    }

    /// One kind of local data must not pass for another.
    @Test func whatWasSealedForSomethingElseIsNotRead() throws {
        let list = try JSONEncoder().encode([KeptSearch(name: "Work", text: "tag:work")])
        defaults.set(try session.vault?.seal(list, for: "recent-items"), forKey: Self.key)
        #expect(KeptSearches(session: session, defaults: defaults).all.isEmpty)
    }

    @Test func damagedDataIsNoneAndDoesNotStandInTheWayOfANewOne() throws {
        try searches.keep("tag:work", as: "Work")
        var cut = try #require(defaults.data(forKey: Self.key))
        cut[cut.count / 2] ^= 1
        for damaged in [cut, Data(), Data("[]".utf8), try #require(try session.vault?.seal(Data("{".utf8), for: "kept-searches"))] {
            defaults.set(damaged, forKey: Self.key)
            let after = KeptSearches(session: session, defaults: defaults)
            #expect(after.all.isEmpty)
            try after.keep("bank", as: "Bank")
            #expect(after.all.map(\.name) == ["Bank"])
        }
        defaults.set("Work", forKey: Self.key)
        #expect(KeptSearches(session: session, defaults: defaults).all.isEmpty)
    }

    @Test func theTwentyFirstIsRefusedAndSoIsASecondOfOneName() throws {
        try searches.keep("a", as: "Work")
        #expect(throws: KeptSearchProblem.nameTaken) { try searches.keep("b", as: "WORK ") }
        #expect(throws: KeptSearchProblem.noName) { try searches.keep("b", as: " ") }
        for number in 2...20 { try searches.keep("a", as: "\(number)") }
        #expect(throws: KeptSearchProblem.tooMany) { try searches.keep("a", as: "21") }
        #expect(searches.all.count == 20 && searches.all[0].text == "a")
    }

    @Test func searchesAreChangedAndRemovedTogetherOrNotAtAll() throws {
        try searches.keep("a", as: "A")
        try searches.keep("b", as: "B")
        var changed = searches.all
        changed[0].name = "b"
        #expect(throws: KeptSearchProblem.nameTaken) { try searches.replaceAll(with: changed) }
        #expect(searches.all.map(\.name) == ["A", "B"])
        changed.remove(at: 1)
        try searches.replaceAll(with: changed)
        #expect(searches.all.map(\.name) == ["b"] && texts == ["a"])
        try searches.replaceAll(with: [])
        #expect(defaults.data(forKey: Self.key) == nil)
    }

    // MARK: A tag with another name

    @Test func undoOfARenamedTagBringsBackEveryWordAsItWas() throws {
        let before = ["TAG:WORK  -has:code", "-tag:\"Work\" tag:homework", "tag:job", "work"]
        for (number, text) in before.enumerated() { try searches.keep(text, as: "\(number)") }
        let renamed = try searches.renameTag("work", to: "job")
        #expect(texts == ["TAG:job  -has:code", "-tag:\"job\" tag:homework", "tag:job", "work"])
        try searches.undo(renamed)
        // The third had the new name before.
        #expect(texts.map { Array($0.utf8) } == before.map { Array($0.utf8) })
    }

    @Test func undoOfARenamedTagKeepsWhatChangedSince() throws {
        try searches.keep("tag:work", as: "A")
        try searches.keep("tag:work", as: "B")
        let renamed = try searches.renameTag("work", to: "side job")
        var changed = searches.all
        changed[0].text += " bank"
        changed.remove(at: 1)
        try searches.replaceAll(with: changed)
        try searches.undo(renamed)
        #expect(texts == ["tag:\"work\" bank"])
    }
}
