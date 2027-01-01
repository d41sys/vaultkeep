import AuthenticationServices
import Foundation
import Testing
import VaultCore
@testable import VaultPlatform

/// The items are made up, as another program hands them over.
@available(macOS 26.0, iOS 26.0, *)
private func item(_ credentials: [ASImportableCredential], title: String = "Thing", at url: String? = nil) -> ASImportableItem {
    ASImportableItem(id: Data([1]), created: .now, lastModified: .now, title: title, favorite: true,
                     scope: url.flatMap(URL.init(string:)).map { ASImportableCredentialScope(urls: [$0]) }, credentials: credentials, tags: ["home"])
}

@available(macOS 26.0, iOS 26.0, *)
private func candidates(_ item: ASImportableItem) -> [CredentialExchangeImport.Candidate] {
    var mapping = CredentialExchangeImport.Mapping(candidates: [], skippedPasskeys: 0, skippedOther: 0)
    CredentialExchangeImport.map(item, into: &mapping)
    return mapping.candidates
}

@available(macOS 26.0, iOS 26.0, *)
private func map(_ credentials: [ASImportableCredential], title: String = "Thing") -> [CredentialDraft] {
    candidates(item(credentials, title: title)).map(\.draft)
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

        let draft = try #require(map([card(), .note(.init(content: field("blue")))]).first)

        #expect(draft == CredentialDraft(title: "Thing", notes: "blue", customFields: [.init(name: "Card type", value: "Visa")],
                                         tags: ["home"], favorite: true, kind: .card,
                                         card: CardDetails(holder: "NGUYỄN A", number: "4111111111111111", expiry: "08/2027",
                                                           code: "032", pin: "0077")))
    }

    @Test func aSecondCardAndADateThatIsNoneAreKeptAsFields() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }

        let draft = try #require(map([card(expiry: "soon"), card(number: "5555555555554444")]).first)

        #expect(draft.card.number == "4111111111111111" && draft.card.expiry.isEmpty)
        let fields = draft.customFields.map { "\($0.name)=\($0.value)" }
        #expect(fields.contains("Expiry date=soon") && fields.contains("Card number=5555555555554444"))
    }

    @Test func aNoteIsASecureNoteWithItsFields() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }

        let draft = try #require(map([.note(.init(content: field("Khoá cửa\nsố 9"))),
                                      .customFields(.init(fields: [field("12", label: "Room")]))]).first)

        #expect(draft.kind == .note && draft.notes == "Khoá cửa\nsố 9")
        #expect(draft.customFields.map(\.name) == ["Room"])
    }

    @Test func aLoginWithANoteAndACardStaysALogin() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }

        let draft = try #require(map([.basicAuthentication(.init(userName: field("bob"), password: field("pw", .concealedString))),
                                      .note(.init(content: field("n"))), card()]).first)

        #expect(draft.kind == .login && draft.username == "bob" && draft.notes == "n")
        #expect(draft.card.isEmpty)
        #expect(draft.customFields.contains { $0.value == "4111111111111111" && $0.isSecret })
    }

    @Test func importedTwiceTheyAreFoundAndAnUpdateKeepsTheOldValues() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let vault = try UnlockedVault.create(password: "pw", kdf: TemporaryVaultFolder.kdf)
        let drafts = map([card()]) + map([.note(.init(content: field("n")))], title: "Note")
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

    /// Version 0.1 saved each as a login, as it then mapped it.
    @Test func whatVersionOneSavedAsLoginsIsFound() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let found = [item([card()], title: "Visa", at: "https://visa.example"),
                     item([.note(.init(content: field("n")))], title: "Note")].flatMap(candidates)
        let vault = try UnlockedVault.create(password: "pw", kdf: TemporaryVaultFolder.kdf)
        func saved() -> [[String]] { found.map { vault.logins(madeOf: $0.asLogin!).map(\.title.value) } }
        // Logins of these names that hold other values.
        vault.add(CredentialDraft(title: "Visa", urls: ["https://visa.example"], password: "pw"))
        vault.add(CredentialDraft(title: "Note", notes: "other"))
        #expect(found.map(\.draft.kind) == [.card, .note])
        #expect(saved() == [[], []])

        vault.add(CredentialDraft(title: "Visa", urls: ["https://visa.example"], customFields: [
            .init(name: "Card number", value: "4111111111111111", isSecret: true), .init(name: "Cardholder", value: "NGUYỄN A"),
            .init(name: "Card type", value: "Visa"), .init(name: "Security code", value: "032", isSecret: true),
            .init(name: "Card PIN", value: "0077", isSecret: true), .init(name: "Expiry date", value: "2027-08"),
        ], tags: ["home"], favorite: true))
        // The user has taken the tag and the mark off since.
        vault.add(CredentialDraft(title: "Note", notes: "n"))
        #expect(saved() == [["Visa"], ["Note"]])
    }
}
