import Foundation
import Testing
@testable import VaultCore

/// The files are written by hand with made-up data, in the shape of the samples in Bitwarden's help pages.
@Suite struct BitwardenTests {
    private func file(_ items: [String], folders: String = "", top: String = "") -> Data {
        Data(#"{"encrypted":false,\#(top)"folders":[\#(folders)],"items":[\#(items.joined(separator: ","))]}"#.utf8)
    }

    /// `more` is JSON without the braces.
    private func item(_ type: Int, _ name: String = "Example", _ more: String = "") -> String {
        #"{"revisionDate":"2024-02-02T00:00:00.000Z","creationDate":"2020-09-13T12:26:40.000Z","#
            + #""deletedDate":null,"id":"i","organizationId":null,"type":\#(type),"reprompt":0,"name":"\#(name)","#
            + #""collectionIds":null\#(more.isEmpty ? "" : ",")\#(more)}"#
    }

    private func preview(_ items: [String], folders: String = "", _ saved: [Credential] = []) throws -> ImportPreview {
        try LoginImport(bitwarden: file(items, folders: folders)).preview(against: saved)
    }

    private func imported(_ items: [String], folders: String = "") throws -> UnlockedVault {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        vault.apply(try preview(items, folders: folders).batch(choices: [:]))
        return vault
    }

    private func only(_ line: String, folders: String = "") throws -> Credential {
        let vault = try imported([line], folders: folders)
        #expect(vault.items.count == 1)
        return try #require(vault.items.first)
    }

    private func omitted(_ items: [String], folders: String = "") throws -> [Omission] {
        try preview(items, folders: folders).notImported(choices: [:])
    }

    private func secret(_ name: String, _ value: String) -> CustomField { .init(name: name, value: value, isSecret: true) }
    private func plain(_ name: String, _ value: String) -> CustomField { .init(name: name, value: value, isSecret: false) }

    private var login: String {
        item(1, "Mail", #""folderId":"f1","favorite":true,"notes":"one\ntwo","#
            + #""passwordHistory":[{"lastUsedDate":"2021-01-07T06:13:20.000Z","password":"first"},"#
            + #"{"lastUsedDate":"2021-05-03T00:00:00.1234567Z","password":"second"}],"#
            + #""fields":[{"name":"plain","value":"a","type":0,"linkedId":null},{"name":"hidden","value":"b","type":1},"#
            + #"{"name":"ticked","value":"true","type":2},{"name":"user","value":null,"type":3,"linkedId":100}],"#
            + #""login":{"uris":[{"match":null,"uri":"https://mail.example"},{"match":3,"uri":"https://other.example/in"}],"#
            + #""username":"bob","password":"pw","totp":"JBSWY3DPEHPK3PXP"}"#)
    }

    private var card: String {
        item(3, "Visa", #""card":{"cardholderName":"Bob B","brand":"Visa","number":"4111111111111111","expMonth":"4","#
            + #""expYear":"2031","code":"123"}"#)
    }

    @Test func aLoginHasItsFieldsWhereTheyBelong() throws {
        let login = try only(login, folders: #"{"id":"f1","name":"Social/Work"}"#)

        #expect(login.title.value == "Mail" && login.notes.value == "one\ntwo" && login.favorite.value)
        #expect(login.urls.value == ["https://mail.example", "https://other.example/in"])
        #expect(login.username.value == "bob" && login.password.value == "pw")
        #expect(login.totpSecret.value == "JBSWY3DPEHPK3PXP")
        #expect(login.tags.value == ["Social/Work"])
        #expect(login.customFields.value == [plain("plain", "a"), secret("hidden", "b"), plain("ticked", "true")])
        #expect(login.passwordHistory.map(\.password) == ["second", "first"])
        #expect(login.passwordHistory.map(\.stamp.millis) == [1_610_000_000_000, 1_600_000_000_000])
    }

    @Test func aNoteAndACardAreWhatTheyWere() throws {
        let note = try only(item(2, "Door", #""notes":"the code","secureNote":{"type":0}"#))
        let card = try only(card)

        #expect(note.kind == .note && note.title.value == "Door" && note.notes.value == "the code")
        #expect(note.customFields.value.isEmpty && note.tags.value.isEmpty)
        #expect(card.kind == .card && card.customFields.value == [plain("Brand", "Visa")])
        let values = try #require(card.card)
        #expect(values.holder.value == "Bob B" && values.number.value == "4111111111111111")
        #expect(values.expiry.value == "04/2031" && values.code.value == "123")
    }

    @Test func aCardWithoutAFullDateKeepsWhatItHas() throws {
        let card = try only(item(3, "Old", #""card":{"number":"4111111111111111","expMonth":"13","expYear":"2031","code":null}"#))

        #expect(card.card?.expiry.value == "")
        #expect(card.customFields.value == [plain("Expiry month", "13"), plain("Expiry year", "2031")])
    }

    @Test func anIdentityIsANoteWithAFieldForEachValue() throws {
        let note = try only(item(4, "Me", #""identity":{"firstName":"Bob","address2":null,"city":"Hue","ssn":"12-3","#
            + #""passportNumber":"P1","licenseNumber":""}"#))

        #expect(note.kind == .note && note.tags.value == ["identity"])
        #expect(note.customFields.value == [plain("First name", "Bob"), plain("City", "Hue"),
                                            secret("Social security number", "12-3"), secret("Passport number", "P1")])
    }

    @Test func anSSHKeyAndAnUnknownKindLoseNothing() throws {
        let key = try only(item(5, "Server", #""sshKey":{"privateKey":"-----BEGIN","publicKey":"ssh-ed25519 A","keyFingerprint":"SHA256:x"}"#))
        let new = try only(item(9, "Later", #""bankAccount":{"iban":"XX1","pin":"12","owner":null,"branch":{"city":"Hue"}}"#))

        #expect(key.kind == .note && key.tags.value == ["SSH key"])
        #expect(key.customFields.value == [secret("Private key", "-----BEGIN"), plain("Public key", "ssh-ed25519 A"),
                                           plain("Fingerprint", "SHA256:x")])
        #expect(new.kind == .note && new.tags.value == ["Bitwarden item"])
        #expect(new.customFields.value == [secret("branch", #"{"city":"Hue"}"#), secret("iban", "XX1"), secret("pin", "12")])
    }

    /// VaultKeep fills on every website of a login, so these must not become one.
    @Test func aWebsiteThatIsNeverFilledOrIsAPatternIsAField() throws {
        let login = try only(item(1, "Mail", #""login":{"uris":[{"match":5,"uri":"https://never.example"},"#
            + #"{"match":4,"uri":"^https://.*"},{"match":0,"uri":"https://mail.example"}],"username":"bob","password":"pw"}"#))

        #expect(login.urls.value == ["https://mail.example"])
        #expect(login.customFields.value == [plain("Website, never filled", "https://never.example"),
                                             plain("Website pattern", "^https://.*")])
    }

    @Test func whatIsNotImportedIsListed() throws {
        let omitted = try omitted([
            item(1, "Keys", #""reprompt":1,"colour":"red","login":{"username":"bob","password":"pw","totp":null,"#
                + #""uris":[{"match":1,"uri":"https://a.example"}],"fido2Credentials":[{"keyValue":"secret"}]}"#)
                .replacing(#""reprompt":0,"#, with: ""),
            login, item(1, "Gone", #""deletedDate":"2024-01-01T00:00:00.000Z","login":{"password":"x"}"#)
                .replacing(#""deletedDate":null,"#, with: ""), "7",
        ], folders: #"{"id":"f1","name":"Used"},{"id":"f2","name":"Bare"}"#)

        func has(_ number: Int?, _ what: Omission.What) -> Bool { omitted.contains(.init(number, what)) }
        #expect(has(1, .passkey) && has(1, .unknown("colour")) && has(1, .setting("Website matching")))
        #expect(has(1, .setting("Master password re-prompt")) && has(2, .setting("Linked field “user”")))
        #expect(has(3, .trashed) && has(4, .unreadable) && has(nil, .folder("Bare", trashed: false)))
        #expect(omitted.count == 9)
    }

    @Test func whatIsBitwardensOwnIsNotListed() throws {
        func login(_ enabled: Bool) -> String {
            item(1, "A", #""key":"2.x|y","login":{"password":"pw","httpAuthenticationEnabled":\#(enabled)}"#)
        }
        #expect(try omitted([login(false)]).isEmpty)
        #expect(try omitted([login(true)]) == [.init(1, .setting("HTTP authentication"))])
    }

    @Test func archivedItemsGoToTheArchive() throws {
        #expect(try only(item(2, "Old", #""notes":"x","archivedDate":"2026-01-01T00:00:00.000Z""#)).archived.value)
    }

    @Test func theCollectionsOfASharedVaultAreTags() throws {
        let data = file([item(1, "Shared", #""login":{"username":"bob","password":"pw"}"#)
            .replacing(#""collectionIds":null"#, with: #""collectionIds":["c1","c2"]"#)],
            top: #""collections":[{"id":"c1","organizationId":"o","name":"Team","externalId":null},{"id":"c2","name":"All"}],"#)

        let preview = try LoginImport(bitwarden: data).preview(against: [])

        #expect(preview.added.map(\.draft.tags) == [["Team", "All"]])
    }

    @Test func importingAgainAddsNothing() throws {
        let items = [login, card, item(2, "Door", #""notes":"the code""#), item(4, "Me", #""identity":{"firstName":"Bob"}"#),
                     item(1, "Steam", #""login":{"username":"bob","password":"pw","totp":"steam://ABC"}"#)]
        let folders = #"{"id":"f1","name":"Social"}"#
        let vault = try imported(items, folders: folders)
        #expect(vault.items.count == 5)

        let again = try preview(items, folders: folders, vault.items)

        #expect(again.added.isEmpty && again.conflicts.isEmpty && again.completions.isEmpty)
        #expect(again.alreadySaved.count == 5)
    }

    @Test(arguments: [
        (#"{"encrypted":true,"passwordProtected":true,"salt":"a","data":"2.x"}"#, BitwardenFileError.encrypted),
        (#"{"encrypted":true,"folders":[],"items":[{"name":"2.x|y"}]}"#, .encrypted),
        (#"{"encrypted":false,"items":[{"type":1,"na"#, .damaged), ("", .damaged),
        (#"{"name":"package","version":"1"}"#, .notAnExport), ("[1]", .notAnExport),
        (#"{"items":{"a":1}}"#, .notAnExport), (#"{"encrypted":false,"folders":[],"items":[]}"#, .notAnExport),
    ])
    func aFileThatCannotBeImportedIsRefused(text: String, error: BitwardenFileError) {
        #expect(throws: error) { try LoginImport(bitwarden: Data(text.utf8)) }
    }

    @Test func aFileWithTooManyItemsIsRefused() {
        let items = Array(repeating: "1", count: LoginImport.rowLimit + 1)
        #expect(throws: BitwardenFileError.tooManyItems) { try LoginImport(bitwarden: file(items)) }
    }

    /// Any value can be of another type than described: it is kept or the item is told, and nothing crashes.
    @Test(arguments: ["null", "7", "true", #""text""#, "[]", "[1]", "{}", #"{"a":[1]}"#])
    func valuesOfAnotherTypeDoNotBreakTheImport(value: String) throws {
        let keys = ["name", "notes", "favorite", "fields", "passwordHistory", "creationDate", "folderId", "collectionIds",
                    "reprompt", "login", "card", "identity", "sshKey", "secureNote", "archivedDate"]
        for type in 1...6 {
            for key in keys {
                _ = try preview([#"{"type":\#(type),"\#(key)":\#(value)}"#, item(1, "Good", #""login":{"password":"pw"}"#)])
            }
        }
        for key in ["uris", "username", "password", "totp", "fido2Credentials", "autofillOnPageLoad"] {
            _ = try preview([item(1, "x", #""login":{"\#(key)":\#(value)}"#)])
        }
        let kept = try only(item(1, "x", #""login":{"username":"bob","password":{"a":[1]}}"#))
        #expect(kept.customFields.value == [secret("Password", #"{"a":[1]}"#)])
    }

    @Test(arguments: [("{\"items\"", true), ("\u{FEFF}{\r\n  \"encrypted\"", true), ("name,url\n{\"a\"", false),
                      ("{\\rtf1", false), ("", false), ("{", false)])
    func jsonIsToldByItsStart(text: String, isJSON: Bool) {
        #expect(LoginImport.startsAsJSON(Data(text.utf8)) == isJSON)
    }
}
