import Foundation
import Testing
import VaultCore

#if DEBUG
@Suite(.timeLimit(.minutes(1))) @MainActor struct AWSCredentialTests {
    private func app(_ drafts: CredentialDraft...) async throws -> RunningApp {
        let app = try RunningApp()
        app.turnOnAccess()
        try await app.createVault()
        for draft in drafts { try app.session.add(draft) }
        app.user = .allows
        return app
    }

    private struct Answer: Decodable, Equatable {
        var Version = 1
        var AccessKeyId: String
        var SecretAccessKey: String
    }

    private let secret = "wJalr/XUtn+FEMI/K7=secret"

    @Test func theKeyIsTheUsernameAndPasswordOrTheFieldsOfThatName() async throws {
        let app = try await app(
            CredentialDraft(title: "Plain", username: "AKIAPLAIN", password: secret),
            CredentialDraft(title: "Fields", username: "ada@example.com", password: "console-secret", customFields: [
                CustomField(name: "Access Key ID", value: "AKIAFIELD"), CustomField(name: "AWS_SECRET_ACCESS_KEY", value: secret, isSecret: true),
            ]))
        for (title, id) in [("plain", "AKIAPLAIN"), ("Fields", "AKIAFIELD")] {
            let result = try await app.vaultkeep("aws-credential", title)
            #expect(result.exitCode == 0)
            #expect(try JSONDecoder().decode(Answer.self, from: result.output) == Answer(AccessKeyId: id, SecretAccessKey: secret))
            #expect(!result.errorText.contains("secret"))
        }
        #expect(app.asked.count == 1)
    }

    @Test func oneQuestionFromTheDockIsOneApproval() async throws {
        let app = try await app(CredentialDraft(title: "Plain", username: "AKIAPLAIN", password: secret))
        app.caller = RunningApp.terminal(1)
        #expect(try await app.vaultkeep("aws-credential", "Plain").exitCode == 0)
        #expect(app.asked.map(\.action) == ["Give a command the AWS access key in the login “Plain”"])
    }

    @Test func twoFieldsForOnePartGiveNothing() async throws {
        let app = try await app(CredentialDraft(title: "Two", username: "AKIA", password: secret, customFields: [
            CustomField(name: "access key id", value: "AKIA1"), CustomField(name: "AWS_ACCESS_KEY_ID", value: "AKIA2"),
        ]))
        let result = try await app.vaultkeep("aws-credential", "Two")
        #expect(result.exitCode == 14 && result.output.isEmpty)
    }

    @Test func aMissingPartIsNamedAndNothingIsPrinted() async throws {
        let app = try await app(CredentialDraft(title: "No id", password: secret), CredentialDraft(title: "No secret", username: "AKIA"))
        for (title, part) in [("No id", "no access key id"), ("No secret", "no secret access key")] {
            let result = try await app.vaultkeep("aws-credential", title)
            #expect(result.exitCode == 13 && result.output.isEmpty)
            #expect(result.errorText.contains(part) && !result.errorText.contains("XUtn"))
        }
    }

    @Test func aTerminalShowsNoSecret() async throws {
        let app = try await app(CredentialDraft(title: "Plain", username: "AKIAPLAIN", password: secret))
        let result = try await vaultkeep(["aws-credential", "Plain"], socket: app.socket, standardOutput: .terminal)
        #expect(result.exitCode == 64 && result.output.isEmpty)
        #expect(result.errorText.contains("credential_process"))
        #expect(app.asked.isEmpty)
    }

    @Test func aLockedVaultIsAnError() async throws {
        let app = try await app(CredentialDraft(title: "Plain", username: "AKIAPLAIN", password: secret))
        app.session.lock()
        let result = try await app.vaultkeep("aws-credential", "Plain")
        #expect(result.exitCode == 11 && result.output.isEmpty && !result.errorText.isEmpty)
    }
}
#endif
