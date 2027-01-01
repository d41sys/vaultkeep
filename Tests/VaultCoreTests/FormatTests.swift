import CryptoKit
import Foundation
import Testing
@testable import VaultCore

/// A file v0.1.1 wrote: two logins, one of them edited, and the tombstone of a third.
private func formatOneFile() throws -> Data {
    try Data(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../format-1.vaultkeep"))
}

private func makeVault() throws -> UnlockedVault { try .create(password: "pw", kdf: fastKDF()) }

@Suite struct VaultFormatTests {
    @Test func aFileOfTheLastVersionKeepsEveryValue() throws {
        let data = try formatOneFile()
        #expect(String(decoding: data, as: UTF8.self).contains("\"format\":1"))
        #expect(throws: Never.self) { try UnlockedVault.passwordKey(in: data) }

        let vault = try UnlockedVault.open(data, password: "correct horse")

        #expect(!vault.hasUnsavedChanges, "opening alone must not rewrite the file")
        #expect(vault.credentials.map(\.title.value) == ["Mail", "Ngân hàng"])
        #expect(vault.items == vault.credentials && vault.recentlyDeleted.isEmpty)
        #expect(vault.changes(since: 0).count == 3, "the tombstone stays")
        let bank = vault.credentials[1]
        #expect(CredentialDraft(bank) == CredentialDraft(
            title: "Ngân hàng", urls: ["https://bank.example", "https://app.bank.example"], username: "mai",
            password: "second", notes: "line 1\nline 2", totpSecret: "JBSWY3DPEHPK3PXP",
            customFields: [CustomField(name: "PIN", value: "1234", isSecret: true)], tags: ["money", "home"], favorite: true))
        #expect(bank.passwordHistory.map(\.password) == ["first"])

        // Two devices that each read their old file agree without a sync changing anything.
        let other = try UnlockedVault.open(data, password: "correct horse")
        #expect(vault.merge(other.changes(since: 0)).isEmpty)

        let saved = try vault.serialized()
        #expect(String(decoding: saved, as: UTF8.self).contains("\"format\":2"))
        let again = try UnlockedVault.open(saved, password: "correct horse")
        #expect(again.credentials == vault.credentials)
    }

    /// Another process with the vault open may still hold what it read from the old file.
    @Test func anOldFileIsNoChangeToAVaultOpenedFromIt() throws {
        let data = try formatOneFile()
        let vault = try UnlockedVault.open(data, password: "correct horse")
        #expect(try vault.absorb(data).isEmpty)
        #expect(!vault.hasUnsavedChanges)
    }

    /// Calling it damaged would get it replaced with a backup.
    @Test func aKindThisVersionDoesNotKnowIsOfANewerVersion() throws {
        let vault = try makeVault()
        let login = vault.add(CredentialDraft(title: "Mail"))
        var file = try JSONDecoder().decode(VaultFile.self, from: vault.serialized())
        var record = try #require(JSONSerialization.jsonObject(with: JSONEncoder.canonical.encode(login)) as? [String: Any])
        record["kind"] = "passkey"
        let key = SymmetricKey(data: vault.vaultKeyData)
        file.records[0].box = try #require(AES.GCM.seal(
            JSONSerialization.data(withJSONObject: record), using: key,
            authenticating: SealedRecord.aad(vaultID: vault.vaultID, recordID: login.id)).combined)
        let data = try JSONEncoder.canonical.encode(file)

        #expect(throws: VaultError.unsupportedFormat(3)) { try UnlockedVault.open(data, password: "pw") }
        #expect(throws: VaultError.unsupportedFormat(3)) { try vault.absorb(data) }
    }

    @Test func everyKindSurvivesSavingAndEditing() throws {
        let vault = try makeVault()
        let note = vault.add(CredentialDraft(title: "Recovery", notes: "secret text", kind: .note))
        let card = vault.add(CredentialDraft(title: "Visa").asCard(
            CardDetails(holder: "MAI TRAN", number: "4111 1111 1111 1111", expiry: "04/29", code: "123", pin: "9876")))
        var draft = CredentialDraft(card)
        draft.card.pin = "1111"
        draft.kind = .login
        try vault.update(card.id, to: draft)
        var archived = CredentialDraft(note)
        archived.archived = true
        try vault.update(note.id, to: archived)

        let again = try UnlockedVault.open(vault.serialized(), password: "pw")

        #expect(again[note.id]?.kind == .note && again[note.id]?.archived.value == true)
        #expect(again[card.id]?.kind == .card, "a kind never changes")
        #expect(again[card.id]?.card?.details == draft.card)
        #expect(again[card.id] == vault[card.id])
        #expect(again.credentials.isEmpty && again.items.count == 2)
    }

    @Test func onlyLoginsInUseAreOffered() throws {
        let vault = try makeVault()
        let url = "https://shop.example"
        let login = vault.add(CredentialDraft(title: "Shop", urls: [url], username: "mai", password: "p"))
        vault.add(CredentialDraft(title: "Shop", urls: [url], notes: url, kind: .note))
        #expect(vault.credentials(matching: url).map(\.id) == [login.id])
        #expect(vault.login(login.id, suggestedFor: url) != nil)

        var draft = CredentialDraft(login)
        draft.archived = true
        try vault.update(login.id, to: draft)
        #expect(vault.credentials(matching: url).isEmpty)
        #expect(vault.login(login.id, suggestedFor: url) == nil)
        #expect(vault.logins(offeredOn: [url]).others.isEmpty)
        // It still counts when a login is saved, or it would be there twice.
        #expect(vault.duplicates(of: CredentialDraft(urls: [url], username: "mai", password: "new")).map(\.id) == [login.id])
        #expect(vault.newLogins(among: [CredentialDraft(urls: [url], username: "mai", password: "new")]).isEmpty)
        // An update goes to the first one, which must be one in use.
        let used = vault.add(CredentialDraft(title: "Z shop", urls: [url], username: "mai", password: "p"))
        #expect(vault.duplicates(of: CredentialDraft(urls: [url], username: "mai")).map(\.id) == [used.id, login.id])
        try vault.delete(used.id)

        try vault.delete(login.id)
        #expect(vault.duplicates(of: CredentialDraft(urls: [url], username: "mai", password: "new")).isEmpty)
    }

    @Test func itemsAreDuplicatesOnlyOfTheirKind() throws {
        let vault = try makeVault()
        let note = vault.add(CredentialDraft(title: "Visa", notes: "a", kind: .note))
        let card = vault.add(CredentialDraft(title: "Visa").asCard(CardDetails(number: "4111111111111111")))
        #expect(vault.duplicates(of: CredentialDraft(title: "Visa")).isEmpty)
        #expect(vault.duplicates(of: CredentialDraft(title: "visa", kind: .note)).map(\.id) == [note.id])
        #expect(vault.duplicates(of: CredentialDraft(title: "Mine").asCard(CardDetails(number: "4111 1111-1111 1111"))).map(\.id) == [card.id])
        #expect(vault.duplicates(of: CredentialDraft(title: "Visa").asCard(CardDetails(number: "4012888888881881"))).isEmpty)
    }

    /// All of them have the same title, which must not make an import take one for the other.
    @Test func untitledNotesAreToldApartByTheirText() throws {
        let vault = try makeVault()
        let note = vault.add(try CredentialDraft(notes: "one", kind: .note).cleaned())
        #expect(vault.duplicates(of: CredentialDraft(notes: "one", tags: ["bank"], kind: .note)).map(\.id) == [note.id])
        #expect(vault.duplicates(of: CredentialDraft(notes: "two", kind: .note)).isEmpty)
        #expect(vault.newLogins(among: ["one", "two", "three", "two"].map { CredentialDraft(notes: $0, kind: .note) }) == [1, 2])
    }

    @Test func aNoteOrCardKeepsWhatOnlyALoginShowsAsFields() throws {
        let draft = CredentialDraft(urls: ["https://a.example"], username: "mai", password: "p", notes: "\n  First line \nmore",
                                    totpSecret: "JBSWY3DPEHPK3PXP", kind: .note)
        let note = try draft.cleaned()
        #expect(note.title == "Secure Note" && note.urls.isEmpty && note.password.isEmpty)
        #expect(note.customFields.map(\.value) == ["mai", "https://a.example", "p", "JBSWY3DPEHPK3PXP"])
        #expect(note.customFields.map(\.isSecret) == [false, false, true, true])
        #expect(try CredentialDraft().asCard(CardDetails(number: " 4111111111111111 ")).cleaned().title == "Visa")
        #expect(throws: DraftError.empty) { try CredentialDraft(kind: .card).cleaned() }
        #expect(throws: DraftError.empty) { try CredentialDraft(notes: " \n", kind: .note).cleaned() }
    }
}

@Suite struct RecentlyDeletedTests {
    private func pair() throws -> (UnlockedVault, UnlockedVault, UUID) {
        let a = try makeVault(), b = UnlockedVault.join(a.identity)
        let login = a.add(CredentialDraft(title: "Mail", username: "me", password: "one"))
        b.merge(a.changes(since: 0))
        return (a, b, login.id)
    }

    private func sync(_ x: UnlockedVault, _ y: UnlockedVault) {
        let fromX = x.changes(since: 0), fromY = y.changes(since: 0)
        y.merge(fromX); x.merge(fromY)
    }

    private func edit(_ v: UnlockedVault, _ id: UUID, _ change: (inout CredentialDraft) -> Void) throws {
        var d = CredentialDraft(try #require(v[id])); change(&d); try v.update(id, to: d)
    }

    private let later = Date.now.addingTimeInterval(31 * 86_400)

    @Test func whatIsPutBackIsWhole() throws {
        let (a, _, id) = try pair()
        try edit(a, id) { $0.password = "two" }
        let before = try #require(a[id])
        try a.delete(id)
        #expect(a[id] == nil && a.items.isEmpty && a.recentlyDeleted.map(\.id) == [id])
        #expect(throws: VaultError.unknownRecord(id)) { try a.update(id, to: CredentialDraft(title: "x")) }

        let again = try UnlockedVault.open(a.serialized(), password: "pw")
        try again.restore(id)

        #expect(CredentialDraft(try #require(again[id])) == CredentialDraft(before))
        #expect(again[id]?.passwordHistory == before.passwordHistory)
        #expect(again[id]?.deleted == before.deleted, "it keeps the date it was added")
        #expect(throws: VaultError.unknownRecord(id)) { try again.restore(id) }
    }

    @Test func itIsRemovedAfterThirtyDaysAndNotBefore() throws {
        let (a, b, id) = try pair()
        try a.delete(id)
        sync(a, b)
        #expect(!a.removeExpired(at: .now.addingTimeInterval(29 * 86_400)))
        #expect(a.removeExpired(at: later))
        #expect(b.removeExpired(at: later))
        #expect(!a.removeExpired(at: later))
        #expect(a.recentlyDeleted.isEmpty && a[id] == nil)
        #expect(a.changes(since: 0) == b.changes(since: 0), "every device makes the same record")
        #expect(a.changes(since: 0).allSatisfy { $0.password.value.isEmpty && $0.title.value.isEmpty && $0.passwordHistory.isEmpty })
    }

    /// One device lets go of an item that another has put back: it must come back whole, whoever syncs first.
    @Test(arguments: [false, true])
    func puttingBackWinsOverTheRemovalThatCameByItself(deviceBFirst: Bool) throws {
        let (a, b, id) = try pair()
        try a.delete(id)
        sync(a, b)
        try b.restore(id)
        try edit(b, id) { $0.password = "two" }
        #expect(a.removeExpired(at: later))

        if deviceBFirst { sync(b, a) } else { sync(a, b) }

        #expect(a[id] == b[id])
        #expect(a[id]?.password.value == "two" && a[id]?.title.value == "Mail")
        #expect(a[id]?.passwordHistory.map(\.password) == ["one"])
        // And can be deleted again, like any other.
        try a.delete(id)
        sync(a, b)
        #expect(b.recentlyDeleted.map(\.id) == [id] && b.recentlyDeleted[0].password.value == "two")
    }

    /// The edit was made on a device that had not heard of the deletion. Nobody decided to lose it, so it must be there
    /// whoever that device meets first, also once the item is put back.
    @Test(arguments: [false, true], [false, true])
    func anEditTheRemovalNeverSawIsNotLost(meetsTheRemovalFirst: Bool, isBeforeIt: Bool) throws {
        let (a, b, id) = try pair()
        let c = UnlockedVault.join(a.identity)
        c.merge(a.changes(since: 0))
        if isBeforeIt { try edit(c, id) { $0.password = "two" } }
        usleep(2000)
        try a.delete(id)
        sync(a, b)
        usleep(2000)
        if !isBeforeIt { try edit(c, id) { $0.password = "two" } }
        try b.restore(id)
        #expect(a.removeExpired(at: later))

        for other in meetsTheRemovalFirst ? [a, b] : [b, a] { sync(c, other) }
        sync(a, b)

        for device in [a, b, c] {
            #expect(device[id]?.password.value == "two")
            #expect(device[id]?.passwordHistory.map(\.password) == ["one"])
        }
        #expect(a[id] == b[id] && b[id] == c[id])
    }

    /// An edit made later than the deletion keeps the item, and the order of meeting does not matter.
    @Test(arguments: [false, true])
    func anItemEditedAfterItWasDeletedElsewhereStays(removedFirst: Bool) throws {
        let (a, b, id) = try pair()
        try a.delete(id)
        usleep(2000)
        try edit(b, id) { $0.password = "two" }
        if removedFirst { #expect(a.removeExpired(at: later)) }
        sync(a, b)
        #expect(!a.removeExpired(at: later) && !b.removeExpired(at: later))
        #expect(a[id] == b[id] && a[id]?.password.value == "two" && a.recentlyDeleted.isEmpty)
        #expect(a.credentials.map(\.id) == [id])
        // And can be deleted again.
        try a.delete(id)
        #expect(a.recentlyDeleted.map(\.id) == [id])
    }

    /// B put it back after A had removed it for good, and deleted it again: that is a new 30 days.
    @Test func whatWasPutBackAfterTheRemovalIsKeptWhenDeletedAgain() throws {
        let (a, b, id) = try pair()
        try a.delete(id)
        sync(a, b)
        a.remove([id])
        usleep(2000)
        try b.restore(id)
        try edit(b, id) { $0.password = "two" }
        try b.delete(id)
        sync(a, b)
        #expect(a.recentlyDeleted == b.recentlyDeleted && a.recentlyDeleted.map(\.password.value) == ["two"])
        #expect(a.removeExpired(at: later))
        sync(a, b)
        #expect(a.changes(since: 0) == b.changes(since: 0) && b.recentlyDeleted.isEmpty)
    }

    /// The user's removal is not forgotten when the same item also ran out of time on another device.
    @Test func aRemovalByTheUserOutlastsOneByTime() throws {
        let (a, b, id) = try pair()
        let c = UnlockedVault.join(a.identity)
        c.merge(a.changes(since: 0))
        try a.delete(id)
        a.remove([id])
        try edit(c, id) { $0.password = "two" }
        try b.delete(id)
        #expect(b.removeExpired(at: later))
        sync(a, b)
        sync(a, c)
        sync(b, c)
        for device in [a, b, c] { #expect(device.items.isEmpty && device.recentlyDeleted.isEmpty) }
        #expect(a.changes(since: 0) == c.changes(since: 0))
    }

    /// The same without anyone putting it back: a deletion made after the edit still counts, so the item does not come
    /// back into use.
    @Test func anEditFromBeforeTheDeletionDoesNotUndoIt() throws {
        let (a, b, id) = try pair()
        try edit(b, id) { $0.notes = "new" }
        usleep(2000)
        try a.delete(id)
        #expect(a.removeExpired(at: later))
        sync(a, b)
        #expect(a.items.isEmpty && b.items.isEmpty)
        #expect(a.recentlyDeleted.map(\.notes.value) == ["new"] && a.recentlyDeleted == b.recentlyDeleted)
        #expect(a.merge(b.changes(since: 0)).isEmpty && b.merge(a.changes(since: 0)).isEmpty)
        #expect(b.removeExpired(at: later))
        sync(a, b)
        #expect(a.recentlyDeleted.isEmpty && a.changes(since: 0) == b.changes(since: 0))
    }

    /// B deletes what A has already removed for good. That is no wish to have it back.
    @Test func deletingAfterwardsDoesNotBringBackWhatWasRemovedForGood() throws {
        let (a, b, id) = try pair()
        try a.delete(id)
        a.remove([id])
        try edit(b, id) { $0.notes = "new" }
        try b.delete(id)
        sync(a, b)
        #expect(a.recentlyDeleted.isEmpty && b.recentlyDeleted.isEmpty)
        #expect(a.items.isEmpty && b.items.isEmpty)
    }

    /// Put back and deleted again on B, its 30 days start anew, whatever A still counts from.
    @Test func anItemDeletedAnewKeepsItsNewTime() throws {
        let (a, b, id) = try pair()
        try a.delete(id)
        sync(a, b)
        try b.restore(id)
        try b.delete(id)
        #expect(a.removeExpired(at: later))
        sync(a, b)
        #expect(a.recentlyDeleted.map(\.password.value) == ["one"] && b.recentlyDeleted == a.recentlyDeleted)
    }

    @Test func removingForGoodWinsOverWhatWasBeforeIt() throws {
        let (a, b, id) = try pair()
        try a.delete(id)
        sync(a, b)
        try b.restore(id)
        a.merge(b.changes(since: 0))
        try a.delete(id)
        a.remove([id])
        sync(a, b)
        #expect(b[id] == nil && b.recentlyDeleted.isEmpty)
        #expect(b.changes(since: 0).allSatisfy { $0.password.value.isEmpty })
        // Only what is in Recently Deleted can be removed.
        let kept = a.add(CredentialDraft(title: "Kept"))
        a.remove([kept.id])
        #expect(a[kept.id] != nil)
    }

    /// Three devices make random changes and syncs; once everyone has met everyone, all hold the same.
    @Test func devicesAgreeInWhateverOrderTheyMeet() throws {
        var random = SeededGenerator(seed: 20_270_101)
        for _ in 0..<300 {
            let a = try makeVault()
            let devices = [a, UnlockedVault.join(a.identity), UnlockedVault.join(a.identity)]
            let id = a.add(CredentialDraft(title: "T", password: "0").asCard(CardDetails(number: "0"))).id
            for device in devices.dropFirst() { device.merge(a.changes(since: 0)) }
            for step in 1...14 {
                let device = devices.randomElement(using: &random)!
                switch Int.random(in: 0..<7, using: &random) {
                case 0, 1: if device[id] != nil { try edit(device, id) { $0.password = "\(step)"; $0.card.number = "\(step)" } }
                case 2: if device[id] != nil { try device.delete(id) }
                case 3: if !device.recentlyDeleted.isEmpty { try device.restore(id) }
                case 4: _ = device.removeExpired(at: later)
                case 5: if step.isMultiple(of: 5) { device.remove([id]) }
                default: sync(device, devices.randomElement(using: &random)!)
                }
            }
            for _ in 0..<2 { sync(devices[0], devices[1]); sync(devices[1], devices[2]); sync(devices[0], devices[2]) }
            let records = devices.map { $0.changes(since: 0) }
            #expect(records[0] == records[1] && records[1] == records[2])
            let record = records[0][0]
            #expect(record.isRemoved == record.title.value.isEmpty, "only what is removed is empty")
            #expect(!devices[0].merge(records[1]).contains(id))
        }
    }
}

@Suite struct CardNumberTests {
    @Test(arguments: [
        ("4111 1111 1111 1111", CardNumber.Brand.visa, true), ("5555-5555-5555-4444", .mastercard, true),
        ("2223003122003222", .mastercard, true), ("378282246310005", .americanExpress, true),
        ("6011111111111117", .discover, true), ("3530111333300000", .jcb, true), ("30569309025904", .dinersClub, true),
        ("6200000000000005", .unionPay, true), ("4111111111111112", .visa, false),
    ])
    func tellsTheBrandAndTheCheckDigit(number: String, brand: CardNumber.Brand, isPlausible: Bool) {
        #expect(CardNumber(number).brand == brand)
        #expect(CardNumber(number).isPlausible == isPlausible)
    }

    @Test func textThatIsNoNumberHasNoBrand() {
        for text in ["", "4abc", "４１１１", "1234"] {
            #expect(CardNumber(text).brand == nil && !CardNumber(text).isPlausible)
        }
        #expect(CardNumber("378282246310005").grouped == "3782 822463 10005")
        #expect(CardNumber("4111-1111 11111111").grouped == "4111 1111 1111 1111")
        #expect(CardNumber("4111111111111111").lastDigits == "1111" && CardNumber("12345").lastDigits.isEmpty)
        #expect(CardNumber("in the safe, PIN 4321").lastDigits.isEmpty)
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private extension CredentialDraft {
    func asCard(_ details: CardDetails) -> CredentialDraft {
        var draft = self
        draft.kind = .card
        draft.card = details
        return draft
    }
}
