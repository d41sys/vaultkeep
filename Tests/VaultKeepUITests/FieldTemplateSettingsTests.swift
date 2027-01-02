import Foundation
import Testing
@testable import VaultCore
@testable import VaultKeepUI

/// The user's own templates, in the settings of this Mac.
@Suite struct FieldTemplateSettingsTests {
    private static let key = "VaultKeepFieldTemplates"

    /// Runs `test` with settings of its own. What it is given opens them anew, as a restart of the app does.
    private func withSettings(_ test: (() throws -> UserDefaults) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "FieldTemplateSettingsTests-\(UUID().uuidString)",
                                                                      directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "settings").path(percentEncoded: false)
        defer { UserDefaults(suiteName: path)?.removePersistentDomain(forName: path) }
        try test { try #require(UserDefaults(suiteName: path)) }
    }

    private func template(_ name: String) throws -> FieldTemplate {
        try #require(FieldTemplate(name: name, keeping: [CustomField(name: "Door code", value: "made-up door", isSecret: true),
                                                         CustomField(name: "Floor", value: "made-up floor")], kind: .note))
    }

    @Test func anOwnTemplateSurvivesARestartAndCanBeRenamedAndRemoved() throws {
        try withSettings { open in
            #expect(try open().fieldTemplates.isEmpty)
            let office = try template("Office"), boat = try template("Boat")
            try open().fieldTemplates = [office, boat]
            #expect(try open().fieldTemplates == [office, boat])

            try open().fieldTemplates[0].name = "Workshop"
            #expect(try open().fieldTemplates.map(\.name) == ["Workshop", "Boat"])
            #expect(try open().fieldTemplates[0].fields == office.fields)

            try open().fieldTemplates.removeFirst()
            #expect(try open().fieldTemplates == [boat])
        }
    }

    @Test func theSettingsHoldNoValueOfTheItem() throws {
        try withSettings { open in
            try open().fieldTemplates = [template("Office")]
            let saved = try #require(try open().data(forKey: Self.key))
            let text = String(decoding: saved, as: UTF8.self)
            #expect(text.contains("Door code") && !text.contains("made-up"))
        }
    }

    @Test(arguments: ["", "{}", "[", "null", "[1, null, \"Office\"]", #"[{"name": "Office"}]"#])
    func settingsThatCannotBeReadAreNoTemplates(damaged: String) throws {
        try withSettings { open in
            try open().set(Data(damaged.utf8), forKey: Self.key)
            #expect(try open().fieldTemplates.isEmpty)
            // And do not stand in the way of a new one.
            try open().fieldTemplates.keep(template("Office"))
            #expect(try open().fieldTemplates.map(\.name) == ["Office"])
        }
    }

    @Test func settingsOfAnotherTypeAreNoTemplates() throws {
        try withSettings { open in
            try open().set(["Office"], forKey: Self.key)
            #expect(try open().fieldTemplates.isEmpty)
        }
    }

    @Test func aDamagedTemplateDoesNotTakeTheOthersWithIt() throws {
        try withSettings { open in
            let boat = try String(decoding: JSONEncoder().encode(template("Boat")), as: UTF8.self)
            let others = [
                #"{"id": "1", "name": "Office", "kind": "spaceship", "fields": [{"name": "Floor", "isSecret": false}]}"#,
                #"{"id": "2", "name": " ", "kind": "note", "fields": [{"name": "Floor", "isSecret": false}]}"#,
                #"{"id": "3", "name": "Office", "kind": "note", "fields": []}"#,
                boat, // The same one twice.
            ]
            try open().set(Data("[\((others + [boat]).joined(separator: ","))]".utf8), forKey: Self.key)
            #expect(try open().fieldTemplates.map(\.name) == ["Boat"])
        }
    }

    /// Or a sync that changed the fields while the form was open would be undone by fields that were only looked at.
    @Test func fieldsAddedToASavedItemAndLeftEmptyChangeNothing() throws {
        let original = CredentialDraft(title: "Gym", customFields: [CustomField(name: "Door", value: "made-up 1")], kind: .note)
        var live = original
        live.customFields[0].value = "made-up 2"
        var form = original
        form.addFields(of: .membership)
        let filled = form.withoutEmptyFields(saved: original.customFields)
        #expect(try filled.cleaned().rebased(edited: filled, original: original, onto: live) == live)
    }
}
