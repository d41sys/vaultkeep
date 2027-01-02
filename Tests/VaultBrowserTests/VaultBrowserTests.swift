import CryptoKit
import Foundation
import Testing
@testable import LocalTransport
@testable import VaultBrowser
@testable import VaultCore

// MARK: Fixtures

@MainActor
final class TestProvider: BrowserVaultProvider {
    var vault: UnlockedVault?
    var saves = 0
    var failsToSave = false
    var generated: [(password: String, site: String)] = []
    var copied: [String] = []
    var failsToCopy = false
    init(_ vault: UnlockedVault?) { self.vault = vault }
    func copy(_ secret: String) -> Bool {
        if failsToCopy { return false }
        copied.append(secret)
        return true
    }
    func keepGeneratedPassword(_ password: String, site: String) throws {
        if failsToSave { throw CocoaError(.fileWriteOutOfSpace) }
        generated.append((password, site))
    }
    func vaultDidChange() throws {
        if failsToSave { throw CocoaError(.fileWriteOutOfSpace) }
        vault?.markSaved()
        saves += 1
    }
}

@MainActor
struct Harness {
    let provider: TestProvider
    private(set) var service: BrowserService
    let key = Data((1...32).map { UInt8($0) })
    let clientID = "client-1"
    var now: Date

    /// A vault with an associated client and these credentials, at a fixed clock.
    init(_ drafts: [CredentialDraft] = [], locked: Bool = false,
         confirmSave: @escaping @MainActor (BrowserSaveRequest) async -> BrowserSaveDecision = { _ in .decline }) throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1,
                                                                             salt: Data(repeating: 1, count: 16)))
        for d in drafts { vault.add(d) }
        vault.markSaved()
        provider = TestProvider(locked ? nil : vault)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        self.now = now
        service = BrowserService(provider: provider,
                                 clients: [BrowserClient(id: clientID, name: "Chrome", key: key, associatedAt: now)],
                                 approveAssociation: { _ in false }, confirmSave: confirmSave, now: { now })
    }

    /// The same vault and clock behind another service.
    func with(_ service: BrowserService) -> Harness {
        var other = self
        other.service = service
        return other
    }

    func request(_ action: BrowserAction, _ payload: some Encodable, nonce: String = BrowserRequest.randomToken(byteCount: 18),
                 at date: Date? = nil) throws -> BrowserRequest {
        try BrowserRequest.signed(action, clientID: clientID, key: key, payload: payload, nonce: nonce, date: date ?? now)
    }

    func send<T: Decodable>(_ action: BrowserAction, _ payload: some Encodable, as: T.Type) async throws -> T {
        let r = try request(action, payload)
        return try await service.handle(r).result(T.self, key: key, nonce: r.nonce)
    }
}

func login(_ title: String, _ urls: [String], user: String = "alice", password: String = "secret", totp: String = "") -> CredentialDraft {
    CredentialDraft(title: title, urls: urls, username: user, password: password, totpSecret: totp)
}

/// One browser asking to be connected to a service with no clients yet. The user says yes, after `meanwhile`.
@MainActor
final class ConnectAttempt {
    private(set) var service: BrowserService!
    private(set) var prompts = 0
    private let request: BrowserRequest?
    private var task: Task<BrowserResponse, Never>?

    init(_ h: Harness, name: String = "Chrome", meanwhile: @escaping @MainActor (Task<BrowserResponse, Never>) -> Void = { _ in }) {
        request = try? Self.request(clientID: "client-002", name: name, at: h.now)
        let now = h.now
        service = BrowserService(provider: h.provider, approveAssociation: { [unowned self] _ in
            prompts += 1
            meanwhile(task!)
            return true
        }, confirmSave: { _ in .decline }, now: { now })
    }

    static func request(clientID: String, name: String = "Chrome", at date: Date) throws -> BrowserRequest {
        let key = Data(repeating: 9, count: 32)
        return try BrowserRequest.signed(.associate, clientID: clientID, key: key,
                                         payload: BrowserPayload.Associate(key: key.base64EncodedString(), name: name), date: date)
    }

    func run() async -> BrowserResponse {
        let (service, request) = (service!, request!)
        let task = Task { await service.handle(request) }
        self.task = task
        return await task.value
    }
}

// MARK: Authentication

@MainActor @Suite struct AuthenticationTests {
    @Test func macMatchesTheExtensionsSigningVector() throws {
        // Same inputs and expected values as Extensions/Chrome/tests/protocol.test.js.
        let key = Data(base64Encoded: "AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=")!
        let r = try BrowserRequest.signed(.getLogins, clientID: "client-1", key: key,
                                          payload: BrowserPayload.Logins(url: "https://example.com"),
                                          nonce: "AAAAAAAAAAAAAAAAAAAAAA", date: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(r.payload == #"{"url":"https://example.com"}"#)
        #expect(r.mac == "JH8T02rx9bisCJg+f31OybqC4+Czuaxv+kI9y/DSaVc=")
        let response = BrowserResponse.success(BrowserResult.Status(state: .unlocked), nonce: "AAAAAAAAAAAAAAAAAAAAAA", key: key)
        #expect(response.mac == "aZyLccsxWm9iGE0ABfNuMPsWt5U+jO3xzf4Q+e6SmXY=")
    }

    /// Same inputs and expected values as Extensions/Chrome/tests/protocol.test.js.
    @Test(arguments: [("client-1", Data((1...32).map { UInt8($0) }), "933817"),
                      ("client-231", Data((1...32).map { UInt8($0) }), "002526"),
                      ("client-1", Data(repeating: 7, count: 32), "717088")])
    func theConnectCodeMatchesTheExtensions(clientID: String, key: Data, code: String) {
        #expect(BrowserAssociationRequest(clientID: clientID, name: "Chrome", key: key).code == code)
    }

    @Test func associationApprovedStoresClientAndSignsWithNewKey() async throws {
        let h = try Harness()
        var prompts: [BrowserAssociationRequest] = []
        var persisted: [BrowserClient] = []
        let service = BrowserService(provider: h.provider, approveAssociation: { prompts.append($0); return true },
                                     confirmSave: { _ in .decline }, clientsDidChange: { persisted = $0 }, now: { h.now })
        let newKey = Data(repeating: 7, count: 32)
        let r = try BrowserRequest.signed(.associate, clientID: "new-client", key: newKey,
                                          payload: BrowserPayload.Associate(key: newKey.base64EncodedString(), name: "Chrome on Mac"),
                                          date: h.now)
        let result = try await service.handle(r).result(BrowserResult.Associate.self, key: newKey, nonce: r.nonce)
        #expect(result.clientID == "new-client")
        #expect(prompts == [BrowserAssociationRequest(clientID: "new-client", name: "Chrome on Mac", key: newKey)])
        #expect(persisted.map(\.id) == ["new-client"] && persisted.first?.key == newKey)

        let status = try BrowserRequest.signed(.status, clientID: "new-client", key: newKey, payload: BrowserPayload.Empty(), date: h.now)
        #expect(try await service.handle(status).result(BrowserResult.Status.self, key: newKey, nonce: status.nonce).state == .unlocked)

        // Re-associating with the same key does not prompt again.
        let again = try BrowserRequest.signed(.associate, clientID: "new-client", key: newKey,
                                              payload: BrowserPayload.Associate(key: newKey.base64EncodedString(), name: "x"), date: h.now)
        _ = try await service.handle(again).result(BrowserResult.Associate.self, key: newKey, nonce: again.nonce)
        #expect(prompts.count == 1)
    }

    @Test func associationDeniedLeavesClientUnknown() async throws {
        let h = try Harness()
        let key = Data(repeating: 9, count: 32)
        let r = try BrowserRequest.signed(.associate, clientID: "intruder", key: key,
                                          payload: BrowserPayload.Associate(key: key.base64EncodedString(), name: "Chrome"), date: h.now)
        #expect(await h.service.handle(r).error == .denied)
        let status = try BrowserRequest.signed(.status, clientID: "intruder", key: key, payload: BrowserPayload.Empty(), date: h.now)
        #expect(await h.service.handle(status).error == .unknownClient)
        #expect(h.service.clients.map(\.id) == ["client-1"])
    }

    @Test func connectingWithALockedVaultFailsAtOnce() async throws {
        let h = try Harness(locked: true)
        let connect = ConnectAttempt(h)
        #expect(await connect.run().error == .locked)
        #expect(connect.prompts == 0 && connect.service.clients.isEmpty)
    }

    /// The app can go on to say yes: the vault locked, or the browser gave up, while it was asking.
    @Test func anApprovalThatComesTooLateStoresNothing() async throws {
        let h = try Harness()
        let locked = ConnectAttempt(h) { _ in h.provider.vault = nil }
        #expect(await locked.run().error == .locked)
        #expect(locked.service.clients.isEmpty)

        h.provider.vault = try Harness().provider.vault
        let abandoned = ConnectAttempt(h) { task in task.cancel() }
        #expect(await abandoned.run().error == .denied)
        #expect(abandoned.service.clients.isEmpty)
    }

    @Test func aSecondBrowserIsBusyWhileOneIsBeingApproved() async throws {
        var reply: CheckedContinuation<Bool, Never>?
        let h = try Harness()
        let service = BrowserService(provider: h.provider, approveAssociation: { _ in await withCheckedContinuation { reply = $0 } },
                                     confirmSave: { _ in .decline }, now: { h.now })
        let first = try ConnectAttempt.request(clientID: "client-002", at: h.now)
        let second = try ConnectAttempt.request(clientID: "client-003", at: h.now)
        let waiting = Task { await service.handle(first) }
        while reply == nil { await Task.yield() }
        #expect(await service.handle(second).error == .busy)
        reply?.resume(returning: false)
        #expect(await waiting.value.error == .denied)
    }

    /// The name is shown in the prompt, where it must not add lines of its own.
    @Test(arguments: ["Chrome\nCode: 123 456", "Chrome\u{202E}", "Chrome\u{2028}x"])
    func aNameThatCouldReshapeThePromptIsRefused(name: String) async throws {
        let h = try Harness()
        let connect = ConnectAttempt(h, name: name)
        #expect(await connect.run().error == .badRequest)
        #expect(connect.prompts == 0)
    }

    @Test func rejectsBadMACStaleTimestampAndReplayedNonce() async throws {
        let h = try Harness()
        var tampered = try h.request(.getLogins, BrowserPayload.Logins(url: "https://example.com"))
        tampered.payload = #"{"url":"https://evil.com"}"#
        #expect(await h.service.handle(tampered).error == .badMAC)

        let wrongKey = try BrowserRequest.signed(.status, clientID: h.clientID, key: Data(count: 32), payload: BrowserPayload.Empty(), date: h.now)
        #expect(await h.service.handle(wrongKey).error == .badMAC)

        let old = try h.request(.status, BrowserPayload.Empty(), at: h.now.addingTimeInterval(-61))
        #expect(await h.service.handle(old).error == .staleRequest)
        let future = try h.request(.status, BrowserPayload.Empty(), at: h.now.addingTimeInterval(61))
        #expect(await h.service.handle(future).error == .staleRequest)
        let edge = try h.request(.status, BrowserPayload.Empty(), at: h.now.addingTimeInterval(-59))
        #expect(await h.service.handle(edge).error == nil)

        let once = try h.request(.status, BrowserPayload.Empty())
        #expect(await h.service.handle(once).error == nil)
        #expect(await h.service.handle(once).error == .replayedNonce)

        let unknown = try BrowserRequest.signed(.status, clientID: "someone-else", key: h.key, payload: BrowserPayload.Empty(), date: h.now)
        #expect(await h.service.handle(unknown).error == .unknownClient)
    }

    @Test func responseMACBindsToRequestNonce() async throws {
        let h = try Harness()
        let r = try h.request(.status, BrowserPayload.Empty())
        let response = await h.service.handle(r)
        #expect(throws: BrowserErrorCode.badMAC) {
            try response.result(BrowserResult.Status.self, key: h.key, nonce: "BBBBBBBBBBBBBBBBBBBBBB")
        }
    }

    @Test func malformedMessagesAreBadRequests() async throws {
        let h = try Harness()
        let garbage = await h.service.handle(message: Data("not json".utf8))
        #expect(try JSONDecoder().decode(BrowserResponse.self, from: garbage).error == .badRequest)
        var shortNonce = try h.request(.status, BrowserPayload.Empty())
        shortNonce.nonce = "abc"
        #expect(await h.service.handle(shortNonce).error == .badRequest)
    }
}

// MARK: Actions

@MainActor @Suite struct ActionTests {
    @Test func getLoginsOnlyReturnsSafeMatches() async throws {
        let h = try Harness([
            login("Bank", ["https://bank.com"], password: "b"),
            login("Legacy", ["http://old.example.org"], password: "l"),
        ])
        func titles(_ url: String) async throws -> [String] {
            try await h.send(.getLogins, BrowserPayload.Logins(url: url), as: BrowserResult.Logins.self).logins.map(\.title)
        }
        #expect(try await titles("https://bank.com/login") == ["Bank"])
        #expect(try await titles("https://www.bank.com") == ["Bank"])
        #expect(try await titles("https://secure.bank.com") == ["Bank"])
        #expect(try await titles("https://bank.com.evil.io") == [])
        #expect(try await titles("https://evilbank.com") == [])
        #expect(try await titles("http://bank.com") == [])
        #expect(try await titles("http://old.example.org") == ["Legacy"])

        let logins = try await h.send(.getLogins, BrowserPayload.Logins(url: "https://bank.com"), as: BrowserResult.Logins.self).logins
        #expect(logins.first?.username == "alice" && logins.first?.password == "b" && logins.first?.hasTOTP == false)

        let r = try h.request(.getLogins, BrowserPayload.Logins(url: "bank.com"))
        #expect(await h.service.handle(r).error == .badRequest)
    }

    @Test func onlyALoginOfThePageCountsAsUsed() async throws {
        let h = try Harness([login("GitHub", ["https://github.com"], totp: "JBSWY3DPEHPK3PXP")])
        let id = h.provider.vault!.credentials[0].id
        var used: [UUID] = []
        let listening = h.with(BrowserService(provider: h.provider, clients: h.service.clients, approveAssociation: { _ in false },
                                              confirmSave: { _ in .decline }, chooseSignIn: { $0.logins.first?.id },
                                              onUse: { used.append($0) }, now: { [now = h.now] in now }))
        _ = try await listening.send(.getLogins, BrowserPayload.Logins(url: "https://github.com"), as: BrowserResult.Logins.self)
        #expect(used.isEmpty)
        let elsewhere = try listening.request(.usedLogin, BrowserPayload.UsedLogin(id: id, url: "https://gitlab.com"))
        #expect(await listening.service.handle(elsewhere).error == .notFound)
        #expect(used.isEmpty)

        let page = "https://github.com/session"
        _ = try await listening.send(.usedLogin, BrowserPayload.UsedLogin(id: id, url: page), as: BrowserResult.Noted.self)
        #expect(used == [id])
        _ = try await listening.send(.getTOTP, BrowserPayload.TOTP(id: id, url: page), as: BrowserResult.TOTP.self)
        #expect(used == [id, id])
        _ = try await listening.send(.signIn, BrowserPayload.SignIn(url: page), as: BrowserResult.SignIn.self)
        #expect(used == [id, id, id])
    }

    @Test func getTOTPRequiresTheCredentialToMatchTheURL() async throws {
        let h = try Harness([login("GitHub", ["https://github.com"], totp: "JBSWY3DPEHPK3PXP")])
        let id = h.provider.vault!.credentials[0].id
        let expected = TOTP("JBSWY3DPEHPK3PXP")!.code(at: h.now)
        let totp = try await h.send(.getTOTP, BrowserPayload.TOTP(id: id, url: "https://github.com/session"), as: BrowserResult.TOTP.self)
        #expect(totp.code == expected)
        #expect(totp.remaining == TOTP("JBSWY3DPEHPK3PXP")!.remaining(at: h.now))
        #expect(try await h.send(.getLogins, BrowserPayload.Logins(url: "https://github.com"), as: BrowserResult.Logins.self).logins[0].hasTOTP)

        for url in ["https://github.com.evil.io", "https://gitlab.com", "http://github.com"] {
            let r = try h.request(.getTOTP, BrowserPayload.TOTP(id: id, url: url))
            #expect(await h.service.handle(r).error == .notFound, "\(url)")
        }
        let unknown = try h.request(.getTOTP, BrowserPayload.TOTP(id: UUID(), url: "https://github.com"))
        #expect(await h.service.handle(unknown).error == .notFound)
    }

    @Test func saveLoginNewSiteSavesThroughConfirmation() async throws {
        var seen: [BrowserSaveRequest] = []
        let h = try Harness { req in seen.append(req); return .save(req.draft) }
        let result = try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "https://www.shop.com:8443/signup?x=1",
                                                                          username: "bob", password: "pw1"),
                                      as: BrowserResult.SaveLogin.self)
        #expect(result.result == .saved)
        #expect(seen.count == 1 && seen[0].duplicates.isEmpty)
        #expect(seen[0].draft == CredentialDraft(title: "shop.com", urls: ["https://www.shop.com:8443"], username: "bob", password: "pw1"))
        let saved = h.provider.vault![result.id!]!
        #expect(saved.username.value == "bob" && saved.password.value == "pw1")
        #expect(h.provider.saves == 1)
    }

    @Test func saveLoginOffersDuplicatesAndUpdates() async throws {
        var seen: [BrowserSaveRequest] = []
        let h = try Harness([login("Mail", ["https://mail.com"], user: "Alice", password: "old")]) { req in
            seen.append(req)
            return .update(req.duplicates[0].id, username: "alice@mail.com", password: req.draft.password)
        }
        let id = h.provider.vault!.credentials[0].id
        let result = try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "https://login.mail.com", username: "alice",
                                                                          password: "new"), as: BrowserResult.SaveLogin.self)
        #expect(result == BrowserResult.SaveLogin(result: .updated, id: id))
        #expect(seen.first?.duplicates.map(\.id) == [id])
        let updated = h.provider.vault![id]!
        #expect(updated.username.value == "alice@mail.com")
        #expect(updated.password.value == "new" && updated.passwordHistory.map(\.password) == ["old"])
        #expect(updated.urls.value == ["https://mail.com"])
        #expect(h.provider.vault!.credentials.count == 1)
    }

    /// The page was not offered it, so the user typed the password by hand.
    @Test func savingALoginOfTheArchiveTakesItOut() async throws {
        var archived = login("Mail", ["https://mail.com"], user: "alice", password: "same")
        archived.archived = true
        let h = try Harness([archived]) { req in
            .update(req.duplicates[0].id, username: req.draft.username, password: req.draft.password)
        }
        let id = h.provider.vault!.items[0].id
        #expect(h.provider.vault!.credentials.isEmpty)
        let found = try await h.send(.getLogins, BrowserPayload.Logins(url: "https://mail.com"), as: BrowserResult.Logins.self)
        #expect(found.logins.isEmpty)

        let result = try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "https://mail.com", username: "alice", password: "same"),
                                      as: BrowserResult.SaveLogin.self)

        #expect(result == BrowserResult.SaveLogin(result: .updated, id: id))
        #expect(h.provider.vault!.credentials.map(\.id) == [id])
    }

    @Test func updateFromAnHTTPPageDoesNotAddAnHTTPAddressToAnHTTPSLogin() async throws {
        let h = try Harness([login("Mail", ["https://mail.com"], user: "alice", password: "old")]) { req in
            .update(req.duplicates[0].id, username: req.draft.username, password: req.draft.password)
        }
        let result = try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "http://mail.com/login", username: "alice",
                                                                          password: "new"), as: BrowserResult.SaveLogin.self)
        #expect(result.result == .updated)
        #expect(h.provider.vault!.credentials[0].urls.value == ["https://mail.com"])
    }

    @Test func saveLoginSkipsPromptWhenAlreadySavedAndHonorsDecline() async throws {
        var prompts = 0
        let h = try Harness([login("Mail", ["https://mail.com"], password: "same")]) { _ in prompts += 1; return .decline }
        let same = try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "https://mail.com", username: "alice", password: "same"),
                                    as: BrowserResult.SaveLogin.self)
        #expect(same.result == .unchanged && prompts == 0)
        let declined = try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "https://mail.com", username: "alice", password: "x"),
                                        as: BrowserResult.SaveLogin.self)
        #expect(declined == BrowserResult.SaveLogin(result: .declined, id: nil) && prompts == 1)
        #expect(h.provider.vault!.credentials[0].password.value == "same" && h.provider.saves == 0)
    }

    /// "é" as one character and as two compare equal as text, but a website gets the bytes.
    @Test func aPasswordInAnotherUnicodeSpellingIsOfferedAsAChange() async throws {
        let h = try Harness([login("Mail", ["https://mail.com"], password: "caf\u{E9}")]) { req in
            .update(req.duplicates[0].id, username: req.draft.username, password: req.draft.password)
        }
        let result = try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "https://mail.com", username: "alice",
                                                                          password: "cafe\u{301}"), as: BrowserResult.SaveLogin.self)
        #expect(result.result == .updated)
        #expect(Array(h.provider.vault!.credentials[0].password.value.utf8) == Array("cafe\u{301}".utf8))
    }

    @Test func saveLoginOffersToUpdateALoginStoredWithSpacesInItsUsername() async throws {
        var seen: [BrowserSaveRequest] = []
        let h = try Harness([login("Mail", ["https://mail.com"], user: "bob ", password: "old")]) { req in
            seen.append(req)
            return .update(req.duplicates[0].id, username: req.draft.username, password: req.draft.password)
        }
        let same = try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "https://mail.com", username: "bob ", password: "old"),
                                    as: BrowserResult.SaveLogin.self)
        #expect(same.result == .unchanged && seen.isEmpty)

        let result = try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "https://mail.com", username: "bob ",
                                                                          password: "new"), as: BrowserResult.SaveLogin.self)

        #expect(result.result == .updated)
        #expect(h.provider.vault!.credentials.map(\.username.value) == ["bob "])
        #expect(h.provider.vault!.credentials.map(\.password.value) == ["new"])
    }

    /// After a failed save the login is in memory. Sending it again must not report it as saved already.
    @Test func sendingALoginAgainAfterAFailedSaveSavesIt() async throws {
        let h = try Harness { .save($0.draft) }
        let payload = BrowserPayload.SaveLogin(url: "https://mail.com", username: "alice", password: "new")
        h.provider.failsToSave = true
        await #expect(throws: BrowserErrorCode.saveFailed) {
            try await h.send(.saveLogin, payload, as: BrowserResult.SaveLogin.self)
        }
        // Sent again, it is a login the vault has but could not write, which the browser must not call lost.
        await #expect(throws: BrowserErrorCode.unsavedChanges) {
            try await h.send(.saveLogin, payload, as: BrowserResult.SaveLogin.self)
        }

        h.provider.failsToSave = false
        let result = try await h.send(.saveLogin, payload, as: BrowserResult.SaveLogin.self)
        #expect(result.result == .unchanged && h.provider.saves == 1)
        #expect(h.provider.vault!.credentials.count == 1)
    }

    @Test func aSecondSaveWhilePromptIsOpenIsBusyNotDeclined() async throws {
        var reply: CheckedContinuation<BrowserSaveDecision, Never>?
        var prompts = 0
        let h = try Harness { _ in
            prompts += 1
            return await withCheckedContinuation { reply = $0 }
        }
        let first = Task {
            try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "https://a.com", username: "u", password: "1"),
                             as: BrowserResult.SaveLogin.self)
        }
        while reply == nil { await Task.yield() }
        await #expect(throws: BrowserErrorCode.busy) {
            try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "https://b.com", username: "u", password: "2"),
                             as: BrowserResult.SaveLogin.self)
        }
        reply?.resume(returning: .decline)
        #expect(try await first.value.result == .declined)
        #expect(prompts == 1)
    }

    /// Closing the connect window also closes a save prompt queued behind it, unseen.
    @Test func aSaveWhileABrowserIsBeingConnectedIsBusy() async throws {
        var reply: CheckedContinuation<Bool, Never>?
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let provider = try Harness().provider
        var prompts = 0
        let key = Data(repeating: 7, count: 32)
        let service = BrowserService(
            provider: provider, clients: [BrowserClient(id: "client-001", name: "a", key: key, associatedAt: now)],
            approveAssociation: { _ in await withCheckedContinuation { reply = $0 } },
            confirmSave: { _ in
                prompts += 1
                return .decline
            }, now: { now })
        let other = Data(repeating: 9, count: 32)
        let association = try BrowserRequest.signed(
            .associate, clientID: "client-002", key: other,
            payload: BrowserPayload.Associate(key: other.base64EncodedString(), name: "b"), date: now)
        let connecting = Task { await service.handle(association) }
        while reply == nil { await Task.yield() }
        let save = try BrowserRequest.signed(
            .saveLogin, clientID: "client-001", key: key,
            payload: BrowserPayload.SaveLogin(url: "https://a.com", username: "u", password: "p"), date: now)
        #expect(await service.handle(save).error == .busy)
        reply?.resume(returning: false)
        _ = await connecting.value
        #expect(prompts == 0)
    }

    /// The connect window would cover the save prompt, and closing it would answer both.
    @Test func connectingAnotherBrowserWhileASavePromptIsOpenIsBusy() async throws {
        var reply: CheckedContinuation<BrowserSaveDecision, Never>?
        let h = try Harness { _ in await withCheckedContinuation { reply = $0 } }
        let save = Task {
            try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "https://a.com", username: "u", password: "1"),
                             as: BrowserResult.SaveLogin.self)
        }
        while reply == nil { await Task.yield() }
        let key = Data(repeating: 9, count: 32)
        let connect = try BrowserRequest.signed(
            .associate, clientID: "client-002", key: key,
            payload: BrowserPayload.Associate(key: key.base64EncodedString(), name: "b"), date: h.now)
        #expect(await h.service.handle(connect).error == .busy)
        reply?.resume(returning: .decline)
        _ = try await save.value
    }

    /// "Never for this site" is its own answer, keeps nothing in the vault, and leaves filling and generating alone.
    @Test func neverForThisSiteSavesNothingAndFillingAndGeneratingGoOn() async throws {
        var offered: [Bool] = []
        let h = try Harness([login("Mail", ["https://mail.com"])]) {
            offered.append($0.offersNever)
            return .never
        }
        let result = try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "https://mail.com/in", username: "bob",
                                                                           password: "new", offersNever: true),
                                      as: BrowserResult.SaveLogin.self)
        #expect(result.result == .never && result.id == nil)
        #expect(offered == [true])
        #expect(h.provider.saves == 0 && h.provider.vault!.credentials.count == 1)

        let logins = try await h.send(.getLogins, BrowserPayload.Logins(url: "https://mail.com/in"), as: BrowserResult.Logins.self)
        #expect(logins.logins.map(\.password) == ["secret"])
        let generated = try await h.send(.generatePassword, BrowserPayload.GeneratePassword(url: "https://mail.com/up"),
                                         as: BrowserResult.GeneratedPassword.self)
        #expect(h.provider.generated.map(\.password) == [generated.password])
    }

    /// An extension from before this answer would not keep it, so its prompt must not offer it.
    @Test func anExtensionThatCannotRememberNeverIsNotOfferedIt() async throws {
        var offered: [Bool] = []
        let h = try Harness {
            offered.append($0.offersNever)
            return .decline
        }
        let old = try JSONDecoder().decode(BrowserPayload.SaveLogin.self, from: Data(
            #"{"url":"https://mail.com","username":"alice","password":"new"}"#.utf8))
        _ = try await h.send(.saveLogin, old, as: BrowserResult.SaveLogin.self)
        #expect(offered == [false])
    }

    /// The choice is about the site, so it holds even if the vault locked while the prompt was up.
    @Test func neverChosenAsTheVaultLocksIsStillNever() async throws {
        var lock: () -> Void = {}
        let h = try Harness { _ in
            lock()
            return .never
        }
        lock = { h.provider.vault = nil }
        let result = try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "https://a.com", username: "u", password: "1",
                                                                           offersNever: true),
                                      as: BrowserResult.SaveLogin.self)
        #expect(result.result == .never)
    }

    /// The prompt preselects a login to update only when there is no doubt which one.
    @Test(arguments: [
        ([["https://mail.com/in"]], true),
        ([["https://www.mail.com"]], true),
        ([["https://example.org", "https://login.mail.com"]], false),
        ([["https://eu.login.mail.com"]], false),
        ([["https://mail.com"], ["https://eu.login.mail.com"]], false),
        ([["https://mail.com"], ["https://mail.com"]], false),
        ([["https://mail.com:8443"]], false),
    ] as [([[String]], Bool)])
    func preselectsOnlyTheOnlyMatchWithTheSameHost(saved: [[String]], preselects: Bool) async throws {
        var seen: BrowserSaveRequest?
        let h = try Harness(saved.enumerated().map { login("Mail \($0.offset)", $0.element, password: "old") }) {
            seen = $0
            return .decline
        }
        let page = saved.count == 1 && saved[0][0] == "https://www.mail.com" ? "https://mail.com" : "https://mail.com/login"
        _ = try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: page, username: "alice", password: "new"),
                             as: BrowserResult.SaveLogin.self)
        let request = try #require(seen)
        #expect(request.duplicates.count == saved.count)
        #expect(request.preselected == (preselects ? request.duplicates[0].id : nil))
    }

    /// A form that only changes a password does not say whose it is: the user does, and that login keeps its username.
    @Test func aPasswordWithoutAUsernameCanUpdateALoginOfTheSite() async throws {
        var seen: BrowserSaveRequest?
        let h = try Harness([login("Mail", ["https://mail.com"], password: "old")]) {
            seen = $0
            return .update($0.duplicates[0].id, username: "", password: $0.draft.password)
        }
        let result = try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "https://mail.com/reset", username: "", password: "new"),
                                      as: BrowserResult.SaveLogin.self)
        #expect(result.result == .updated && seen?.preselected == nil)
        let saved = h.provider.vault!.credentials
        #expect(saved.map(\.username.value) == ["alice"] && saved.map(\.password.value) == ["new"])
    }

    /// The prompt must not answer a corrected password with the mistyped one, nor drop what the user typed in it.
    @Test func aNewerSaveOfTheSameLoginTakesThePlaceOfTheOlder() async throws {
        var asked: [BrowserSaveRequest] = []
        var replies: [CheckedContinuation<BrowserSaveDecision, Never>] = []
        let h = try Harness { request in
            await withCheckedContinuation {
                asked.append(request)
                replies.append($0)
            }
        }
        func save(_ password: String) -> Task<BrowserResult.SaveLogin, any Error> {
            Task {
                try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "https://a.com", username: "u", password: password),
                                 as: BrowserResult.SaveLogin.self)
            }
        }
        let first = save("wrnog")
        while asked.count < 1 { await Task.yield() }
        let second = save("wrong")
        while asked.count < 2 { await Task.yield() }
        replies[0].resume(returning: .superseded)
        await #expect(throws: BrowserErrorCode.busy) { try await first.value }

        var form = BrowserSaveForm(asked[0])
        form.draft.title = "Mine"
        form.take(asked[1])
        #expect(form.draft.password == "wrong" && form.draft.title == "Mine" && !form.hasNewerPassword)
        var typed = BrowserSaveForm(asked[0])
        typed.draft.password = "by hand"
        typed.take(asked[1])
        #expect(typed.draft.password == "by hand" && typed.hasNewerPassword)

        replies[1].resume(returning: .save(form.draft))
        #expect(try await second.value.result == .saved)
        #expect(h.provider.vault!.credentials.map(\.password.value) == ["wrong"])
    }

    @Test func saveLoginReportsLockWhileConfirming() async throws {
        var provider: TestProvider?
        let h = try Harness { req in provider?.vault = nil; return .save(req.draft) }
        provider = h.provider
        let r = try h.request(.saveLogin, BrowserPayload.SaveLogin(url: "https://a.com", username: "u", password: "p"))
        #expect(await h.service.handle(r).error == .locked)
    }

    @Test func lockedVaultAnswersLockedButStatusStillWorks() async throws {
        let h = try Harness([login("Bank", ["https://bank.com"])], locked: true)
        #expect(try await h.send(.status, BrowserPayload.Empty(), as: BrowserResult.Status.self).state == .locked)
        for (action, payload) in [(BrowserAction.getLogins, #"{"url":"https://bank.com"}"#),
                                  (.getTOTP, #"{"id":"\#(UUID().uuidString)","url":"https://bank.com"}"#),
                                  (.saveLogin, #"{"url":"https://bank.com","username":"u","password":"p"}"#)] {
            var r = try h.request(action, BrowserPayload.Empty())
            r.payload = payload
            r.mac = Data(HMAC<SHA256>.authenticationCode(for: Data(r.canonical.utf8), using: SymmetricKey(data: h.key))).base64EncodedString()
            #expect(await h.service.handle(r).error == .locked, "\(action)")
        }
    }

    @Test func generatePasswordClampsLength() async throws {
        let h = try Harness()
        #expect(try await h.send(.generatePassword, BrowserPayload.GeneratePassword(), as: BrowserResult.GeneratedPassword.self)
            .password?.count == 20)
        #expect(try await h.send(.generatePassword, BrowserPayload.GeneratePassword(length: 2), as: BrowserResult.GeneratedPassword.self)
            .password?.count == 8)
        #expect(try await h.send(.generatePassword, BrowserPayload.GeneratePassword(length: 40), as: BrowserResult.GeneratedPassword.self)
            .password?.count == 40)
    }

    private func generate(_ rules: BrowserPayload.PageRules?, in h: Harness) async throws -> BrowserResult.GeneratedPassword {
        let result = try await h.send(.generatePassword,
                                      BrowserPayload.GeneratePassword(url: "https://shop.example/signup", rules: rules),
                                      as: BrowserResult.GeneratedPassword.self)
        // Whatever the page said, the password that goes back is the one that was stored.
        #expect(h.provider.generated.last?.password == result.password)
        return result
    }

    @Test func aRequestWithoutRulesIsAnsweredAsBefore() async throws {
        let h = try Harness()
        let result = try await generate(nil, in: h)
        let password = try #require(result.password)
        #expect(password.count == 20 && password.contains(where: \.isLowercase) && password.contains(where: \.isUppercase))
        #expect(password.contains(where: \.isNumber) && password.contains { PasswordCharacters.special.contains($0) })
        #expect(result.length == nil && result.rulesIgnored == nil)
    }

    @Test func aPagesRulesAreApplied() async throws {
        let h = try Harness()
        let digits = try await generate(.init(passwordRules: "required: digit;", maxLength: 12), in: h)
        #expect(digits.password?.count == 12 && digits.password?.allSatisfy(\.isNumber) == true)
        #expect(digits.length == 12 && digits.rulesIgnored == false)

        let long = try await generate(.init(minLength: 32), in: h)
        #expect(long.password?.count == 32 && long.length == 32 && long.rulesIgnored == false)

        // The attribute and the rules both hold: the stricter limit of each.
        let both = try await generate(.init(passwordRules: "minlength: 10; maxlength: 30", minLength: 24, maxLength: 16), in: h)
        #expect(both.password?.count == 16 && both.length == 16)

        // A limit that changes nothing is not worth a word.
        let roomy = try await generate(.init(minLength: 8, maxLength: 64), in: h)
        #expect(roomy.password?.count == 20 && roomy.length == nil && roomy.rulesIgnored == false)
    }

    @Test(arguments: [
        BrowserPayload.PageRules(maxLength: 4), .init(maxLength: 0), .init(minLength: 12, maxLength: 6),
        .init(passwordRules: "allowed: [ab]; maxlength: 12"), .init(passwordRules: "maxlength: 1;"),
    ])
    func rulesBelowTheFloorAreIgnored(rules: BrowserPayload.PageRules) async throws {
        let result = try await generate(rules, in: try Harness())
        #expect(result.password?.count == 20 && result.rulesIgnored == true && result.length == nil)
    }

    @Test func tooManyRequiredSetsKeepThePagesLength() async throws {
        let five = ["lower", "upper", "digit", "special", "[abc]"].map { "required: \($0);" }.joined()
        let result = try await generate(.init(passwordRules: five, maxLength: 8), in: try Harness())
        #expect(result.password?.count == 8 && result.length == 8 && result.rulesIgnored == true)
    }

    @Test func rulesThatAreTooLongAreIgnoredAndTheLengthAttributesStillHold() async throws {
        let h = try Harness()
        let atTheLimit = "required: digit;".padding(toLength: 1000, withPad: " ", startingAt: 0)
        let within = try await generate(.init(passwordRules: atTheLimit), in: h)
        #expect(within.password?.allSatisfy(\.isNumber) == true && within.rulesIgnored == false)

        // 1,001 units, as the page counts them.
        let over = "required: digit;" + String(repeating: "😀", count: 492) + "x"
        for rules in [BrowserPayload.PageRules(passwordRules: over, maxLength: 12), .init(maxLength: 12, tooLong: true)] {
            let result = try await generate(rules, in: h)
            #expect(result.password?.count == 12 && result.password?.allSatisfy(\.isNumber) == false)
            #expect(result.length == 12 && result.rulesIgnored == true)
        }
    }

    @Test func theRulesAreReadAsTheExtensionSendsThem() async throws {
        let h = try Harness()
        let sent: [String: [String: String]] = ["rules": ["passwordRules": "required: digit;"]]
        let result = try await h.send(.generatePassword, sent, as: BrowserResult.GeneratedPassword.self)
        #expect(result.password?.allSatisfy(\.isNumber) == true && result.rulesIgnored == false)
    }

    @Test func lengthsThatAreNotNumbersAreABadRequestAndStoreNothing() async throws {
        let h = try Harness()
        await #expect(throws: BrowserErrorCode.badRequest) {
            try await h.send(.generatePassword, ["rules": ["maxLength": "4"]], as: BrowserResult.GeneratedPassword.self)
        }
        #expect(h.provider.generated.isEmpty)
    }

    @Test func aGeneratedPasswordIsStoredForItsSiteBeforeItIsReturned() async throws {
        let h = try Harness()
        let result = try await h.send(.generatePassword, BrowserPayload.GeneratePassword(url: "https://Shop.example/register?x=1"),
                                      as: BrowserResult.GeneratedPassword.self)
        _ = try await h.send(.generatePassword, BrowserPayload.GeneratePassword(), as: BrowserResult.GeneratedPassword.self)

        #expect(h.provider.generated.first?.password == result.password)
        #expect(h.provider.generated.map(\.site) == ["https://shop.example", ""])

        let notAPage = try h.request(.generatePassword, BrowserPayload.GeneratePassword(url: "chrome://newtab"))
        #expect(await h.service.handle(notAPage).error == .badRequest)
    }

    @Test func noPasswordIsReturnedWhenItCannotBeStored() async throws {
        let h = try Harness()
        h.provider.failsToSave = true
        let r = try h.request(.generatePassword, BrowserPayload.GeneratePassword())

        let response = await h.service.handle(r)

        #expect(response.error == .saveFailed && response.payload == nil)
    }

    @Test func generatingNeedsAnUnlockedVault() async throws {
        let h = try Harness(locked: true)
        let r = try h.request(.generatePassword, BrowserPayload.GeneratePassword())

        #expect(await h.service.handle(r).error == .locked)
        #expect(h.provider.generated.isEmpty)
    }
}

// MARK: Copying for the popup

@MainActor @Suite struct CopyTests {
    let h: Harness
    let id: UUID

    init() throws {
        h = try Harness([login("GitHub", ["https://github.com"], password: "hunter2", totp: "JBSWY3DPEHPK3PXP")])
        id = h.provider.vault!.credentials[0].id
    }

    private func copy(_ field: BrowserPayload.Copy.Field, of id: UUID, on url: String) async throws -> BrowserResult.Copied {
        try await h.send(.copy, BrowserPayload.Copy(id: id, url: url, field: field), as: BrowserResult.Copied.self)
    }

    @Test func theAppCopiesTheAskedForFieldAndDoesNotSendIt() async throws {
        #expect(try await copy(.password, of: id, on: "https://github.com/login") == BrowserResult.Copied())
        #expect(try await copy(.username, of: id, on: "https://github.com/login") == BrowserResult.Copied())

        #expect(h.provider.copied == ["hunter2", "alice"])
    }

    /// The popup shows the code, so this one field comes back.
    @Test func aCopiedOneTimeCodeIsReturnedToBeShown() async throws {
        let totp = TOTP("JBSWY3DPEHPK3PXP")!

        let result = try await copy(.totp, of: id, on: "https://github.com/session")

        #expect(result == BrowserResult.Copied(code: totp.code(at: h.now), remaining: totp.remaining(at: h.now)))
        #expect(h.provider.copied == [totp.code(at: h.now)])
    }

    @Test(arguments: [BrowserPayload.Copy.Field.username, .password, .totp])
    func nothingIsCopiedForAPageTheLoginWouldNotBeFilledOn(field: BrowserPayload.Copy.Field) async throws {
        for url in ["https://github.com.evil.io", "https://gitlab.com", "http://github.com"] {
            await #expect(throws: BrowserErrorCode.notFound, "\(url)") { try await copy(field, of: id, on: url) }
        }
        await #expect(throws: BrowserErrorCode.notFound) { try await copy(field, of: UUID(), on: "https://github.com") }
        await #expect(throws: BrowserErrorCode.badRequest) { try await copy(field, of: id, on: "github.com") }
        h.provider.vault = nil
        await #expect(throws: BrowserErrorCode.locked) { try await copy(field, of: id, on: "https://github.com") }

        #expect(h.provider.copied.isEmpty)
    }

    @Test func aFailedCopyIsReported() async throws {
        h.provider.failsToCopy = true

        await #expect(throws: BrowserErrorCode.copyFailed) { try await copy(.password, of: id, on: "https://github.com") }
        await #expect(throws: BrowserErrorCode.copyFailed) {
            try await h.send(.generatePassword, BrowserPayload.GeneratePassword(copy: true), as: BrowserResult.GeneratedPassword.self)
        }
    }

    @Test func aGeneratedPasswordIsStoredAndThenCopiedWhenAskedFor() async throws {
        _ = try await h.send(.generatePassword, BrowserPayload.GeneratePassword(), as: BrowserResult.GeneratedPassword.self)
        #expect(h.provider.copied.isEmpty)

        let result = try await h.send(.generatePassword, BrowserPayload.GeneratePassword(copy: true),
                                      as: BrowserResult.GeneratedPassword.self)

        #expect(result.password == nil)
        #expect(h.provider.copied == [try #require(h.provider.generated.last).password])
    }

    @Test func aPasswordThatCannotBeStoredIsNotCopied() async throws {
        h.provider.failsToSave = true

        await #expect(throws: BrowserErrorCode.saveFailed) {
            try await h.send(.generatePassword, BrowserPayload.GeneratePassword(copy: true), as: BrowserResult.GeneratedPassword.self)
        }
        #expect(h.provider.copied.isEmpty)
    }
}

// MARK: Socket and native host

@Suite struct TransportTests {
    static func tempSocketPath() -> String {
        // sun_path is 104 bytes; /tmp keeps the path short.
        "/tmp/vkb-\(UUID().uuidString.prefix(8))/browser.sock"
    }

    @MainActor @Test func endToEndThroughSocketAndRelay() async throws {
        let h = try Harness([login("Bank", ["https://bank.com"], password: "b")])
        let path = Self.tempSocketPath()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let service = h.service
        let server = LocalSocketServer.browser(path: path) { await service.handle(message: $0) }
        try server.start()

        var st = stat()
        #expect(lstat(path, &st) == 0 && st.st_mode & 0o777 == 0o600 && st.st_mode & S_IFMT == S_IFSOCK)

        // Chrome side: two requests on the host's stdin, then EOF.
        let first = try h.request(.getLogins, BrowserPayload.Logins(url: "https://bank.com"))
        let second = try h.request(.status, BrowserPayload.Empty())
        var stdinPipe: [Int32] = [0, 0], stdoutPipe: [Int32] = [0, 0]
        #expect(pipe(&stdinPipe) == 0 && pipe(&stdoutPipe) == 0)
        let writer = FrameChannel(fd: stdinPipe[1], maxLength: BrowserConfiguration.maxMessageLength)
        try writer.writeFrame(JSONEncoder().encode(first))
        try writer.writeFrame(JSONEncoder().encode(second))
        close(stdinPipe[1])

        let (input, output) = (stdinPipe[0], stdoutPipe[1])
        let status = try await blocking { NativeMessagingRelay.run(input: input, output: output, socketPath: path) }
        close(output)
        #expect(status == 0)

        let reader = FrameChannel(fd: stdoutPipe[0], maxLength: BrowserConfiguration.maxMessageLength)
        let r1 = try JSONDecoder().decode(BrowserResponse.self, from: try #require(try reader.readFrame()))
        let r2 = try JSONDecoder().decode(BrowserResponse.self, from: try #require(try reader.readFrame()))
        #expect(try reader.readFrame() == nil)
        #expect(try r1.result(BrowserResult.Logins.self, key: h.key, nonce: first.nonce).logins.map(\.password) == ["b"])
        #expect(try r2.result(BrowserResult.Status.self, key: h.key, nonce: second.nonce).state == .unlocked)
        close(stdinPipe[0]); close(stdoutPipe[0])

        server.stop()
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func relayAnswersAppNotRunningWithoutServer() async throws {
        let path = Self.tempSocketPath()
        var stdinPipe: [Int32] = [0, 0], stdoutPipe: [Int32] = [0, 0]
        #expect(pipe(&stdinPipe) == 0 && pipe(&stdoutPipe) == 0)
        try FrameChannel(fd: stdinPipe[1], maxLength: BrowserConfiguration.maxMessageLength).writeFrame(Data("{}".utf8))
        close(stdinPipe[1])
        let status = NativeMessagingRelay.run(input: stdinPipe[0], output: stdoutPipe[1], socketPath: path)
        close(stdoutPipe[1])
        #expect(status == 0)
        #expect(try FrameChannel(fd: stdoutPipe[0], maxLength: BrowserConfiguration.maxMessageLength).readFrame() == Data(#"{"error":"app-not-running"}"#.utf8))
        close(stdinPipe[0]); close(stdoutPipe[0])
    }

    /// Chrome closes the host's input when the extension gives up, for example because its window was closed.
    @Test func closingTheBrowsersSideWhileTheAppDecidesCancelsTheRequest() async throws {
        let path = Self.tempSocketPath()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let (cancelled, cancel) = AsyncStream.makeStream(of: Bool.self)
        let server = LocalSocketServer.browser(path: path) { message in
            start.yield()
            try? await Task.sleep(for: .seconds(10))
            cancel.yield(Task.isCancelled)
            return message
        }
        try server.start()
        defer { server.stop() }

        var stdinPipe: [Int32] = [0, 0], stdoutPipe: [Int32] = [0, 0]
        #expect(pipe(&stdinPipe) == 0 && pipe(&stdoutPipe) == 0)
        let (input, output) = (stdinPipe[0], stdoutPipe[1])
        async let relay = blocking { NativeMessagingRelay.run(input: input, output: output, socketPath: path) }
        try FrameChannel(fd: stdinPipe[1], maxLength: BrowserConfiguration.maxMessageLength).writeFrame(Data("{}".utf8))
        for await _ in started { break }
        close(stdinPipe[1])

        for await wasCancelled in cancelled {
            #expect(wasCancelled)
            break
        }
        _ = try await relay
        close(stdinPipe[0]); close(stdoutPipe[0]); close(stdoutPipe[1])
    }

    @Test func relayRejectsOversizeFrameFromBrowser() throws {
        var stdinPipe: [Int32] = [0, 0], stdoutPipe: [Int32] = [0, 0]
        #expect(pipe(&stdinPipe) == 0 && pipe(&stdoutPipe) == 0)
        _ = Darwin.write(stdinPipe[1], [UInt8]([0x00, 0x00, 0x20, 0x00]), 4) // 2 MiB announced
        close(stdinPipe[1])
        let status = NativeMessagingRelay.run(input: stdinPipe[0], output: stdoutPipe[1], socketPath: "/tmp/none")
        close(stdoutPipe[1])
        #expect(status == 1)
        #expect(try FrameChannel(fd: stdoutPipe[0], maxLength: BrowserConfiguration.maxMessageLength).readFrame() == Data(#"{"error":"message-too-large"}"#.utf8))
        close(stdinPipe[0]); close(stdoutPipe[0])
    }
}

// MARK: Native host manifest

@Suite struct NativeHostManifestTests {
    @Test func writesChromeAlwaysAndOtherBrowsersWhenPresent() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "vkb-manifest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: "BraveSoftware/Brave-Browser"), withIntermediateDirectories: true)
        let id = String(repeating: "a", count: 31) + "p"
        let manifest = try NativeHostManifest(hostPath: "/Applications/VaultKeep.app/Contents/MacOS/vaultkeep-browser-host",
                                              extensionIDs: [id])
        let written = try manifest.install(applicationSupport: root)
        #expect(written == [NativeHostManifest.Browser.chrome, .brave].map { NativeHostManifest.manifestURL(for: $0, applicationSupport: root) })
        #expect(written[0].path().hasSuffix("Google/Chrome/NativeMessagingHosts/dev.vaultkeep.browser.json"))

        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: written[0])) as! [String: Any]
        #expect(json["name"] as? String == "dev.vaultkeep.browser")
        #expect(json["type"] as? String == "stdio")
        #expect(json["path"] as? String == "/Applications/VaultKeep.app/Contents/MacOS/vaultkeep-browser-host")
        #expect(json["allowed_origins"] as? [String] == ["chrome-extension://\(id)/"])

        #expect(try NativeHostManifest.uninstall(applicationSupport: root) == written)
        #expect(!FileManager.default.fileExists(atPath: written[0].path()))
    }

    @Test func rejectsBadExtensionIDsAndRelativePaths() {
        #expect(throws: NativeHostManifest.Error.invalidExtensionID("abc")) { try NativeHostManifest(hostPath: "/x", extensionIDs: ["abc"]) }
        let upper = String(repeating: "A", count: 32)
        #expect(throws: NativeHostManifest.Error.invalidExtensionID(upper)) { try NativeHostManifest(hostPath: "/x", extensionIDs: [upper]) }
        #expect(throws: NativeHostManifest.Error.relativeHostPath("host")) {
            try NativeHostManifest(hostPath: "host", extensionIDs: [String(repeating: "b", count: 32)])
        }
    }
}

// MARK: Adding a site to a login

@MainActor @Suite struct AddSiteTests {
    private func add(_ h: Harness, _ url: String) async throws -> BrowserResult.AddSite {
        try await h.send(.addSite, BrowserPayload.AddSite(url: url), as: BrowserResult.AddSite.self)
    }

    /// The user chooses the login titled `title`, after `meanwhile`.
    private func choosing(_ title: String?, _ drafts: [CredentialDraft], meanwhile: @escaping @MainActor () -> Void = {},
                          locked: Bool = false) throws -> (Harness, asked: () -> [BrowserAddSiteRequest]) {
        var asked: [BrowserAddSiteRequest] = []
        var provider: TestProvider?
        let h = try Harness(drafts, locked: locked)
        provider = h.provider
        let service = BrowserService(
            provider: h.provider, clients: h.service.clients, approveAssociation: { _ in false },
            confirmSave: { _ in .decline },
            chooseLogin: { request in
                asked.append(request)
                let id = provider?.vault?.credentials.first { $0.title.value == title }?.id
                meanwhile()
                return id
            }, now: { h.now })
        return (h.with(service), { asked })
    }

    @Test func addsThePagesSiteAndAnswersWithTheChosenLoginOnlyAfterTheSave() async throws {
        let (h, asked) = try choosing("Mail", [login("Mail", ["https://mail.com"], totp: "JBSWY3DPEHPK3PXP"), login("Bank", ["https://bank.com"])])
        let r = try h.request(.addSite, BrowserPayload.AddSite(url: "https://webmail.example/in?user=alice#top"))
        let response = await h.service.handle(r)
        let result = try response.result(BrowserResult.AddSite.self, key: h.key, nonce: r.nonce)

        #expect(asked() == [BrowserAddSiteRequest(url: "https://webmail.example")])
        #expect(result.result == .added && result.login?.title == "Mail" && result.login?.username == "alice")
        #expect(result.login?.hasTOTP == true)
        #expect(!response.payload!.contains("secret") && !response.payload!.contains("Bank"))
        #expect(h.provider.saves == 1)
        let filled = try await h.send(.getLogins, BrowserPayload.Logins(url: "https://webmail.example/in"), as: BrowserResult.Logins.self)
        #expect(filled.logins.map(\.title) == ["Mail"])
    }

    @Test func aSiteThatOnlyLooksLikeASavedOneIsNamedAndNothingElseOfTheLogin() async throws {
        let (h, asked) = try choosing(nil, [login("Mail", ["https://webmail.example/in"])])
        let r = try h.request(.checkSite, BrowserPayload.CheckSite(url: "https://webmai1.example/in?user=alice"))
        #expect(await h.service.handle(r).payload == #"{"original":"webmail.example"}"#)
        let own = try h.request(.checkSite, BrowserPayload.CheckSite(url: "https://webmail.example"))
        #expect(await h.service.handle(own).payload == "{}")
        _ = try await add(h, "https://webmai1.example/")
        #expect(asked() == [BrowserAddSiteRequest(url: "https://webmai1.example", original: "webmail.example")])
        let (locked, _) = try choosing(nil, [login("Mail", ["https://webmail.example"])], locked: true)
        let refused = try locked.request(.checkSite, BrowserPayload.CheckSite(url: "https://webmai1.example"))
        #expect(await locked.service.handle(refused).error == .locked)
    }

    @Test func choosingNothingSaysNothingAboutTheVault() async throws {
        let (h, _) = try choosing(nil, [login("Mail", ["https://mail.com"])])
        let r = try h.request(.addSite, BrowserPayload.AddSite(url: "https://webmail.example"))
        #expect(await h.service.handle(r).payload == #"{"result":"declined"}"#)
        #expect(h.provider.saves == 0)
    }

    @Test func anHttpPageIsNotAddedToAnHttpsLogin() async throws {
        let (h, _) = try choosing("Mail", [login("Mail", ["https://mail.com"])])
        #expect(try await add(h, "http://router.local").result == .declined)
        #expect(h.provider.vault!.credentials[0].urls.value == ["https://mail.com"])
        #expect(h.provider.saves == 0)
    }

    @Test func anHttpPageIsAddedToALoginWithoutAnHttpsAddress() async throws {
        let (h, _) = try choosing("Router", [login("Router", ["http://192.168.0.1"])])
        #expect(try await add(h, "http://router.local:8080/login").result == .added)
        #expect(h.provider.vault!.credentials[0].urls.value == ["http://192.168.0.1", "http://router.local:8080"])
    }

    @Test func aFailedSaveIsNotSuccessAndTheNextTrySavesIt() async throws {
        let (h, _) = try choosing("Mail", [login("Mail", ["https://mail.com"])])
        h.provider.failsToSave = true
        await #expect(throws: BrowserErrorCode.saveFailed) { try await add(h, "https://webmail.example") }
        await #expect(throws: BrowserErrorCode.saveFailed) { try await add(h, "https://webmail.example") }
        h.provider.failsToSave = false
        #expect(try await add(h, "https://webmail.example").result == .added)
        #expect(h.provider.saves == 1)
        #expect(h.provider.vault!.credentials[0].urls.value == ["https://mail.com", "https://webmail.example"])
    }

    @Test func aLockedVaultAsksNothingAndALockMeanwhileAddsNothing() async throws {
        let (closed, asked) = try choosing("Mail", [login("Mail", ["https://mail.com"])], locked: true)
        await #expect(throws: BrowserErrorCode.locked) { try await add(closed, "https://webmail.example") }
        #expect(asked().isEmpty)

        var lock: @MainActor () -> Void = {}
        let (h, _) = try choosing("Mail", [login("Mail", ["https://mail.com"])], meanwhile: { lock() })
        lock = { h.provider.vault = nil }
        await #expect(throws: BrowserErrorCode.locked) { try await add(h, "https://webmail.example") }
        #expect(h.provider.saves == 0)
    }

    @Test func aLoginDeletedMeanwhileIsNotFound() async throws {
        var delete: @MainActor () -> Void = {}
        let (h, _) = try choosing("Mail", [login("Mail", ["https://mail.com"])], meanwhile: { delete() })
        delete = { try! h.provider.vault!.delete(h.provider.vault!.credentials[0].id) }
        await #expect(throws: BrowserErrorCode.notFound) { try await add(h, "https://webmail.example") }
    }

    @Test func onlyAWebPageCanBeAdded() async throws {
        let (h, asked) = try choosing("Mail", [login("Mail", ["https://mail.com"])])
        await #expect(throws: BrowserErrorCode.badRequest) { try await add(h, "file:///etc/passwd") }
        #expect(asked().isEmpty)
    }

    @Test func anUnapprovedBrowserIsNotAsked() async throws {
        let (h, asked) = try choosing("Mail", [login("Mail", ["https://mail.com"])])
        h.service.revoke(clientID: h.clientID)
        await #expect(throws: BrowserErrorCode.unknownClient) { try await add(h, "https://webmail.example") }
        #expect(asked().isEmpty)
    }

    @Test func aBrowserDisconnectedWhileItsWindowWasOpenChangesNothing() async throws {
        var revoke: @MainActor () -> Void = {}
        let (h, _) = try choosing("Mail", [login("Mail", ["https://mail.com"])], meanwhile: { revoke() })
        revoke = { h.service.revoke(clientID: h.clientID) }
        await #expect(throws: BrowserErrorCode.unknownClient) { try await add(h, "https://webmail.example") }
        #expect(h.provider.saves == 0 && h.provider.vault!.credentials[0].urls.value == ["https://mail.com"])
    }

    @Test func aBrowserDisconnectedWhileTheSavePromptWasOpenSavesNothing() async throws {
        var revoke: @MainActor () -> Void = {}
        let h = try Harness {
            revoke()
            return .save($0.draft)
        }
        revoke = { h.service.revoke(clientID: h.clientID) }
        await #expect(throws: BrowserErrorCode.unknownClient) {
            try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "https://a.com", username: "u", password: "1"),
                             as: BrowserResult.SaveLogin.self)
        }
        #expect(h.provider.saves == 0 && h.provider.vault!.credentials.isEmpty)
    }

    @Test func notNowIsAnAnswerAlsoOnceTheVaultIsLockedAndTheBrowserDisconnected() async throws {
        var meanwhile: @MainActor () -> Void = {}
        let h = try Harness { _ in
            meanwhile()
            return .decline
        }
        meanwhile = {
            h.service.revoke(clientID: h.clientID)
            h.provider.vault = nil
        }
        let answer = try await h.send(.saveLogin, BrowserPayload.SaveLogin(url: "https://a.com", username: "u", password: "1"),
                                      as: BrowserResult.SaveLogin.self)
        #expect(answer.result == .declined)
    }

    /// One window at a time, shared with the save prompt and the connect window.
    @Test func whileTheWindowIsOpenOtherPromptsAreBusyAndTheOtherWayRound() async throws {
        var chosen: CheckedContinuation<UUID?, Never>?
        var saved: CheckedContinuation<BrowserSaveDecision, Never>?
        var shown = 0
        var h = try Harness()
        h = h.with(BrowserService(
            provider: h.provider, clients: h.service.clients, approveAssociation: { _ in false },
            confirmSave: { _ in await withCheckedContinuation { saved = $0 } },
            chooseLogin: { _ in await withCheckedContinuation { chosen = $0 } }, showPrompt: { shown += 1 }, now: { [now = h.now] in now }))
        let save = BrowserPayload.SaveLogin(url: "https://a.com", username: "u", password: "1")
        let key = Data(repeating: 9, count: 32)
        let connect = try BrowserRequest.signed(
            .associate, clientID: "client-002", key: key,
            payload: BrowserPayload.Associate(key: key.base64EncodedString(), name: "b"), date: h.now)

        // With no window open there is nothing to bring forward.
        _ = try await h.send(.showPrompt, BrowserPayload.Empty(), as: BrowserResult.Shown.self)
        #expect(shown == 0)

        let adding = Task { [h] in try await add(h, "https://webmail.example") }
        while chosen == nil { await Task.yield() }
        await #expect(throws: BrowserErrorCode.busy) { try await h.send(.saveLogin, save, as: BrowserResult.SaveLogin.self) }
        await #expect(throws: BrowserErrorCode.busy) { try await add(h, "https://other.example") }
        #expect(await h.service.handle(connect).error == .busy)
        #expect(shown == 2)
        _ = try await h.send(.showPrompt, BrowserPayload.Empty(), as: BrowserResult.Shown.self)
        #expect(shown == 3)
        chosen?.resume(returning: nil)
        _ = try await adding.value

        let saving = Task { [h] in try await h.send(.saveLogin, save, as: BrowserResult.SaveLogin.self) }
        while saved == nil { await Task.yield() }
        await #expect(throws: BrowserErrorCode.busy) { try await add(h, "https://other.example") }
        #expect(shown == 4)
        saved?.resume(returning: .decline)
        _ = try await saving.value
    }
}
