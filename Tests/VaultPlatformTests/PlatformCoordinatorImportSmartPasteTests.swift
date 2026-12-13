import AuthenticationServices
import Foundation
import Security
import Synchronization
import Testing
@testable import VaultBrowser
@testable import VaultCore
@testable import VaultPlatform

// MARK: - Helpers

private func fastKDF() -> KDFParams {
    KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16))
}

#if os(macOS)
private final class MockBrowserClientStore: BrowserClientStoring {
    struct State {
        var clients: [BrowserClient]?
        var loadError: (any Error)?
        var saveError: (any Error)?
        var saveCalls: [[BrowserClient]] = []
    }

    private let state: Mutex<State>

    init(clients: [BrowserClient]? = nil, loadError: (any Error)? = nil, saveError: (any Error)? = nil) {
        self.state = Mutex(State(clients: clients, loadError: loadError, saveError: saveError))
    }

    func setSaveError(_ error: (any Error)?) {
        state.withLock { $0.saveError = error }
    }

    var savedSnapshots: [[BrowserClient]] {
        state.withLock { $0.saveCalls }
    }

    func load() throws -> [BrowserClient]? {
        try state.withLock { s in
            if let error = s.loadError { throw error }
            return s.clients
        }
    }

    func save(_ clients: [BrowserClient]) throws {
        try state.withLock { s in
            s.saveCalls.append(clients)
            if let error = s.saveError { throw error }
            s.clients = clients
        }
    }
}

@MainActor
private func makeTestSession() async throws -> (session: VaultSession, directory: URL) {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "vk-platform-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let session = VaultSession(
        store: VaultStore(directory: directory),
        autoLockInterval: nil,
        publishesAutoFillIdentities: false,
        observesSystemEvents: false
    )
    try await session.createVault(password: "test-master-passphrase", enableBiometrics: false, kdf: fastKDF())
    return (session, directory)
}

@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool, maxTicks: Int = 200) async {
    for _ in 0..<maxTicks {
        if condition() { return }
        await Task.yield()
    }
}

// MARK: - BrowserCoordinator Tests

@MainActor
@Suite struct BrowserCoordinatorTests {
    @Test func initIgnoresMissingEntitlementAndSurfacesOtherLoadErrors() async throws {
        let (session, dir) = try await makeTestSession()
        defer { try? FileManager.default.removeItem(at: dir) }

        let unsignedStore = MockBrowserClientStore(
            loadError: KeychainValue<[BrowserClient]>.Failure.keychain(errSecMissingEntitlement)
        )
        let unsignedCoordinator = BrowserCoordinator(session: session, clientStore: unsignedStore, onChange: {})
        defer { unsignedCoordinator.stop() }
        #expect(unsignedCoordinator.clients.isEmpty)
        #expect(unsignedCoordinator.serverError == nil)

        let corruptedStore = MockBrowserClientStore(
            loadError: KeychainValue<[BrowserClient]>.Failure.corrupted
        )
        let corruptedCoordinator = BrowserCoordinator(session: session, clientStore: corruptedStore, onChange: {})
        defer { corruptedCoordinator.stop() }
        #expect(corruptedCoordinator.clients.isEmpty)
        #expect(corruptedCoordinator.serverError?.contains("corrupted") == true)
    }

    @Test func concurrentAssociationDoesNotOverwriteOrLeakContinuation() async throws {
        let (session, dir) = try await makeTestSession()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = MockBrowserClientStore()
        let coordinator = BrowserCoordinator(session: session, clientStore: store, onChange: {}, now: { now })
        defer { coordinator.stop() }

        let key1 = Data(repeating: 0x11, count: 32)
        let key2 = Data(repeating: 0x22, count: 32)
        let req1 = try BrowserRequest.signed(
            .associate,
            clientID: "client-one",
            key: key1,
            payload: BrowserPayload.Associate(key: key1.base64EncodedString(), name: "Primary Profile"),
            date: now
        )
        let req2 = try BrowserRequest.signed(
            .associate,
            clientID: "client-two",
            key: key2,
            payload: BrowserPayload.Associate(key: key2.base64EncodedString(), name: "Secondary Profile"),
            date: now
        )

        let firstTask = Task { await coordinator.handle(req1) }
        await waitUntil { coordinator.pendingAssociation != nil }
        let pendingID = coordinator.pendingAssociation?.id
        #expect(coordinator.pendingAssociation?.request == BrowserAssociationRequest(clientID: "client-one", name: "Primary Profile"))

        // Direct concurrent prompt attempt returns false immediately without touching pendingAssociation.
        let directConcurrent = await coordinator.requestAssociation(
            BrowserAssociationRequest(clientID: "client-direct", name: "Direct")
        )
        #expect(directConcurrent == false)
        #expect(coordinator.pendingAssociation?.id == pendingID)

        // Concurrent wire request is denied immediately without touching pendingAssociation.
        let secondResponse = await coordinator.handle(req2)
        #expect(secondResponse == .failure(.denied))
        #expect(coordinator.pendingAssociation?.id == pendingID)

        // Approving clears pendingAssociation before resuming and persists the first client.
        coordinator.answerAssociation(true)
        #expect(coordinator.pendingAssociation == nil)

        // Extra answer calls are safe no-ops.
        coordinator.answerAssociation(false)

        let firstResponse = await firstTask.value
        let result = try firstResponse.result(BrowserResult.Associate.self, key: key1, nonce: req1.nonce)
        #expect(result.clientID == "client-one")
        #expect(coordinator.clients.map(\.id) == ["client-one"])
        #expect(store.savedSnapshots.last?.map(\.id) == ["client-one"])
    }

    @Test func stopCancelsPendingAssociationAndSaveContinuations() async throws {
        let (session, dir) = try await makeTestSession()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let existingKey = Data(repeating: 0x33, count: 32)
        let existingClient = BrowserClient(id: "existing-client", name: "Browser", key: existingKey, associatedAt: now)
        let store = MockBrowserClientStore(clients: [existingClient])
        let coordinator = BrowserCoordinator(session: session, clientStore: store, onChange: {}, now: { now })
        defer { coordinator.stop() }

        let newKey = Data(repeating: 0x44, count: 32)
        let assocReq = try BrowserRequest.signed(
            .associate,
            clientID: "pending-client",
            key: newKey,
            payload: BrowserPayload.Associate(key: newKey.base64EncodedString(), name: "Pending"),
            date: now
        )
        let saveReq = try BrowserRequest.signed(
            .saveLogin,
            clientID: existingClient.id,
            key: existingKey,
            payload: BrowserPayload.SaveLogin(url: "https://example.com/login", username: "alice", password: "secret-value"),
            date: now
        )

        let assocTask = Task { await coordinator.handle(assocReq) }
        let saveTask = Task { await coordinator.handle(saveReq) }

        await waitUntil { coordinator.pendingAssociation != nil && coordinator.pendingSave != nil }
        #expect(coordinator.pendingAssociation != nil)
        #expect(coordinator.pendingSave != nil)

        coordinator.stop()
        #expect(coordinator.pendingAssociation == nil)
        #expect(coordinator.pendingSave == nil)

        let assocResponse = await assocTask.value
        #expect(assocResponse == .failure(.denied))

        let saveResponse = await saveTask.value
        let saveOutcome = try saveResponse.result(BrowserResult.SaveLogin.self, key: existingKey, nonce: saveReq.nonce)
        #expect(saveOutcome.result == .declined)
        #expect(saveOutcome.id == nil)
        #expect(coordinator.clients.map(\.id) == [existingClient.id])
    }

    @Test func saveApprovalClearsPromptSavesVaultAndNotifiesOnChange() async throws {
        let (session, dir) = try await makeTestSession()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let key = Data(repeating: 0x55, count: 32)
        let client = BrowserClient(id: "save-client", name: "Browser", key: key, associatedAt: now)
        let store = MockBrowserClientStore(clients: [client])
        var changeCount = 0
        let coordinator = BrowserCoordinator(
            session: session,
            clientStore: store,
            onChange: { changeCount += 1 },
            now: { now }
        )
        defer { coordinator.stop() }

        let saveReq = try BrowserRequest.signed(
            .saveLogin,
            clientID: client.id,
            key: key,
            payload: BrowserPayload.SaveLogin(url: "https://example.com/login", username: "bob", password: "pw-value"),
            date: now
        )

        let saveTask = Task { await coordinator.handle(saveReq) }
        await waitUntil { coordinator.pendingSave != nil }
        let pending = try #require(coordinator.pendingSave)

        // Concurrent save prompt while one is open is immediately declined.
        let concurrentDecision = await coordinator.requestSave(pending.request)
        #expect(concurrentDecision == .decline)
        #expect(coordinator.pendingSave?.id == pending.id)

        coordinator.answerSave(.save(pending.request.draft))
        #expect(coordinator.pendingSave == nil)
        coordinator.answerSave(.decline) // idempotent

        let response = await saveTask.value
        let outcome = try response.result(BrowserResult.SaveLogin.self, key: key, nonce: saveReq.nonce)
        #expect(outcome.result == .saved)
        #expect(outcome.id != nil)
        #expect(changeCount == 1)
        #expect(session.vault?.credentials.count == 1)
    }

    @Test func persistDoesNotClobberActiveSocketError() async throws {
        let (session, dir) = try await makeTestSession()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let clientA = BrowserClient(id: "client-a", name: "A", key: Data(repeating: 1, count: 32), associatedAt: now)
        let clientB = BrowserClient(id: "client-b", name: "B", key: Data(repeating: 2, count: 32), associatedAt: now)
        let store = MockBrowserClientStore(clients: [clientA, clientB])
        let coordinator = BrowserCoordinator(session: session, clientStore: store, onChange: {}, now: { now })
        defer { coordinator.stop() }

        // Path longer than sockaddr_un.sun_path fails in SocketAddress init without touching the filesystem or sockets.
        coordinator.start(socketPath: "/" + String(repeating: "a", count: 200))
        let socketErr = try #require(coordinator.serverError)
        #expect(socketErr.contains("pathTooLong"))

        // Successful persist must NOT clear the active socket error.
        coordinator.revoke(clientA.id)
        #expect(coordinator.serverError == socketErr)

        // Failing persist also keeps the active socket error prioritized.
        store.setSaveError(KeychainValue<[BrowserClient]>.Failure.corrupted)
        coordinator.revoke(clientB.id)
        #expect(coordinator.serverError == socketErr)
    }

    @Test func persistenceErrorSurfacesAndClearsWhenNoSocketError() async throws {
        let (session, dir) = try await makeTestSession()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let clientA = BrowserClient(id: "client-a", name: "A", key: Data(repeating: 1, count: 32), associatedAt: now)
        let clientB = BrowserClient(id: "client-b", name: "B", key: Data(repeating: 2, count: 32), associatedAt: now)
        let store = MockBrowserClientStore(
            clients: [clientA, clientB],
            saveError: KeychainValue<[BrowserClient]>.Failure.corrupted
        )
        let coordinator = BrowserCoordinator(session: session, clientStore: store, onChange: {}, now: { now })
        defer { coordinator.stop() }

        #expect(coordinator.serverError == nil)
        coordinator.revoke(clientA.id)
        #expect(coordinator.serverError?.contains("corrupted") == true)

        // Unsigned errSecMissingEntitlement on save clears previous persistence error.
        store.setSaveError(KeychainValue<[BrowserClient]>.Failure.keychain(errSecMissingEntitlement))
        coordinator.revoke(clientB.id)
        #expect(coordinator.serverError == nil)
    }
}
#endif

// MARK: - SmartPasteParser Verification Tests

@Suite struct SmartPasteVerificationTests {
    @Test func verifiedURLsAcceptsValidAndRejectsMalformedOrUnmentioned() {
        let text = """
            Log in at https://Example.COM/login?next=%2Fhome or http://sub.example.com:8080/auth.
            Never mention otherhost.org.
            """
        let candidates = [
            " https://Example.COM/login?next=%2Fhome ",
            "https://Example.COM/login?next=%2Fhome", // duplicate after trim
            "http://sub.example.com:8080/auth",
            "",
            "   ",
            "https://example.com/a b",
            "https://example.com\n",
            "https://example.com\r\n",
            "https://example.com\t",
            "https://example.com\u{0000}",
            "https://example.com\u{0085}",
            "https://example.com\u{00A0}",
            "javascript:alert(1)",
            "ftp://example.com",
            "file:///etc/passwd",
            "data:text/html,example.com",
            "example.com",
            "//example.com",
            "https://user:pass@example.com",
            "https://user@example.com",
            "https://:pass@example.com",
            "https://@example.com",
            "https://example%2ecom/login",
            "https://example.com%2f.evil.com",
            "https://evil.com\\@example.com",
            "https://www..",
            "https://.",
            "https://unmentioned.example.org/login",
        ]

        let verified = SmartPasteParser.verifiedURLs(candidates, in: text)
        #expect(verified == [
            "https://Example.COM/login?next=%2Fhome",
            "http://sub.example.com:8080/auth",
        ])
    }

    @Test func verifyChecksVerbatimFieldsTOTPAndSanitizesTitle() throws {
        let text = """
            Site: https://portal.example.com
            User: alice@example.com
            Pass: S3cur3!Pass
            2FA: JBSWY3DPEHPK3PXP
            Note: Work account
            """
        let longTitle = " \u{0000}Portal\r\n\tTitle\u{007F} " + String(repeating: "x", count: 200)
        let candidate = SmartPasteParser.ModelCandidate(
            title: longTitle,
            urls: ["https://portal.example.com", "https://portal.example.com", "https://evil.example.net"],
            username: "alice@example.com",
            password: "S3cur3!Pass",
            totp: "JBSWY3DPEHPK3PXP",
            notes: "Work account"
        )

        let draft = try #require(SmartPasteParser.verify(candidate, in: text))
        #expect(draft.urls == ["https://portal.example.com"])
        #expect(draft.username == "alice@example.com")
        #expect(draft.password == "S3cur3!Pass")
        #expect(draft.totpSecret == "JBSWY3DPEHPK3PXP")
        #expect(draft.notes == "Work account")
        #expect(draft.title.count == SmartPasteParser.maxTitleCharacters)
        #expect(!draft.title.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }))
        #expect(draft.title.hasPrefix("PortalTitle "))
    }

    @Test func verifyRejectsEmptySecretTOTPAndHallucinatedSecrets() {
        let emptyTOTPUri = "otpauth://totp/a?secret="
        let text = "Token: \(emptyTOTPUri) site https://example.com"
        let emptyTOTPCandidate = SmartPasteParser.ModelCandidate(
            title: "Example",
            urls: ["https://example.com"],
            username: "hallucinated-user",
            password: "hallucinated-password",
            totp: emptyTOTPUri,
            notes: "hallucinated-note"
        )

        // All credentials either hallucinated or invalid empty-secret TOTP -> draft.isEmpty -> nil.
        #expect(SmartPasteParser.verify(emptyTOTPCandidate, in: text) == nil)

        // Same empty-secret TOTP alongside a valid verbatim username keeps the login but clears totpSecret.
        let withUserText = "alice \(emptyTOTPUri)"
        let partial = SmartPasteParser.verify(
            SmartPasteParser.ModelCandidate(title: "Example", username: "alice", totp: emptyTOTPUri),
            in: withUserText
        )
        #expect(partial?.username == "alice")
        #expect(partial?.totpSecret == "")
    }

    @Test func verifyAcceptsValidVerbatimTOTPOnlyDraft() throws {
        let secret = "JBSWY3DPEHPK3PXP"
        let text = "Authenticator backup key: \(secret)"
        let draft = try #require(SmartPasteParser.verify(
            SmartPasteParser.ModelCandidate(title: "Backup", totp: secret),
            in: text
        ))
        #expect(draft.totpSecret == secret)
        #expect(!draft.isEmpty)
    }

    @Test func verifyEnforcesInputLengthAndDraftCountLimits() {
        let prefix = String(repeating: "a", count: SmartPasteParser.maxModelInputCharacters)
        let text = prefix + " secret-beyond-limit"
        let beyondCandidate = SmartPasteParser.ModelCandidate(username: "secret-beyond-limit")
        #expect(SmartPasteParser.verify(beyondCandidate, in: text) == nil)

        let batchText = "alice s3cr3t"
        let candidates = (0..<(SmartPasteParser.maxModelDrafts + 5)).map { i in
            SmartPasteParser.ModelCandidate(title: "Login \(i)", username: "alice", password: "s3cr3t")
        }
        let verified = SmartPasteParser.verify(candidates, in: batchText)
        #expect(verified.count == SmartPasteParser.maxModelDrafts)
    }
}

// MARK: - CredentialExchangeSanitizer & Token Tests

@Suite struct CredentialExchangeSanitizerTests {
    @Test func sanitizeURLsEnforcesStrictRulesAndDeduplicates() {
        let inputs = [
            "https://example.com/login",
            "https://example.com/login",
            "http://example.org:8080/path?q=a%20b",
            " https://trimmed.example.net ",
            "",
            "   ",
            "https://example.com/space here",
            "https://example.com\n",
            "https://example.com\r",
            "https://example.com\t",
            "https://example.com\u{0000}",
            "https://example.com\u{009B}",
            "javascript:alert(1)",
            "ftp://example.com",
            "file:///etc/hosts",
            "example.com",
            "https://alice:pw@example.com",
            "https://alice@example.com",
            "https://:pw@example.com",
            "https://example%2ecom",
            "https://example.com%2f.attacker.test",
            "https://www..",
            "https://.",
        ]

        #expect(CredentialExchangeSanitizer.sanitizeURLs(inputs) == [
            "https://example.com/login",
            "http://example.org:8080/path?q=a%20b",
            "https://trimmed.example.net",
        ])
    }

    @Test func base32MatchesRFC4648VectorsWithoutPadding() {
        #expect(CredentialExchangeSanitizer.base32(Data()) == "")
        #expect(CredentialExchangeSanitizer.base32(Data("f".utf8)) == "MY")
        #expect(CredentialExchangeSanitizer.base32(Data("fo".utf8)) == "MZXQ")
        #expect(CredentialExchangeSanitizer.base32(Data("foo".utf8)) == "MZXW6")
        #expect(CredentialExchangeSanitizer.base32(Data("foob".utf8)) == "MZXW6YQ")
        #expect(CredentialExchangeSanitizer.base32(Data("fooba".utf8)) == "MZXW6YTB")
        #expect(CredentialExchangeSanitizer.base32(Data("foobar".utf8)) == "MZXW6YTBOI")
        #expect(Base32.decode(CredentialExchangeSanitizer.base32(Data("foobar".utf8))) == Data("foobar".utf8))
    }

    @Test func otpauthURIValidatesAndRoundTripsThroughTOTP() throws {
        let secret = Data("12345678901234567890".utf8)
        for (rawAlg, expectedAlg, digits, period) in [
            ("sha1", TOTP.Algorithm.sha1, 6, 30),
            ("SHA256", TOTP.Algorithm.sha256, 8, 60),
            ("sha512", TOTP.Algorithm.sha512, 10, 45),
        ] {
            let uri = try #require(CredentialExchangeSanitizer.otpauthURI(
                secret: secret,
                algorithm: rawAlg,
                digits: digits,
                period: period,
                issuer: "Acme",
                userName: "alice@example.com",
                fallbackLabel: "Fallback"
            ))
            let parsed = try #require(TOTP(uri))
            #expect(parsed.secret == secret)
            #expect(parsed.algorithm == expectedAlg)
            #expect(parsed.digits == digits)
            #expect(parsed.period == period)
            #expect(uri.contains("issuer=Acme"))
        }
    }

    @Test func otpauthURIRejectsInvalidParametersWithoutDowngrade() {
        let secret = Data("12345678901234567890".utf8)
        // Empty secret
        #expect(CredentialExchangeSanitizer.otpauthURI(
            secret: Data(), algorithm: "SHA1", digits: 6, period: 30,
            issuer: "Acme", userName: "alice", fallbackLabel: "Fallback"
        ) == nil)
        // Non-positive period
        #expect(CredentialExchangeSanitizer.otpauthURI(
            secret: secret, algorithm: "SHA1", digits: 6, period: 0,
            issuer: "Acme", userName: "alice", fallbackLabel: "Fallback"
        ) == nil)
        #expect(CredentialExchangeSanitizer.otpauthURI(
            secret: secret, algorithm: "SHA1", digits: 6, period: -30,
            issuer: "Acme", userName: "alice", fallbackLabel: "Fallback"
        ) == nil)
        // Out-of-range digits
        #expect(CredentialExchangeSanitizer.otpauthURI(
            secret: secret, algorithm: "SHA1", digits: 5, period: 30,
            issuer: "Acme", userName: "alice", fallbackLabel: "Fallback"
        ) == nil)
        #expect(CredentialExchangeSanitizer.otpauthURI(
            secret: secret, algorithm: "SHA1", digits: 11, period: 30,
            issuer: "Acme", userName: "alice", fallbackLabel: "Fallback"
        ) == nil)
        // Unsupported algorithms must be rejected, never silently downgraded to SHA1
        for badAlgorithm in ["MD5", "SHA384", "SHA-1", "", "unknown"] {
            #expect(CredentialExchangeSanitizer.otpauthURI(
                secret: secret, algorithm: badAlgorithm, digits: 6, period: 30,
                issuer: "Acme", userName: "alice", fallbackLabel: "Fallback"
            ) == nil)
        }
    }

    @Test func otpauthURISanitizesPathSegmentsAndOmitsEmptyIssuer() throws {
        let secret = Data("12345678901234567890".utf8)

        let sanitized = try #require(CredentialExchangeSanitizer.otpauthURI(
            secret: secret,
            algorithm: "sha256",
            digits: 6,
            period: 30,
            issuer: "Acme/Corp\r\n",
            userName: "alice/admin\u{0000}\t",
            fallbackLabel: "Fallback"
        ))
        let components = try #require(URLComponents(string: sanitized))
        #expect(components.path == "/Acme-Corp:alice-admin")
        #expect(components.queryItems?.first(where: { $0.name == "issuer" })?.value == "Acme-Corp")
        #expect(!sanitized.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }))
        #expect(TOTP(sanitized)?.secret == secret)

        let noIssuer = try #require(CredentialExchangeSanitizer.otpauthURI(
            secret: secret,
            algorithm: "sha1",
            digits: 6,
            period: 30,
            issuer: "  \n\t ",
            userName: "   ",
            fallbackLabel: "My/Service"
        ))
        let noIssuerComponents = try #require(URLComponents(string: noIssuer))
        #expect(noIssuerComponents.path == "/My-Service")
        #expect(noIssuerComponents.queryItems?.contains(where: { $0.name == "issuer" }) == false)
        #expect(TOTP(noIssuer)?.secret == secret)
    }

    @Test
    @available(macOS 26.0, iOS 26.0, *)
    func credentialExchangeTokenExtraction() {
        let expected = UUID()

        let uuidActivity = NSUserActivity(activityType: ASCredentialExchangeActivity)
        uuidActivity.userInfo = [ASCredentialImportToken: expected]
        #expect(CredentialExchangeImport.token(from: uuidActivity) == expected)

        let stringActivity = NSUserActivity(activityType: ASCredentialExchangeActivity)
        stringActivity.userInfo = [ASCredentialImportToken: expected.uuidString]
        #expect(CredentialExchangeImport.token(from: stringActivity) == expected)

        let wrongType = NSUserActivity(activityType: "app.vaultkeep.other")
        wrongType.userInfo = [ASCredentialImportToken: expected]
        #expect(CredentialExchangeImport.token(from: wrongType) == nil)

        let badToken = NSUserActivity(activityType: ASCredentialExchangeActivity)
        badToken.userInfo = [ASCredentialImportToken: "not-a-uuid"]
        #expect(CredentialExchangeImport.token(from: badToken) == nil)
    }
}
