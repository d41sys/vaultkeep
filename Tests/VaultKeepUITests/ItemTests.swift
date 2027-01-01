import Foundation
import Testing
import VaultPlatform
@testable import VaultCore
@testable import VaultKeepUI

/// Logins, secure notes and cards side by side, in the list and in what can be done with them.
@Suite struct ItemTests {
    private static let visa = "4111111111111111"
    private let vault: UnlockedVault

    init() throws {
        vault = try UnlockedVault.create(
            password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: randomBytes(16)))
        for draft in [
            CredentialDraft(title: "Mail", urls: ["https://mail.example"], username: "linh", password: "pw",
                            totpSecret: "JBSWY3DPEHPK3PXP", tags: ["home"]),
            CredentialDraft(title: "Old Forum", username: "linh", password: "pw", tags: ["old"], archived: true),
            CredentialDraft(title: "Router", notes: "correct horse battery", tags: ["home"], favorite: true, kind: .note),
            CredentialDraft(title: "Thẻ du lịch", kind: .card,
                            card: CardDetails(holder: "TRAN THI LINH", number: "4111 1111 1111 1111", expiry: "08/29",
                                              code: "737", pin: "0042")),
            CredentialDraft(title: "Old Card", kind: .card, archived: true, card: CardDetails(number: Self.visa)),
        ] { vault.add(draft) }
    }

    private func item(_ title: String) throws -> Credential {
        try #require(vault.items.first { $0.title.value == title })
    }

    private func rows(_ filter: VaultFilter, search: String = "") -> [String] {
        VaultItem.sections(vault.items, filter: filter, order: .title, search: search).flatMap(\.items).compactMap {
            if case .login(let item) = $0 { item.title.value } else { nil }
        }
    }

    // MARK: One-time codes

    private func codes(_ search: String = "") -> [[String]] {
        LoginCode.sections(vault.items, search: search).map { $0.items.map(\.login.title.value) }
    }

    @Test func theCodesPageHasFavoritesFirstAndUnusableSecretsLast() throws {
        let code = "JBSWY3DPEHPK3PXP"
        vault.add(CredentialDraft(title: "Zoo", username: "a", password: "p", totpSecret: code, favorite: true))
        vault.add(CredentialDraft(title: "Bank", username: "linh", password: "p", totpSecret: code))
        vault.add(CredentialDraft(title: "Attic", username: "a", password: "p", totpSecret: code, archived: true))
        vault.add(CredentialDraft(title: "Alarm", username: "a", password: "p", totpSecret: "not a secret!"))

        #expect(codes() == [["Zoo"], ["Bank", "Mail"], ["Alarm"]])
        #expect(codes("linh") == [["Bank", "Mail"]])
        #expect(codes("zoo") == [["Zoo"]])
        #expect(codes("attic").isEmpty && codes("router").isEmpty)
    }

    // MARK: A copy of an item

    @Test func aCopyStartsWithTheValuesButNotTheCodeOfTheFirst() throws {
        var draft = CredentialDraft(try item("Mail"))
        draft.password = "pw2"
        try vault.update(item("Mail").id, to: draft)
        let mail = try item("Mail"), copy = CredentialDraft.copy(of: mail)
        #expect(copy.title == "Mail copy" && copy.username == "linh" && copy.password == "pw2" && copy.tags == ["home"])
        #expect(copy.urls == ["https://mail.example"] && copy.totpSecret.isEmpty)
        #expect(CredentialEditorView.leftBehind(by: mail) == "The one-time code and old passwords are not copied.")

        let added = vault.add(copy)
        #expect(added.passwordHistory.isEmpty && added.id != mail.id)
        #expect(try item("Mail") == mail)
    }

    @Test func aCopyOfACardFromTheArchiveIsInUse() throws {
        let copy = CredentialDraft.copy(of: try item("Old Card"))
        #expect(copy.kind == .card && copy.card.number == Self.visa && !copy.archived)
        #expect(CredentialEditorView.leftBehind(by: try item("Old Card")) == nil)
    }

    @Test func theTagsListCountsTheArchiveToo() {
        #expect(TagUse.all(in: vault.items) == [TagUse(tag: "home", count: 2), TagUse(tag: "old", count: 1)])
    }

    // MARK: Filter and search

    @Test func eachFilterShowsItsItemsAndOnlyTheArchiveShowsArchivedOnes() {
        #expect(rows(.all) == ["Router", "Mail", "Thẻ du lịch"])
        #expect(rows(.favorites) == ["Router"])
        #expect(rows(.kind(.login)) == ["Mail"])
        #expect(rows(.kind(.note)) == ["Router"])
        #expect(rows(.kind(.card)) == ["Thẻ du lịch"])
        #expect(rows(.archive) == ["Old Card", "Old Forum"])
        #expect(rows(.tag("home")) == ["Mail", "Router"])
        #expect(rows(.tag("old")) == [])
        #expect(VaultFilter.tags(of: vault.items) == ["home"])
    }

    @Test func theSearchFindsEveryKindAndArchivedItemsOnlyInTheArchive() {
        #expect(rows(.all, search: "linh") == ["Mail", "Thẻ du lịch"])
        #expect(rows(.all, search: "1111") == ["Thẻ du lịch"])
        #expect(rows(.all, search: "battery") == ["Router"])
        #expect(rows(.all, search: "old").isEmpty)
        #expect(rows(.archive, search: "old") == ["Old Card", "Old Forum"])
    }

    @Test func aSavedItemIsShownByTheFilterThatHasIt() throws {
        #expect(try VaultFilter.kind(.card).showing(item("Thẻ du lịch")) == .kind(.card))
        #expect(try VaultFilter.kind(.card).showing(item("Router")) == .all)
        #expect(try VaultFilter.all.showing(item("Old Card")) == .archive)
        #expect(try VaultFilter.archive.showing(item("Router")) == .all)
    }

    /// What Return works on after `removed` was deleted while it was selected.
    private func current(afterDeleting removed: VaultItem, from items: [VaultItem]) -> VaultItem.ID? {
        let selection = VaultItem.selection(afterRemoving: removed.id, from: items)
        return VaultItem.current(selection, in: items.filter { $0.id != removed.id }, saved: { _ in nil })?.id
    }

    @Test func afterADeleteTheSavedItemBesideItIsSelected() {
        let items = VaultItem.sections(vault.items, filter: .all, order: .title, search: "").flatMap(\.items)
        #expect(current(afterDeleting: items[0], from: items) == items[1].id)
        #expect(current(afterDeleting: items[2], from: items) == items[1].id)
    }

    /// Or Return would open a tool.
    @Test func afterTheOnlyItemIsDeletedNothingIsSelected() {
        let items = VaultItem.sections(vault.items, filter: .all, order: .title, search: "").flatMap(\.items)
        let withTools = [items[0]] + items[3...]
        #expect(withTools.count > 1)
        #expect(current(afterDeleting: items[0], from: withTools) == nil)
    }

    /// Or Return would copy from the first item of the list.
    @Test func afterAnArchivedItemThatStayedSelectedIsDeletedNothingIsSelected() throws {
        let archived = VaultItem.login(try item("Old Card"))
        let items = VaultItem.sections(vault.items, filter: .all, order: .title, search: "").flatMap(\.items)
        #expect(VaultItem.current(archived.id, in: items, saved: { vault[$0] })?.id == archived.id)
        #expect(current(afterDeleting: archived, from: items) == nil)
    }

    @Test func theFirstRowIsSelectedUntilTheUserMoves() {
        let items = VaultItem.sections(vault.items, filter: .all, order: .title, search: "").flatMap(\.items)
        #expect(VaultItem.current(nil, in: items, saved: { _ in nil })?.id == items[0].id)
    }

    // MARK: Rows

    @Test func aRowTellsTheKindAndNoSecret() throws {
        #expect(try item("Mail").subtitle.text == "linh")
        #expect(try item("Router").subtitle.text == "Secure Note")
        vault.add(try CredentialDraft(notes: "correct horse battery", kind: .note).cleaned())
        #expect(vault.items.allSatisfy { !($0.displayTitle + $0.subtitle.text).contains("horse") })
        #expect(try item("Thẻ du lịch").subtitle == ("Visa •••• 1111", "Visa, ending in 1111"))
    }

    @Test(arguments: [
        (CardDetails(holder: "LINH", number: "9999 9999 1234"), "•••• 1234"),
        (CardDetails(number: "378282246310005"), "Amex •••• 0005"),
        (CardDetails(holder: "LINH", number: "1234"), "LINH"),
        (CardDetails(code: "737"), "Card"),
    ])
    func aCardWithoutAUsualNumberStillSaysWhatItIs(details: CardDetails, text: String) {
        let card = vault.add(CredentialDraft(title: "Card 2", kind: .card, card: details))
        #expect(card.subtitle.text == text)
    }

    // MARK: Actions

    #if os(macOS)
    private func copies(_ item: Credential) -> [String: String] {
        Dictionary(uniqueKeysWithValues: LoginCommand.allCases.compactMap { command in
            command.source(in: item).map { (command.title(for: item), $0.value()) }
        })
    }

    @Test func whatIsCopiedAndItsNameFollowTheKind() throws {
        #expect(try copies(item("Thẻ du lịch")) == [
            "Copy Number": Self.visa, "Copy Name on Card": "TRAN THI LINH", "Copy Security Code": "737",
            "Copy Expiry Date": "08/29", "Copy PIN": "0042",
        ])
        #expect(try copies(item("Router")) == ["Copy Text": "correct horse battery"])
        #expect(try Set(copies(item("Mail")).keys) == ["Copy Password", "Copy Username", "Copy One-Time Code"])
        #expect(try copies(item("Mail"))["Copy Password"] == "pw")
    }

    @Test func archiveAndFavoriteSayWhatTheyWillDo() throws {
        #expect(try LoginCommand.toggleArchive.title(for: item("Mail")) == "Archive")
        #expect(try LoginCommand.toggleArchive.title(for: item("Old Forum")) == "Unarchive")
        #expect(try LoginCommand.toggleFavorite.title(for: item("Router")) == "Remove from Favorites")
        #expect(try LoginCommand.delete.title(for: item("Router")) == "Delete Secure Note")
    }

    /// Two menu items with one shortcut: macOS runs the first and the other never works.
    @Test func noShortcutIsUsedTwice() {
        let keys = LoginCommand.allCases.compactMap(\.shortcut) + ItemKind.allCases.map(\.newShortcut) + [
            .init("f", modifiers: .command), .init("p", modifiers: [.command, .shift]),
            .init("l", modifiers: [.command, .control]), .init(",", modifiers: .command), .init("?", modifiers: .command),
        ]
        #expect(Set(keys).count == keys.count)
    }
    #endif

    // MARK: Editing

    @Test func aCardEditedWhileASyncChangedItKeepsBothChanges() throws {
        let original = CredentialDraft(try item("Thẻ du lịch"))
        var edited = original, live = original
        edited.card.pin = "1234"
        edited.card.expiry = "09/30"
        live.card.number = "5555555555554444"
        live.card.holder = "TRAN LINH"
        live.card.code = "111"
        live.archived = true
        let merged = edited.rebased(edited: edited, original: original, onto: live)
        #expect(merged.card == CardDetails(holder: "TRAN LINH", number: "5555555555554444", expiry: "09/30", code: "111",
                                           pin: "1234"))
        #expect(merged.archived)
        #expect(merged.kind == .card)
    }

    /// Swift takes the two for the same text, so the edit could be lost at three places on its way into the vault.
    @Test func anAddressEditedToAnotherSpellingIsSaved() throws {
        let composed = "https://a.example/caf\u{E9}", combined = "https://a.example/cafe\u{301}"
        let vault = try UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1,
                                                                            salt: Data(repeating: 1, count: 16)))
        let id = vault.add(CredentialDraft(title: "Cafe", urls: [composed], username: "bob", password: "pw")).id
        let live = CredentialDraft(try #require(vault[id]))
        var edited = live
        edited.urls = [combined]
        #expect(edited.differs(from: live))
        try vault.update(id, to: edited.rebased(edited: edited, original: live, onto: live))
        #expect(vault[id]?.urls.value.hasSameBytes(as: [combined]) == true)
    }

    @Test func everyEditedValueOfACardIsSaved() throws {
        let live = CredentialDraft(try item("Thẻ du lịch"))
        var edited = live
        edited.card = CardDetails(holder: "A", number: "B", expiry: "C", code: "D", pin: "E")
        edited.archived = true
        let saved = edited.rebased(edited: edited, original: live, onto: live)
        #expect(saved.card == edited.card)
        #expect(saved.archived)
    }

    @Test(arguments: [
        ("4111111111111111", "4111 1111 1111 1111"), ("378282246310005", "3782 822463 10005"), ("41111", "4111 1"),
        ("", ""), ("see the safe", "see the safe"),
    ])
    func aNumberIsGroupedForReadingAndCopiedWithoutGaps(number: String, grouped: String) {
        #expect(CardNumberText.grouped(number) == grouped)
        #expect(CardNumberText.plain(grouped) == number)
    }

    @Test func theCaretStaysBehindTheDigitThatWasTyped() {
        // "4111" and a fifth digit, which starts a group.
        #expect(CardNumberText.caret(after: 5, in: "41112", movedTo: "4111 2") == 6)
        // A digit typed in the middle, before and after which the groups change.
        #expect(CardNumberText.caret(after: 3, in: "41911 1111", movedTo: "4191 1111 1") == 3)
        #expect(CardNumberText.caret(after: 0, in: "4111", movedTo: "4111") == 0)
        #expect(CardNumberText.caret(after: 6, in: "4111 2", movedTo: "4111") == 4)
    }

    // MARK: Recently Deleted

    @Test func theDaysLeftCountWholeDaysAndEndWithTheLastDay() throws {
        try vault.delete(item("Mail").id)
        let item = try #require(vault.recentlyDeleted.first), day = 86_400.0
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let lastDay = calendar.startOfDay(for: item.removalDate)
        func text(_ date: Date) -> String { item.daysLeftText(at: date, calendar: calendar) }
        #expect(text(item.removalDate.addingTimeInterval(-30 * day)) == "30 days left")
        #expect(text(lastDay.addingTimeInterval(-day - 1)) == "2 days left")
        #expect(text(lastDay.addingTimeInterval(-1)) == "1 day left")
        #expect(text(lastDay) == "Last day")
        #expect(text(item.removalDate) == "Last day")
        // Not removed yet because the vault was locked, and deleted on a device whose clock is ahead.
        #expect(text(item.removalDate.addingTimeInterval(3 * day)) == "Last day")
        #expect(text(item.removalDate.addingTimeInterval(-33 * day)) == "30 days left")
    }
}

/// Changes that are made without asking and can be undone.
@MainActor
@Suite struct ItemChangeTests {
    private struct NoBiometrics: BiometricKeyStoring {
        func store(_ key: Data, for vaultID: UUID) {}
        func load(for vaultID: UUID, reason: String) async throws(BiometricError) -> Data { throw .notAvailable }
        func hasKey(for vaultID: UUID) -> Bool { false }
        func delete(for vaultID: UUID) {}
    }

    /// Runs `test` with an open vault in a folder of its own that holds one card.
    private func withSession(_ test: (VaultSession, UUID) throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ItemChangeTests-\(UUID().uuidString)",
                                                                      directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = folder.appending(path: "settings").path(percentEncoded: false)
        let defaults = try #require(UserDefaults(suiteName: settings))
        defer { defaults.removePersistentDomain(forName: settings) }
        let store = VaultStore(directory: folder.appending(path: "vault", directoryHint: .isDirectory))
        let vault = try UnlockedVault.create(
            password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: randomBytes(16)))
        let id = vault.add(CredentialDraft(title: "Card", kind: .card, card: CardDetails(pin: "1"))).id
        try store.save(vault)
        let session = VaultSession(store: store, biometrics: NoBiometrics(), defaults: defaults,
                                   publishesAutoFillIdentities: false, observesSystemEvents: false)
        try await session.unlock(password: "pw")
        try test(session, id)
    }

    @Test func aDeletedItemIsInRecentlyDeletedUntilTheDeleteIsUndone() async throws {
        try await withSession { session, id in
            let change = ItemChange.delete(id)
            try change.make(in: session)
            #expect(session.vault?.items.isEmpty == true)
            #expect(session.vault?.recentlyDeleted.map(\.id) == [id])
            try change.undo(in: session)
            #expect(session.vault?[id]?.card?.details.pin == "1")
            #expect(session.vault?.recentlyDeleted.isEmpty == true)
        }
    }

    /// An edit on another device keeps an item out of Recently Deleted, and can arrive before the undo.
    @Test func undoingADeleteOfAnItemThatIsBackAlreadyIsNoError() async throws {
        try await withSession { session, id in
            let change = ItemChange.delete(id)
            try change.make(in: session)
            try session.restore(id)
            try change.undo(in: session)
            #expect(session.vault?[id] != nil)
        }
    }

    @Test func undoingAnArchiveKeepsWhatChangedSince() async throws {
        try await withSession { session, id in
            let change = ItemChange.setArchived(id, true)
            try change.make(in: session)
            var draft = CredentialDraft(try #require(session.vault?[id]))
            #expect(draft.archived)
            draft.card.pin = "2"
            try session.update(id, to: draft)
            try change.undo(in: session)
            let item = try #require(session.vault?[id])
            #expect(!item.archived.value)
            #expect(item.card?.details.pin == "2")
        }
    }

    @Test func undoIsOfferedOnce() {
        let status = VKStatus()
        var undone = 0
        status.show("Moved") { undone += 1 }
        status.performUndo()
        status.performUndo()
        #expect(undone == 1)
        #expect(status.text == nil)
        // A later message must not offer to undo the change before it.
        status.show("Moved") { undone += 1 }
        status.show("Copied number")
        #expect(status.undo == nil)
    }
}
