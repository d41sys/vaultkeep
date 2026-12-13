import CryptoKit
import Foundation
import Testing
@testable import VaultBrowser
@testable import VaultCore

// MARK: Fixtures

@MainActor
final class TestProvider: BrowserVaultProvider {
    var vault: UnlockedVault?
    var saves = 0
    init(_ vault: UnlockedVault?) { self.vault = vault }
    func vaultDidChange() throws { saves += 1 }
}

@MainActor
struct Harness {
    let provider: TestProvider
    let service: BrowserService
    let key = Data((1...32).map { UInt8($0) })
    let clientID = "client-1"
    var now: Date

    /// A vault with an associated client and these credentials, at a fixed clock.
    init(_ drafts: [CredentialDraft] = [], locked: Bool = false,
         confirmSave: @escaping @MainActor (BrowserSaveRequest) async -> BrowserSaveDecision = { _ in .decline }) throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1,
                                                                             salt: Data(repeating: 1, count: 16)))
        for d in drafts { vault.add(d) }
        provider = TestProvider(locked ? nil : vault)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        self.now = now
        service = BrowserService(provider: provider,
                                 clients: [BrowserClient(id: clientID, name: "Chrome", key: key, associatedAt: now)],
                                 approveAssociation: { _ in false }, confirmSave: confirmSave, now: { now })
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

// MARK: Framing

@Suite struct FramingTests {
    @Test func roundTripsSeveralFramesInOneBuffer() throws {
        var buffer = try MessageFraming.encode(Data("{\"a\":1}".utf8)) + MessageFraming.encode(Data())
        buffer.append(contentsOf: [0x05, 0, 0]) // start of a third frame's header
        #expect(buffer.prefix(4) == Data([7, 0, 0, 0]))
        #expect(try MessageFraming.decode(&buffer) == Data("{\"a\":1}".utf8))
        #expect(try MessageFraming.decode(&buffer) == Data())
        #expect(try MessageFraming.decode(&buffer) == nil)
        #expect(buffer.count == 3)
    }

    @Test func rejectsOversizeOnEncodeAndOnHeader() throws {
        let big = Data(count: MessageFraming.maxMessageLength + 1)
        #expect(throws: FramingError.tooLarge(big.count)) { try MessageFraming.encode(big) }
        #expect(try MessageFraming.encode(Data(count: MessageFraming.maxMessageLength)).count == MessageFraming.maxMessageLength + 4)
        var header = Data([0x01, 0x00, 0x10, 0x00]) // 1 MiB + 1, body not yet received
        #expect(throws: FramingError.tooLarge(MessageFraming.maxMessageLength + 1)) { try MessageFraming.decode(&header) }
    }

    @Test func channelReadsWhatWasWrittenAndReportsTruncation() throws {
        var fds: [Int32] = [0, 0]
        #expect(pipe(&fds) == 0)
        let (r, w) = (FrameChannel(fd: fds[0]), FrameChannel(fd: fds[1]))
        try w.writeFrame(Data("hello".utf8))
        #expect(try r.readFrame() == Data("hello".utf8))
        _ = Darwin.write(fds[1], [UInt8]([9, 0, 0, 0, 0x41]), 5)
        close(fds[1])
        #expect(throws: FramingError.truncated) { try r.readFrame() }
        close(fds[0])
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
        #expect(prompts == [BrowserAssociationRequest(clientID: "new-client", name: "Chrome on Mac")])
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

    @Test func concurrentAssociateRejectsSameNonceReplayAndConcurrentDifferentNonce() async throws {
        let h = try Harness()
        var prompts = 0
        var resumeApproval: CheckedContinuation<Bool, Never>?
        let service = BrowserService(
            provider: h.provider,
            approveAssociation: { _ in
                prompts += 1
                return await withCheckedContinuation { resumeApproval = $0 }
            },
            confirmSave: { _ in .decline },
            now: { h.now }
        )
        let key1 = Data(repeating: 11, count: 32)
        let key2 = Data(repeating: 12, count: 32)
        let req1 = try BrowserRequest.signed(.associate, clientID: "client-a", key: key1,
                                             payload: BrowserPayload.Associate(key: key1.base64EncodedString(), name: "A"),
                                             nonce: "AAAAAAAAAAAAAAAAAAAAAA", date: h.now)
        let req2 = try BrowserRequest.signed(.associate, clientID: "client-b", key: key2,
                                             payload: BrowserPayload.Associate(key: key2.base64EncodedString(), name: "B"),
                                             nonce: "BBBBBBBBBBBBBBBBBBBBBB", date: h.now)

        let firstTask = Task { await service.handle(req1) }
        // Yield so firstTask enters approveAssociation.
        await Task.yield()
        #expect(prompts == 1)

        // Same nonce replayed while approval is in flight must be rejected as replayedNonce.
        #expect(await service.handle(req1).error == .replayedNonce)
        // Different concurrent associate while approval is pending must be denied.
        #expect(await service.handle(req2).error == .denied)
        #expect(prompts == 1)

        resumeApproval?.resume(returning: true)
        let firstResult = try await firstTask.value.result(BrowserResult.Associate.self, key: key1, nonce: req1.nonce)
        #expect(firstResult.clientID == "client-a")
    }

    @Test func unauthenticatedAssociateSpamNeverEvictsAuthenticatedClientNonces() async throws {
        let h = try Harness()
        let clientReq = try h.request(.status, BrowserPayload.Empty(), nonce: "CLIENTNONCE00000000001")
        #expect(await h.service.handle(clientReq).error == nil)

        // Flood unauthenticated .associate requests past maxAssociateNonces.
        let spamKey = Data(repeating: 0x55, count: 32)
        let payload = BrowserPayload.Associate(key: spamKey.base64EncodedString(), name: "Spam")
        for i in 0..<BrowserService.maxAssociateNonces {
            let r = try BrowserRequest.signed(.associate, clientID: "spam-client-\(i)", key: spamKey, payload: payload,
                                              nonce: String(format: "SPAMNONCE%013d", i), date: h.now)
            #expect(await h.service.handle(r).error == .denied)
        }
        // Further unauthenticated associate requests fail closed.
        let overflow = try BrowserRequest.signed(.associate, clientID: "spam-overflow", key: spamKey, payload: payload,
                                                 nonce: "SPAMNONCEOVERFLOW00000", date: h.now)
        #expect(await h.service.handle(overflow).error == .denied)

        // The authenticated client's earlier unexpired nonce MUST still be rejected on replay.
        #expect(await h.service.handle(clientReq).error == .replayedNonce)
        // And a fresh authenticated request from the client still succeeds.
        let fresh = try h.request(.status, BrowserPayload.Empty(), nonce: "CLIENTNONCE00000000002")
        #expect(try await h.service.handle(fresh).result(BrowserResult.Status.self, key: h.key, nonce: fresh.nonce).state == .unlocked)
    }

    @Test func authenticatedClientNonceCapFailsClosedUntilClockAdvances() async throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1,
                                                                            salt: Data(repeating: 1, count: 16)))
        let provider = TestProvider(vault)
        let key = Data((1...32).map { UInt8($0) })
        let clientID = "client-cap"
        @MainActor final class Clock { var now = Date(timeIntervalSince1970: 1_700_000_000) }
        let clock = Clock()
        let service = BrowserService(
            provider: provider,
            clients: [BrowserClient(id: clientID, name: "Chrome", key: key, associatedAt: clock.now)],
            approveAssociation: { _ in false },
            confirmSave: { _ in .decline },
            now: { clock.now }
        )

        var firstRequest: BrowserRequest?
        for i in 0..<BrowserService.maxClientNonces {
            let r = try BrowserRequest.signed(.status, clientID: clientID, key: key, payload: BrowserPayload.Empty(),
                                              nonce: String(format: "CAPNONCE%014d", i), date: clock.now)
            if firstRequest == nil { firstRequest = r }
            #expect(await service.handle(r).error == nil)
        }
        // Exceeding the unexpired cap fails closed instead of evicting older unexpired nonces.
        let extra = try BrowserRequest.signed(.status, clientID: clientID, key: key, payload: BrowserPayload.Empty(),
                                              nonce: "CAPNONCEOVERFLOW000000", date: clock.now)
        #expect(await service.handle(extra).error == .replayedNonce)
        #expect(await service.handle(firstRequest!).error == .replayedNonce)

        // Once the clock advances past maxClockSkew, expired nonces are pruned and fresh requests succeed again.
        clock.now = clock.now.addingTimeInterval(BrowserService.maxClockSkew + 1)
        let afterWindow = try BrowserRequest.signed(.status, clientID: clientID, key: key, payload: BrowserPayload.Empty(),
                                                    nonce: "CAPNONCEAFTERWINDOW000", date: clock.now)
        #expect(try await service.handle(afterWindow).result(BrowserResult.Status.self, key: key, nonce: afterWindow.nonce).state == .unlocked)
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
            .password.count == 20)
        #expect(try await h.send(.generatePassword, BrowserPayload.GeneratePassword(length: 2), as: BrowserResult.GeneratedPassword.self)
            .password.count == 8)
        #expect(try await h.send(.generatePassword, BrowserPayload.GeneratePassword(length: 40), as: BrowserResult.GeneratedPassword.self)
            .password.count == 40)

        // Passphrase mode defaults to 5 words and clamps to 4...12.
        let defaultPhrase = try await h.send(.generatePassword, BrowserPayload.GeneratePassword(mode: .passphrase),
                                             as: BrowserResult.GeneratedPassword.self).password
        #expect(defaultPhrase.split(separator: "-").count == 5)
        let minPhrase = try await h.send(.generatePassword, BrowserPayload.GeneratePassword(mode: .passphrase, wordCount: 1),
                                         as: BrowserResult.GeneratedPassword.self).password
        #expect(minPhrase.split(separator: "-").count == 4)
        let maxPhrase = try await h.send(.generatePassword, BrowserPayload.GeneratePassword(mode: .passphrase, wordCount: 25),
                                         as: BrowserResult.GeneratedPassword.self).password
        #expect(maxPhrase.split(separator: "-").count == 12)
    }

    @Test func getLoginsIncludesSignedWarningsOnLookAlikeDomainsAndOmitsWhenClean() async throws {
        let h = try Harness([
            login("GitHub", ["https://github.com"], password: "gh"),
            login("Apple", ["https://apple.com"], password: "ap"),
        ])

        // Clean exact match: warnings is nil and omitted from the signed JSON payload.
        let cleanReq = try h.request(.getLogins, BrowserPayload.Logins(url: "https://github.com/login"))
        let cleanResp = await h.service.handle(cleanReq)
        #expect(cleanResp.payload?.contains("warnings") == false)
        let cleanResult = try cleanResp.result(BrowserResult.Logins.self, key: h.key, nonce: cleanReq.nonce)
        #expect(cleanResult.logins.count == 1 && cleanResult.warnings == nil)

        // Look-alike phishing domain: credentials strictly withheld, signed warning returned.
        let phish = try await h.send(.getLogins, BrowserPayload.Logins(url: "https://github.com.evil.io/login"),
                                     as: BrowserResult.Logins.self)
        #expect(phish.logins.isEmpty)
        #expect(phish.warnings?.first?.kind == .deceptiveSubdomain)
        #expect(phish.warnings?.first?.similarToHost == "github.com")

        // Punycode homograph: credentials strictly withheld, signed warning returned.
        let puny = try await h.send(.getLogins, BrowserPayload.Logins(url: "https://xn--80ak6aa92e.com"),
                                    as: BrowserResult.Logins.self)
        #expect(puny.logins.isEmpty)
        #expect(puny.warnings?.first?.kind == .punycodeHomograph)
        #expect(puny.warnings?.first?.similarToHost == "apple.com")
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
        let server = BrowserSocketServer(path: path) { await service.handle(message: $0) }
        try server.start()

        var st = stat()
        #expect(lstat(path, &st) == 0 && st.st_mode & 0o777 == 0o600 && st.st_mode & S_IFMT == S_IFSOCK)

        // Chrome side: two requests on the host's stdin, then EOF.
        let first = try h.request(.getLogins, BrowserPayload.Logins(url: "https://bank.com"))
        let second = try h.request(.status, BrowserPayload.Empty())
        var stdinPipe: [Int32] = [0, 0], stdoutPipe: [Int32] = [0, 0]
        #expect(pipe(&stdinPipe) == 0 && pipe(&stdoutPipe) == 0)
        let writer = FrameChannel(fd: stdinPipe[1])
        try writer.writeFrame(JSONEncoder().encode(first))
        try writer.writeFrame(JSONEncoder().encode(second))
        close(stdinPipe[1])

        let (input, output) = (stdinPipe[0], stdoutPipe[1])
        let status = await Task.detached {
            NativeMessagingRelay.run(input: input, output: output, client: BrowserSocketClient(path: path))
        }.value
        close(output)
        #expect(status == 0)

        let reader = FrameChannel(fd: stdoutPipe[0])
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
        try FrameChannel(fd: stdinPipe[1]).writeFrame(Data("{}".utf8))
        close(stdinPipe[1])
        let status = NativeMessagingRelay.run(input: stdinPipe[0], output: stdoutPipe[1], client: BrowserSocketClient(path: path))
        close(stdoutPipe[1])
        #expect(status == 0)
        #expect(try FrameChannel(fd: stdoutPipe[0]).readFrame() == Data(#"{"error":"app-not-running"}"#.utf8))
        close(stdinPipe[0]); close(stdoutPipe[0])
    }

    @Test func relayRejectsOversizeFrameFromBrowser() throws {
        var stdinPipe: [Int32] = [0, 0], stdoutPipe: [Int32] = [0, 0]
        #expect(pipe(&stdinPipe) == 0 && pipe(&stdoutPipe) == 0)
        _ = Darwin.write(stdinPipe[1], [UInt8]([0x00, 0x00, 0x20, 0x00]), 4) // 2 MiB announced
        close(stdinPipe[1])
        let status = NativeMessagingRelay.run(input: stdinPipe[0], output: stdoutPipe[1], client: BrowserSocketClient(path: "/tmp/none"))
        close(stdoutPipe[1])
        #expect(status == 1)
        #expect(try FrameChannel(fd: stdoutPipe[0]).readFrame() == Data(#"{"error":"message-too-large"}"#.utf8))
        close(stdinPipe[0]); close(stdoutPipe[0])
    }

    @Test func serverReplacesStaleSocketButNotALiveOneOrAFile() throws {
        let path = Self.tempSocketPath()
        let dir = (path as NSString).deletingLastPathComponent
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        // A socket file nobody listens on, as left by a crash.
        let address = try SocketAddress(path)
        let stale = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(address.withSockaddr { bind(stale, $0, $1) } == 0)
        close(stale)

        let server = BrowserSocketServer(path: path) { $0 }
        try server.start()
        #expect(throws: BrowserSocketError.alreadyRunning) { try BrowserSocketServer(path: path) { $0 }.start() }
        #expect(try BrowserSocketClient(path: path).exchange(Data("echo".utf8)) == Data("echo".utf8))
        server.stop()

        FileManager.default.createFile(atPath: path, contents: Data("keep".utf8))
        #expect(throws: BrowserSocketError.pathOccupied) { try BrowserSocketServer(path: path) { $0 }.start() }
        #expect(FileManager.default.contents(atPath: path) == Data("keep".utf8))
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

    @Test func installsAndUninstallsFirefoxManifestWithAllowedExtensions() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "vkb-ff-manifest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let emailID = "vaultkeep@vaultkeep.dev"
        let guidID = "{12345678-1234-1234-1234-123456789abc}"
        let hostPath = "/Applications/VaultKeep.app/Contents/Helpers/vaultkeep-browser-host"

        let manifest = try FirefoxManifest(hostPath: hostPath, extensionIDs: [emailID, guidID])
        let written = try manifest.install(applicationSupport: root)
        #expect(written.path().hasSuffix("Mozilla/NativeMessagingHosts/dev.vaultkeep.browser.json"))

        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: written)) as! [String: Any]
        #expect(json["name"] as? String == "dev.vaultkeep.browser")
        #expect(json["type"] as? String == "stdio")
        #expect(json["path"] as? String == hostPath)
        #expect(json["allowed_extensions"] as? [String] == [emailID, guidID])
        #expect(json["allowed_origins"] == nil)

        #expect(try NativeHostManifest.uninstallFirefox(applicationSupport: root) == written)
        #expect(!FileManager.default.fileExists(atPath: written.path()))
        #expect(try NativeHostManifest.uninstallFirefox(applicationSupport: root) == nil)

        // NativeHostManifest convenience helpers work with optional Firefox ID.
        let chromeID = String(repeating: "a", count: 32)
        let chromeManifest = try NativeHostManifest(hostPath: hostPath, extensionIDs: [chromeID])
        let both = try chromeManifest.install(applicationSupport: root, firefoxExtensionID: emailID)
        #expect(both.count == 2)
        #expect(both.last == FirefoxManifest.manifestURL(applicationSupport: root))
        _ = try NativeHostManifest.uninstall(applicationSupport: root)
        #expect(try NativeHostManifest.uninstallFirefox(applicationSupport: root) == FirefoxManifest.manifestURL(applicationSupport: root))
    }

    @Test func rejectsBadFirefoxExtensionIDsAndRelativePaths() {
        for bad in [
            "",
            "not-an-id",
            "bad@localhost",
            "a/b@vaultkeep.dev",
            "a\\b@vaultkeep.dev",
            "space id@vaultkeep.dev",
            "ctrl\n@vaultkeep.dev",
            "{not-a-uuid}",
            "{12345678-1234-1234-1234-123456789abg}",
            String(repeating: "a", count: 32),
        ] {
            #expect(throws: FirefoxManifest.Error.invalidExtensionID(bad)) {
                try FirefoxManifest(hostPath: "/x", extensionIDs: [bad])
            }
        }
        #expect(throws: FirefoxManifest.Error.invalidExtensionID("")) {
            try FirefoxManifest(hostPath: "/x", extensionIDs: [])
        }
        #expect(throws: FirefoxManifest.Error.relativeHostPath("relative/host")) {
            try FirefoxManifest(hostPath: "relative/host", extensionIDs: ["vaultkeep@vaultkeep.dev"])
        }
    }
}
