import Foundation
import Testing
import VaultCore

@Suite(.timeLimit(.minutes(1))) struct FieldUsageTests {
    /// None gets as far as looking for the app, which would end with 10.
    @Test(arguments: [
        ["edit", "Bank", "--stdin"], ["edit", "Bank", "--visible"], ["edit", "Bank", "--field", "", "--stdin"],
        ["edit", "Bank", "--field", "password", "--stdin"], ["edit", "Bank", "--remove-field", "notes"],
        ["edit", "Bank", "--field", "A", "--fields-stdin"], ["edit", "Bank", "--field", "A", "--stdin", "--password-stdin"],
        ["edit", "Bank", "--remove-field", "A", "--remove-field", "custom:A"], ["edit", "Bank", "--field", "A", "--remove-field", "A", "--stdin"],
        ["edit", "Bank", "--fields-stdin"], ["add", "--title", "X", "--generate", "--fields-stdin", "--notes-stdin"],
    ])
    func whatCannotBeMeantIsWrongUsage(arguments: [String]) async throws {
        let result = try await vaultkeep(arguments, input: Data("value-secret".utf8))
        #expect(result.exitCode == 64)
        #expect(result.output.isEmpty)
        #expect(!result.errorText.contains("value-secret"))
    }

    @Test(arguments: ["[]", #"{"A":"b"}"#, #"[{"name":"A"}]"#, #"[{"name":" ","value":"b"}]"#, #"[{"name":"A","value":"b"},{"name":"A","value":"c"}]"#])
    func onlyAListOfFieldsIsTaken(json: String) async throws {
        let result = try await vaultkeep(["edit", "Bank", "--fields-stdin"], input: Data(json.utf8))
        #expect(result.exitCode == 64)
    }
}

#if DEBUG
@Suite(.timeLimit(.minutes(1))) @MainActor struct FieldTests {
    private func fields(of title: String, in app: RunningApp) throws -> [CustomField] {
        try #require(app.session.vault?.items.first { $0.title.value == title }).customFields.value
    }

    private func run(_ app: RunningApp, _ arguments: [String], input: String = "") async throws -> CLIResult {
        try await app.vaultkeep(arguments, input: Data(input.utf8))
    }

    @Test func aValueComesBackTheSameAndTheOtherFieldsStay() async throws {
        let app = try await appWithSampleLogins()
        let value = "two \"lines\"\n\tand 'quotes' \\ é\n"

        let result = try await run(app, ["edit", "Bank", "--field", "PIN", "--stdin", "--visible"], input: value + "\n")

        #expect(result.exitCode == 0)
        #expect(!result.errorText.contains("quotes"))
        #expect(app.asked.last?.action == "Change the custom field “PIN” of the login “Bank”")
        #expect(try fields(of: "Bank", in: app) == [CustomField(name: "PIN", value: value, isSecret: true),
                                                    CustomField(name: "Branch", value: "Main St")])
        #expect(try await app.vaultkeep("get", "Bank", "--field", "custom:PIN").text == value + "\n")
        #expect(try await run(app, ["edit", "Bank", "--field", "PIN", "--stdin"], input: value + "\n").errorText.contains("Nothing was changed"))
    }

    @Test func aNewFieldIsSecretUnlessItIsToBeShown() async throws {
        let app = try await appWithSampleLogins()
        #expect(try await run(app, ["edit", "Bank", "--field", "custom:password", "--stdin"], input: "a").exitCode == 0)
        #expect(try await run(app, ["edit", "Bank", "--field", "Region", "--stdin", "--visible"], input: "eu").exitCode == 0)
        #expect(try fields(of: "Bank", in: app).suffix(2) == [CustomField(name: "password", value: "a", isSecret: true),
                                                              CustomField(name: "Region", value: "eu")])
    }

    @Test func severalFieldsComeAsJSONAndOneIsRemoved() async throws {
        let app = try await appWithSampleLogins()
        let json = #"[{"name":"Branch","value":"High St","secret":true},{"name":"Key","value":"k"},{"name":"Region","value":"eu","secret":false}]"#

        let result = try await run(app, ["edit", "Bank", "--fields-stdin", "--remove-field", "PIN"], input: json)

        #expect(result.exitCode == 0)
        #expect(app.asked.last?.action == "Change the custom field “Branch”, custom field “Key” and custom field “Region” of the login “Bank”, "
            + "and remove the custom field “PIN”")
        #expect(try fields(of: "Bank", in: app) == [CustomField(name: "Branch", value: "High St"), CustomField(name: "Key", value: "k", isSecret: true),
                                                    CustomField(name: "Region", value: "eu")])
    }

    @Test func whatGetPrintsCanBeGivenToEdit() async throws {
        let app = try await appWithSampleLogins()
        struct Shown: Decodable { var custom: [NewField] }
        let shown = try await app.vaultkeep("get", "Bank", "--reveal", "--json")
        let custom = try JSONEncoder().encode(JSONDecoder().decode(Shown.self, from: shown.output).custom)

        #expect(try await app.vaultkeep(["edit", "Mail", "--username", "ann@example.com", "--fields-stdin"], input: custom).exitCode == 0)
        #expect(try fields(of: "Mail", in: app) == fields(of: "Bank", in: app))
    }

    @Test(arguments: [(["Bank", "--remove-field", "Nothing"], 13), (["Mail", "--username", "bob", "--remove-field", "Key"], 14),
                      (["Mail", "--username", "bob", "--field", "Key", "--stdin"], 14)] as [([String], Int32)])
    func aFieldThatIsMissingOrNotClearChangesNothing(arguments: [String], code: Int32) async throws {
        let app = try await appWithSampleLogins()
        let before = try #require(app.session.vault).items

        let result = try await run(app, ["edit"] + arguments + ["--tag", "new"], input: "value")

        #expect(result.exitCode == code)
        #expect(app.session.vault?.items == before)
    }

    @Test func everyKindOfItemTakesFields() async throws {
        let app = try await appWithSampleLogins()
        #expect(try await run(app, ["add", "--title", "Shop", "--generate", "--field", "Key", "--stdin"], input: "k").exitCode == 0)
        #expect(app.asked.last?.action == "Add the login “Shop”, with the custom field “Key”")
        try app.session.add(CredentialDraft(title: "Door", notes: "text", kind: .note))
        try app.session.add(CredentialDraft(title: "Visa", kind: .card, card: CardDetails(number: "4111 1111 1111 1111")))
        for (title, kind) in [("Door", "note"), ("Visa", "card")] {
            #expect(try await run(app, ["edit", title, "--kind", kind, "--field", "Key", "--stdin"], input: "k").exitCode == 0)
            #expect(try await run(app, ["edit", title, "--kind", kind, "--remove-field", "Key"]).exitCode == 0)
            #expect(try fields(of: title, in: app).isEmpty)
        }
        #expect(try fields(of: "Shop", in: app) == [CustomField(name: "Key", value: "k", isSecret: true)])
    }

    @Test func moreFieldsThanThePromptCanNameAreRefused() async throws {
        let app = try await appWithSampleLogins()
        let many = try JSONEncoder().encode((0..<40).map { NewField(name: "a field with a fairly long name, number \($0)", value: "x") })
        let result = try await app.vaultkeep(["edit", "Bank", "--fields-stdin"], input: many)
        #expect(result.exitCode == 64)
        #expect(app.asked.isEmpty)
        #expect(try fields(of: "Bank", in: app).count == 2)
    }
}
#endif
