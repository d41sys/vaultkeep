import Foundation
import Testing
@testable import VaultCore

/// The names of the fields of a passport, a server and the like, ready to fill in.
@Suite struct FieldTemplateTests {
    private func vault() throws -> UnlockedVault {
        try UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: randomBytes(16)))
    }

    private func names(_ draft: CredentialDraft) -> [String] { draft.customFields.map(\.name) }

    @Test func aPassportIsMadeWithoutTypingAName() throws {
        var draft = CredentialDraft(.passport)
        #expect(draft.kind == .note && draft.title == "Passport")
        #expect(names(draft).contains("Expiry date") && draft.customFields.allSatisfy { $0.value.isEmpty })
        for (name, value) in [("Passport number", "made-up 1"), ("Nationality", "Vietnamese")] {
            let index = try #require(draft.customFields.firstIndex { $0.name == name })
            draft.customFields[index].value = value
        }

        let saved = try vault().add(draft.withoutEmptyFields(saved: []).cleaned())

        #expect(saved.kind == .note && saved.title.value == "Passport")
        #expect(saved.customFields.value == [CustomField(name: "Passport number", value: "made-up 1", isSecret: true),
                                             CustomField(name: "Nationality", value: "Vietnamese")])
    }

    @Test(arguments: FieldTemplate.builtIn)
    func aBuiltInTemplateHasSecretFieldsAndNoNameTwice(template: FieldTemplate) {
        var draft = CredentialDraft(template)
        #expect(draft.customFields.contains { $0.isSecret })
        #expect(draft.addFields(of: template) == 0)
        // Nothing is left out because two of its own names are the same.
        var note = CredentialDraft(kind: .note)
        #expect(note.addFields(of: template) == template.fields.count)
    }

    @Test func builtInTemplatesAreToldApart() {
        #expect(Set(FieldTemplate.builtIn.map(\.id)).count == 8)
        #expect(FieldTemplate.builtIn.haveOwnNames)
    }

    @Test func theSameFieldsAreNotAddedTwice() {
        var draft = CredentialDraft(title: "Trip", customFields: [CustomField(name: " passport NUMBER ", value: "made-up 1")], kind: .note)
        #expect(draft.addFields(of: .passport) == FieldTemplate.passport.fields.count - 1)
        // What was there stays as it was, also where the template would hide it.
        #expect(draft.customFields[0] == CustomField(name: " passport NUMBER ", value: "made-up 1"))
        let once = draft
        #expect(draft.addFields(of: .passport) == 0)
        #expect(draft == once)
        // The two have names in common.
        draft.addFields(of: .identityCard)
        #expect(names(draft).filter { $0 == "Date of birth" }.count == 1 && names(draft).contains("Identity number"))
    }

    @Test func aServerInALoginUsesTheUsernameAndPasswordOfTheLogin() {
        let login = CredentialDraft(.server)
        #expect(login.kind == .login)
        #expect(names(login) == ["Host", "Port", "Administrator password", "Hosting provider"])
        var note = CredentialDraft(kind: .note)
        note.addFields(of: .server)
        #expect(note.customFields.contains(CustomField(name: "Password", value: "", isSecret: true)))
    }

    // MARK: Empty fields

    @Test func aFieldSavedEmptyBeforeStaysAndANewOneDoesNot() {
        let saved = [CustomField(name: "Locker", value: ""), CustomField(name: "Door", value: "made-up 2")]
        var draft = CredentialDraft(title: "Gym", customFields: saved, kind: .note)
        draft.addFields(of: .membership)
        #expect(draft.withoutEmptyFields(saved: saved).customFields == saved)
        draft.customFields[1].value = ""
        #expect(draft.withoutEmptyFields(saved: saved).customFields == [saved[0]])
    }

    // MARK: Own templates

    @Test func anOwnTemplateHoldsNoValueOfTheItem() throws {
        let item = CredentialDraft(title: "made-up title", urls: ["https://made-up.example"], username: "made-up user", password: "made-up password",
                                   notes: "made-up notes", customFields: [
            CustomField(name: " Door code ", value: "made-up door", isSecret: true), CustomField(name: "Floor", value: "made-up floor"),
            CustomField(name: "floor", value: "made-up again"), CustomField(name: " ", value: "made-up nameless"),
        ], tags: ["made-up tag"])
        let template = try #require(FieldTemplate(name: " Office ", keeping: item.customFields, kind: item.kind))
        #expect(template.name == "Office" && template.kind == .login)
        #expect(template.fields == [.init("Door code", isSecret: true), .init("Floor")])
        let kept = try String(decoding: JSONEncoder().encode(template), as: UTF8.self)
        #expect(kept.contains("Door code") && !kept.contains("made-up"))
        #expect(CredentialDraft(template).customFields.allSatisfy { $0.value.isEmpty })
    }

    @Test func aTemplateNeedsANameAndANamedField() {
        #expect(FieldTemplate(name: " ", keeping: [CustomField(name: "Floor", value: "")], kind: .note) == nil)
        #expect(FieldTemplate(name: "Office", keeping: [CustomField(name: "", value: "made-up")], kind: .note) == nil)
        #expect(FieldTemplate(name: "Office", keeping: [], kind: .note) == nil)
    }

    @Test func aTemplateTakesThePlaceOfOneWithItsName() throws {
        func template(_ name: String, _ field: String) throws -> FieldTemplate {
            try #require(FieldTemplate(name: name, keeping: [CustomField(name: field, value: "")], kind: .note))
        }
        var own = try [template("Office", "Floor"), template("Boat", "Berth")]
        try own.keep(template("OFFICE", "Room"))
        #expect(own.map(\.name) == ["OFFICE", "Boat"] && own[0].fields == [.init("Room")])
        #expect(own.haveOwnNames)
        own[1].name = "office "
        #expect(!own.haveOwnNames)
        own[1].name = " "
        #expect(!own.haveOwnNames)
    }
}
