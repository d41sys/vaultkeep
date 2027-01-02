import Foundation
import Synchronization
import Testing
import VaultCore
import VaultPlatform

/// Answers in place of api.pwnedpasswords.com: it knows the password "password" and no other. Nil is no connection.
final class BreachStub: URLProtocol {
    static let known = Mutex<String?>("1E4C9B93F3F0682250B6CF8331B7EE68FD8:42\r\n003D68EB55068C33ACE09247EE4C639306B:3\r\n")
    static let asked = Mutex<[String]>([])

    static func isolate(_ configuration: URLSessionConfiguration) { configuration.protocolClasses = [BreachStub.self] }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        Self.asked.withLock { $0.append(url.lastPathComponent) }
        guard let text = Self.known.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

#if DEBUG
private let strong = "vq7-Tundra-okapi-19-Lumen"

@MainActor
private func app(with drafts: [CredentialDraft]) async throws -> RunningApp {
    let app = try RunningApp()
    app.turnOnAccess()
    try await app.createVault()
    for draft in drafts { try app.session.add(draft) }
    app.user = .allows
    return app
}

private let flawed = [
    CredentialDraft(title: "Bank", urls: ["https://bank.test"], username: "ann", password: strong),
    CredentialDraft(title: "Mail", urls: ["http://mail.example"], username: "ann", password: strong),
    CredentialDraft(title: "Forum", urls: ["https://forum.test"], username: "bob", password: "password"),
    CredentialDraft(title: "Code", urls: ["https://github.com"], username: "ada", password: "mK4-Walrus-violet-83-Pylon"),
    CredentialDraft(title: "Empty", username: "eve"),
]

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CheckTests {
    private func lines(_ result: CLIResult) -> Set<String> { Set(result.text.split(separator: "\n").map(String.init)) }

    @Test func everyFindingIsOneLineWithoutAnyPassword() async throws {
        let app = try await app(with: flawed)
        BreachStub.asked.withLock { $0 = [] }
        let result = try await app.vaultkeep("check")
        #expect(result.exitCode == 17)
        #expect(lines(result) == [
            "reused 1\tBank\tann", "reused 1\tMail\tann", "weak\tForum\tbob\ta common password",
            "websites\tMail\tann\thttp://mail.example", "codes\tCode\tada\tgithub.com takes one-time codes",
        ])
        #expect(result.errorText.contains("Checked 4 logins with a password."))
        #expect(BreachStub.asked.withLock { $0.isEmpty })
        #expect(app.asked.last?.action == "List logins with a weak or repeated password or an unprotected website and cards that run out")

        let json = try await app.vaultkeep("check", "--json")
        #expect(json.exitCode == 17)
        #expect(!json.text.contains(strong) && !json.text.contains("Walrus"))
        let report = try JSONDecoder().decode(CheckReport.self, from: json.output)
        #expect(report.breached == nil)
        #expect(report.checked == 4)
        #expect(report.weak?.map(\.reason) == [.commonPassword])

        // It is not in the output of a vault read from its file either.
        let file = try await vaultkeep(["check", "--vault", app.vaultFile.path(percentEncoded: false), "--password-stdin"],
                                       input: Data((RunningApp.password + "\n").utf8))
        #expect(file.exitCode == 17)
        #expect(lines(file) == lines(result))
    }

    @Test func aVaultWithNothingToFindIsToldByTheExitCode() async throws {
        let app = try await app(with: [flawed[0]])
        let clean = try await app.vaultkeep("check")
        #expect(clean.exitCode == 0)
        #expect(clean.text.isEmpty)
        #expect(clean.errorText.contains("Nothing found in 1 login with a password."))
        #expect(try await app.vaultkeep("check", "--json").exitCode == 0)
    }

    /// An import can bring one in. `list` prints addresses too.
    @Test(arguments: [["check"], ["check", "--json"], ["list"], ["list", "--json"]])
    func aPasswordInAnAddressIsNotPrinted(command: [String]) async throws {
        let app = try await app(with: [CredentialDraft(title: "Mail", urls: ["http://ann:in-the-address@mail.example/x"], password: strong)])
        let result = try await app.vaultkeep(command)
        #expect(result.text.contains("…@mail.example/x") && !result.text.contains("in-the-address"))
    }

    @Test func theExitCodeIsTheSameWithNobodyToTell() async throws {
        let app = try await app(with: flawed), program = try builtExecutable().path(percentEncoded: false)
        let result = try await vaultkeep(["-c", "exec '\(program)' check 2>&-"], socket: app.socket, program: URL(filePath: "/bin/sh"))
        #expect(result.exitCode == 17 && lines(result).count == 5)
    }

    @Test func onlySomeGroupsCountForTheExitCode() async throws {
        let app = try await app(with: flawed)
        let some = try await app.vaultkeep("check", "--only", "websites, codes")
        #expect(some.exitCode == 17)
        #expect(lines(some).count == 2)
        #expect(try await app.vaultkeep("check", "--only", "nothing").exitCode == 64)
        #expect(try await app.vaultkeep("check", "--only", "breached").exitCode == 64)
        #expect(try await app.vaultkeep("check", "--only", "weak", "--breaches").exitCode == 64)

        // What the page in the app no longer lists, this does not either.
        app.defaults.codesElsewhere = [try #require(app.session.vault?.credentials.first { $0.title.value == "Code" }).id]
        #expect(try await app.vaultkeep("check", "--only", "codes").exitCode == 0)
    }

    @Test func aCardThatRunsOutIsNamedWithItsMonth() async throws {
        func card(_ title: String, _ expiry: String, number: String = "") -> CredentialDraft {
            var draft = CredentialDraft(kind: .card)
            draft.title = title
            draft.card = CardDetails(number: number, expiry: expiry)
            return draft
        }
        let year = Calendar(identifier: .gregorian).component(.year, from: .now)
        var old = card("Old", "01/2020")
        old.archived = true
        let app = try await app(with: [card("Blue", "08/2021", number: "5555 5555 5555 4444"), card("New", "08/\(year + 2)"), old])
        let result = try await app.vaultkeep("check")
        #expect(result.exitCode == 17)
        #expect(result.text == "cards\tBlue\t4444\tran out 2021-08\n")
        let json = try await app.vaultkeep("check", "--json", "--only", "cards")
        #expect(!json.text.contains("5555"))
        let report = try JSONDecoder().decode(CheckReport.self, from: json.output)
        #expect(report.cards?.map(\.reason) == [.ranOut])
        #expect(report.weak == nil)
        #expect(try await app.vaultkeep("check", "--only", "weak").exitCode == 0)
    }

    @Test func breachesAreAskedForOnlyWhenWanted() async throws {
        let app = try await app(with: flawed)
        BreachStub.asked.withLock { $0 = [] }
        let found = try await app.vaultkeep("check", "--breaches", "--only", "breached")
        #expect(found.exitCode == 17)
        #expect(found.text == "breached\tForum\tbob\tseen 42 times\n")
        // One question for each different password, with five characters of its hash.
        #expect(BreachStub.asked.withLock(\.count) == 3)
        #expect(BreachStub.asked.withLock { $0.allSatisfy { $0.count == 5 } })
        #expect(app.asked.last?.action.contains("haveibeenpwned.com") == true)

        let text = BreachStub.known.withLock { known in defer { known = nil }; return known }
        defer { BreachStub.known.withLock { $0 = text } }
        let offline = try await app.vaultkeep("check", "--breaches")
        #expect(offline.exitCode == 1)
        #expect(offline.text.isEmpty)
        #expect(offline.errorText.contains("not connected to the Internet"))
    }

    @Test func aRefusedCheckSaysNothing() async throws {
        let app = try await app(with: flawed)
        app.user = .refuses
        let refused = try await app.vaultkeep("check", "--breaches")
        #expect(refused.exitCode == 12)
        #expect(refused.text.isEmpty)
    }
}
#endif
