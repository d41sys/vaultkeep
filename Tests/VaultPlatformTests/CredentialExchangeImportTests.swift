import AuthenticationServices
import Foundation
import Testing
import VaultCore
@testable import VaultPlatform

/// The items are made up, as another program hands them over.
@available(macOS 26.0, iOS 26.0, *)
private func item(_ credentials: [ASImportableCredential], title: String = "Thing") -> ASImportableItem {
    ASImportableItem(id: Data([1]), created: .now, lastModified: .now, title: title, favorite: true,
                     credentials: credentials, tags: ["home"])
}

@available(macOS 26.0, iOS 26.0, *)
private func map(_ credentials: [ASImportableCredential], title: String = "Thing") -> CredentialExchangeImport.Mapping {
    var mapping = CredentialExchangeImport.Mapping(drafts: [], skippedPasskeys: 0, skippedOther: 0)
    let item = item(credentials, title: title)
    CredentialExchangeImport.map(item, as: CredentialExchangeImport.kind(of: item), into: &mapping)
    return mapping
}

@available(macOS 26.0, iOS 26.0, *)
private func field(_ value: String, _ type: ASImportableEditableField.FieldType = .string,
                   label: String? = nil) -> ASImportableEditableField {
    .init(id: nil, fieldType: type, value: value, label: label)
}

@available(macOS 26.0, iOS 26.0, *)
private func card(number: String = "4111111111111111", expiry: String = "2027-08") -> ASImportableCredential {
    .creditCard(.init(number: field(number, .concealedString), fullName: field("NGUYỄN A"), cardType: field("Visa"),
                      verificationNumber: field("032", .concealedString), pin: field("0077", .concealedString),
                      expiryDate: field(expiry, .yearMonth), validFrom: nil))
}

@Suite struct CredentialExchangeImportTests {
    @Test func aCardIsACardAndWhatHasNoPlaceIsAField() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }

        let draft = try #require(map([card(), .note(.init(content: field("blue")))]).drafts.first)

        #expect(draft == CredentialDraft(title: "Thing", notes: "blue", customFields: [.init(name: "Card type", value: "Visa")],
                                         tags: ["home"], favorite: true, kind: .card,
                                         card: CardDetails(holder: "NGUYỄN A", number: "4111111111111111", expiry: "08/2027",
                                                           code: "032", pin: "0077")))
    }

    @Test func aSecondCardAndADateThatIsNoneAreKeptAsFields() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }

        let draft = try #require(map([card(expiry: "soon"), card(number: "5555555555554444")]).drafts.first)

        #expect(draft.card.number == "4111111111111111" && draft.card.expiry.isEmpty)
        let fields = draft.customFields.map { "\($0.name)=\($0.value)" }
        #expect(fields.contains("Expiry date=soon") && fields.contains("Card number=5555555555554444"))
    }

    @Test func aNoteIsASecureNoteWithItsFields() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }

        let draft = try #require(map([.note(.init(content: field("Khoá cửa\nsố 9"))),
                                      .customFields(.init(fields: [field("12", label: "Room")]))]).drafts.first)

        #expect(draft.kind == .note && draft.notes == "Khoá cửa\nsố 9")
        #expect(draft.customFields.map(\.name) == ["Room"])
    }

    @Test func aLoginWithANoteAndACardStaysALogin() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }

        let draft = try #require(map([.basicAuthentication(.init(userName: field("bob"), password: field("pw", .concealedString))),
                                      .note(.init(content: field("n"))), card()]).drafts.first)

        #expect(draft.kind == .login && draft.username == "bob" && draft.notes == "n")
        #expect(draft.card.isEmpty)
        #expect(draft.customFields.contains { $0.value == "4111111111111111" && $0.isSecret })
    }

    @Test func importedTwiceTheyAreFoundAndAnUpdateKeepsTheOldValues() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let vault = try UnlockedVault.create(password: "pw", kdf: TemporaryVaultFolder.kdf)
        let drafts = map([card()]).drafts + map([.note(.init(content: field("n")))], title: "Note").drafts
        for draft in drafts { vault.add(try draft.cleaned()) }
        for draft in drafts { #expect(vault.duplicates(of: draft).map(\.kind) == [draft.kind]) }

        var changed = drafts[0]
        changed.card.code = "999"
        let saved = try #require(vault.duplicates(of: changed).first)
        try vault.update(saved.id, to: changed.cleaned().pasted(over: saved))

        let now = try #require(vault[saved.id])
        #expect(now.card?.code.value == "999" && now.card?.number.value == "4111111111111111")
        #expect(now.customFields.value.contains(.init(name: "Previous security code", value: "032", isSecret: true)))
    }

    /// Version 0.1 saved both as logins.
    @Test func whatVersionOneSavedAsLoginsIsFound() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let items = [item([card()], title: "Visa"), item([.note(.init(content: field("n")))], title: "Note")]
        func drafts(_ vault: UnlockedVault) -> [CredentialDraft] {
            let account = ASImportableAccount(id: Data([2]), userName: "", email: "", collections: [], items: items)
            return CredentialExchangeImport.map(
                ASExportedCredentialData(accounts: [account], formatVersion: .v1, exporterRelyingPartyIdentifier: "a.example",
                                         exporterDisplayName: "A", timestamp: .now), against: vault).drafts
        }
        let vault = try UnlockedVault.create(password: "pw", kdf: TemporaryVaultFolder.kdf)
        // A login of that name for a website is not the card.
        vault.add(CredentialDraft(title: "Visa", urls: ["https://visa.example"], password: "pw"))
        #expect(drafts(vault).map(\.kind) == [.card, .note])

        for item in items {
            var old = CredentialExchangeImport.Mapping(drafts: [], skippedPasskeys: 0, skippedOther: 0)
            CredentialExchangeImport.map(item, as: .login, into: &old)
            for draft in old.drafts { vault.add(try draft.cleaned()) }
        }
        #expect(drafts(vault).map(\.kind) == [.login, .login])
        #expect(vault.newLogins(among: drafts(vault)).isEmpty)
    }
}
