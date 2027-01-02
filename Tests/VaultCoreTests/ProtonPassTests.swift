import Foundation
import Testing
@testable import VaultCore

/// The files are written by hand with made-up data, with the names of the values in Proton's open-source apps.
@Suite struct ProtonPassTests {
    private func vault(_ name: String, _ items: [String], more: String = "") -> String {
        #"{"name":"\#(name)","description":"","display":{"icon":0,"color":0},\#(more)"items":[\#(items.joined(separator: ","))]}"#
    }

    private func file(_ vaults: [String]) -> Data {
        let vaults = vaults.enumerated().map { #""share\#($0)":\#($1)"# }.joined(separator: ",")
        return Data(#"{"version":"1.31.0","userId":"u","encrypted":false,"vaults":{\#(vaults)}}"#.utf8)
    }

    /// `content` is JSON, and `data` and `more` are JSON without the braces that goes into the data and the item.
    private func item(_ type: String, _ name: String = "Example", _ content: String = "{}", note: String = "",
                      data: String = #""extraFields":[]"#, more: String = "") -> String {
        #"{"itemId":"i","shareId":"s","state":1,"aliasEmail":null,"contentFormatVersion":7,"createTime":1600000000,"#
            + #""modifyTime":1600000001,"pinned":false,"shareCount":0,"files":[],\#(more.isEmpty ? "" : more + ",")"#
            + #""data":{"metadata":{"name":"\#(name)","note":"\#(note)","itemUuid":"x"},"type":"\#(type)","content":\#(content),\#(data)}}"#
    }

    private func preview(_ data: Data, _ saved: [Credential] = []) throws -> ImportPreview {
        try LoginImport(json: data).preview(against: saved)
    }

    private func imported(_ data: Data) throws -> [Credential] {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        vault.apply(try preview(data).batch(choices: [:]))
        return vault.items
    }

    private func only(_ item: String) throws -> Credential {
        let items = try imported(file([vault("Personal", [item])]))
        #expect(items.count == 1)
        return try #require(items.first)
    }

    private func secret(_ name: String, _ value: String) -> CustomField { .init(name: name, value: value, isSecret: true) }
    private func plain(_ name: String, _ value: String) -> CustomField { .init(name: name, value: value, isSecret: false) }

    private let login = #"{"itemEmail":"bob@mail.example","itemUsername":"bob","password":"pw","totpUri":"JBSWY3DPEHPK3PXP","#
        + #""passkeys":[],"urls":["https://mail.example"],"autofillUrls":[{"url":"https://mail.example","mode":0},"#
        + #"{"url":"https://never.example","mode":2},{"url":"https://*.example","mode":4}]}"#

    @Test func aLoginHasItsFieldsWhereTheyBelong() throws {
        let fields = #""extraFields":[{"fieldName":"plain","type":"text","data":{"content":"a"}},"#
            + #"{"fieldName":"hidden","type":"hidden","data":{"content":"b"}},"#
            + #"{"fieldName":"second","type":"totp","data":{"totpUri":"GEZDGNBVGY3TQOJQ"}},"#
            + #"{"fieldName":"day","type":"timestamp","data":{"timestamp":"2026-03-14T00:00:00.000Z"}}]"#
        let saved = try only(item("login", "Mail", login, note: #"one\ntwo"#, data: fields)
            .replacing(#""pinned":false"#, with: #""pinned":true"#))

        #expect(saved.kind == .login && saved.title.value == "Mail" && saved.notes.value == "one\ntwo" && saved.favorite.value)
        #expect(saved.username.value == "bob" && saved.password.value == "pw" && saved.totpSecret.value == "JBSWY3DPEHPK3PXP")
        #expect(saved.urls.value == ["https://mail.example"])
        #expect(saved.customFields.value == [
            plain("Email", "bob@mail.example"), plain("Website, never filled", "https://never.example"),
            plain("Website pattern", "https://*.example"), plain("plain", "a"), secret("hidden", "b"),
            secret("second", "GEZDGNBVGY3TQOJQ"), plain("day", "2026-03-14"),
        ])
        #expect(saved.tags.value.isEmpty)
    }

    @Test func anOlderFileHasOnlyTheListOfWebsites() throws {
        let saved = try only(item("login", "Shop", #"{"itemEmail":"bob@mail.example","password":"pw","urls":["https://a.example","https://b.example"]}"#))
        #expect(saved.username.value == "bob@mail.example")
        #expect(saved.urls.value == ["https://a.example", "https://b.example"] && saved.customFields.value.isEmpty)
    }

    @Test func aNoteACardAndAnAliasAreWhatTheyWere() throws {
        let note = try only(item("note", "Door", note: "the code"))
        let card = try only(item("creditCard", "Visa", #"{"cardholderName":"Bob B","cardType":2,"number":"4111111111111111","#
            + #""verificationNumber":"123","expirationDate":"2031-04","pin":"9876"}"#))
        let alias = try only(item("alias", "Shop alias").replacing(#""aliasEmail":null"#, with: #""aliasEmail":"shop.x@alias.example""#))

        #expect(note.kind == .note && note.notes.value == "the code" && note.tags.value.isEmpty)
        let values = try #require(card.card)
        #expect(card.kind == .card && card.customFields.value == [plain("Brand", "Visa")])
        #expect(values.holder.value == "Bob B" && values.number.value == "4111111111111111")
        #expect(values.expiry.value == "04/2031" && values.code.value == "123" && values.pin.value == "9876")
        #expect(alias.kind == .note && alias.tags.value == ["alias"])
        #expect(alias.customFields.value == [plain("Alias address", "shop.x@alias.example")])
    }

    @Test func otherKindsAreNotesWithAFieldForEachValue() throws {
        let sections = #""sections":[{"sectionName":"Home","sectionFields":[{"fieldName":"Code","type":"hidden","data":{"content":"1"}}]},"#
            + #"{"sectionName":"Work","sectionFields":[{"fieldName":"Code","type":"text","data":{"content":"2"}}]}]"#
        let network = try only(item("wifi", "Cafe", #"{"ssid":"cafe","password":"blue-Kettle-7","security":2,"sections":[]}"#))
        let key = try only(item("sshKey", "Server", #"{"privateKey":"-----BEGIN","publicKey":"ssh-ed25519 A","sections":[]}"#))
        let person = try only(item("identity", "Me", #"{"fullName":"Bob B","socialSecurityNumber":"12-3","city":"Hue","gender":"","#
            + #""extraWorkDetails":[{"fieldName":"Desk","type":"text","data":{"content":"4"}}],"extraSections":[]}"#))
        let own = try only(item("custom", "Gate", "{\(sections)}"))
        let later = try only(item("bank", "Later", #"{"iban":"XX1","owner":null}"#))

        #expect([network, key, person, own, later].allSatisfy { $0.kind == .note })
        #expect(WiFiNetwork(of: network)?.name == "cafe" && WiFiNetwork(of: network)?.password == "blue-Kettle-7")
        #expect(network.customFields.value.last == plain("Security", "WPA2"))
        #expect(key.customFields.value == [secret("Private key", "-----BEGIN"), plain("Public key", "ssh-ed25519 A")])
        #expect(person.customFields.value == [plain("Full name", "Bob B"), plain("City", "Hue"),
                                              secret("Social security number", "12-3"), plain("Desk", "4")])
        #expect(own.customFields.value == [secret("Home: Code", "1"), plain("Work: Code", "2")])
        #expect(later.customFields.value == [secret("iban", "XX1")])
        #expect([network, key, person, own, later].map(\.tags.value)
            == [["Wi-Fi"], ["SSH key"], ["identity"], ["custom item"], ["Proton Pass item"]])
    }

    @Test func vaultsAndFoldersAreTags() throws {
        let folders = #""folders":[{"folderId":"a","parentFolderId":null,"name":"Work"},{"folderId":"b","parentFolderId":"a","name":"Servers"},"#
            + #"{"folderId":"c","parentFolderId":"c","name":"Bare"}],"#
        let data = file([vault("Home", [item("note", "One", note: "x")]),
                         vault("Team", [item("note", "Two", note: "y", more: #""folderId":"b""#)], more: folders)])
        let items = try imported(data)
        #expect(items.map(\.tags.value) == [["Home"], ["Work/Servers", "Team"]])
    }

    @Test func whatIsNotImportedIsListed() throws {
        let data = file([vault("Personal", [
            item("login", "Keys", #"{"itemUsername":"bob","password":"pw","urls":[],"passkeys":[{"keyId":"k","content":"secret"}],"colour":"red","#
                + #""autofillUrls":[{"url":"https://a.example","mode":1}]}"#, more: #""flag":1"#),
            item("note", "Gone", note: "x").replacing(#""state":1"#, with: #""state":2"#),
            item("note", "Paper", note: "x").replacing(#""files":[]"#, with: #""files":["scan.1a2b.pdf"]"#), "7",
        ]).replacing(#""description":"""#, with: #""description":"mine""#)])
        let omitted = try preview(data).notImported(choices: [:])

        func has(_ number: Int?, _ what: Omission.What) -> Bool { omitted.contains(.init(number, what)) }
        #expect(has(1, .passkey) && has(1, .unknown("colour")) && has(1, .unknown("flag")) && has(1, .setting("Website matching")))
        #expect(has(2, .trashed) && has(3, .attachment("scan.1a2b.pdf")) && has(4, .unreadable))
        #expect(has(nil, .outsideItems("Vault “Personal”", key: nil)))
        #expect(omitted.count == 8)
        #expect(!"\(omitted)".contains("secret"))
    }

    @Test func theSameFileTwiceMakesNoDoubles() throws {
        let data = file([vault("Personal", [item("login", "Mail", login), item("note", "Door", note: "the code")])])
        let saved = try imported(data)
        #expect(try preview(data, saved).added.isEmpty)
    }

    @Test func theZIPFileIsRead() throws {
        let json = file([vault("Personal", [item("login", "Mail", login)])])
        // Proton's app packs nothing and writes the sizes after each file, which bit 3 says.
        var files: [Zip.Entry] = [.init("Proton Pass/files/scan.1a2b.pdf", Data("made up".utf8)), .init("Proton Pass/data.json", json)]
        for index in files.indices { files[index].flags = 0x808 }
        let archive = Zip.archive(files)
        let preview = try LoginImport(archive: archive).preview(against: [])
        #expect(preview.itemSource == .protonPass && preview.added.count == 1)
    }

    @Test func aFileThatCannotBeReadSaysWhy() throws {
        func refusal(_ body: () throws -> LoginImport) -> (any Error)? {
            do { _ = try body() } catch { return error }
            return nil
        }
        let encrypted = Zip.archive([.init("Proton Pass/data.pgp", Data("-----BEGIN PGP MESSAGE-----".utf8))])
        let cut = Zip.archive([.init("Proton Pass/data.json", Data(#"{"vaults":{"#.utf8))])
        let other = Zip.archive([.init("holiday.txt", Data("x".utf8))])
        #expect(refusal { try LoginImport(archive: encrypted) } as? ProtonPassFileError == .encrypted)
        #expect(refusal { try LoginImport(archive: cut) } as? ProtonPassFileError == .damaged)
        #expect(refusal { try LoginImport(archive: other) } as? OnePasswordFileError == .notAnExport)
        #expect(refusal { try LoginImport(json: file([])) } as? ProtonPassFileError == .noItems)
        #expect(refusal { try LoginImport(json: Data(#"{"encrypted":true,"vaults":{}}"#.utf8)) } as? ProtonPassFileError == .encrypted)
        #expect(LoginImport.isPGPMessage(Data("-----BEGIN PGP MESSAGE-----\n\nx".utf8)))
    }
}
