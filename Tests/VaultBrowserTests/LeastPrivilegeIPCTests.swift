import CryptoKit
import Foundation
import Testing
@testable import VaultBrowser
@testable import VaultCore

@MainActor @Suite struct LeastPrivilegeIPCTests {
    private func makeVault(_ drafts: [CredentialDraft]) throws -> UnlockedVault {
        let vault = try UnlockedVault.create(
            password: "pw",
            kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 2, count: 16))
        )
        for draft in drafts { vault.add(draft) }
        return vault
    }

    // MARK: list-logins & get-login

    @Test func listLoginsOmitsPasswordsAndGuardsEmptyTOTPSecrets() async throws {
        let vault = try makeVault([
            login("Bank", ["https://bank.example"], user: "alice", password: "super-secret-password",
                  totp: "JBSWY3DPEHPK3PXP"),
            login("EmptySteam", ["https://bank.example"], user: "steam-user", password: "steam-password",
                  totp: "steam://"),
            login("EmptyURI", ["https://bank.example"], user: "uri-user", password: "uri-password",
                  totp: "otpauth://totp/Bank:uri-user?secret="),
            login("Other", ["https://other.example"], user: "bob", password: "other-password"),
        ])
        let provider = TestProvider(vault)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let key = Data((1...32).map { UInt8($0) })
        let service = BrowserService(
            provider: provider,
            clients: [BrowserClient(id: "client-1", name: "Browser", key: key, associatedAt: now)],
            approveAssociation: { _ in false },
            confirmSave: { _ in .decline },
            now: { now }
        )

        let req = try BrowserRequest.signed(.listLogins, clientID: "client-1", key: key,
                                            payload: BrowserPayload.Logins(url: "https://sub.bank.example/login"), date: now)
        let response = await service.handle(req)
        let rawPayload = try #require(response.payload)
        #expect(!rawPayload.contains("\"password\""))
        #expect(!rawPayload.contains("super-secret-password"))
        #expect(!rawPayload.contains("steam-password"))
        #expect(!rawPayload.contains("uri-password"))

        let result = try response.result(BrowserResult.LoginSummaries.self, key: key, nonce: req.nonce)
        #expect(result.logins.count == 3)
        let byTitle = Dictionary(uniqueKeysWithValues: result.logins.map { ($0.title, $0) })
        #expect(byTitle["Bank"]?.hasTOTP == true)
        #expect(byTitle["EmptySteam"]?.hasTOTP == false)
        #expect(byTitle["EmptyURI"]?.hasTOTP == false)

        // Phishing/lookalike and HTTP downgrade match nothing.
        for url in ["https://bank.example.evil.io", "https://evilbank.example", "http://bank.example"] {
            let r = try BrowserRequest.signed(.listLogins, clientID: "client-1", key: key,
                                              payload: BrowserPayload.Logins(url: url), date: now)
            let listed = try await service.handle(r).result(BrowserResult.LoginSummaries.self, key: key, nonce: r.nonce)
            #expect(listed.logins.isEmpty, "\(url)")
        }

        // Bad URL rejected.
        let bad = try BrowserRequest.signed(.listLogins, clientID: "client-1", key: key,
                                            payload: BrowserPayload.Logins(url: "bank.example"), date: now)
        #expect(await service.handle(bad).error == .badRequest)

        // Locked vault rejected.
        provider.vault = nil
        let locked = try BrowserRequest.signed(.listLogins, clientID: "client-1", key: key,
                                               payload: BrowserPayload.Logins(url: "https://bank.example"), date: now)
        #expect(await service.handle(locked).error == .locked)
    }

    @Test func getLoginFetchesSingleMatchAndRefusesPhishing() async throws {
        let vault = try makeVault([
            login("Bank", ["https://bank.example"], user: "alice", password: "bank-secret", totp: "JBSWY3DPEHPK3PXP"),
            login("EmptyTOTP", ["https://bank.example"], user: "empty", password: "empty-secret", totp: "steam://"),
        ])
        let bankID = vault.credentials.first { $0.title.value == "Bank" }!.id
        let emptyID = vault.credentials.first { $0.title.value == "EmptyTOTP" }!.id
        let provider = TestProvider(vault)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let key = Data((1...32).map { UInt8($0) })
        let service = BrowserService(
            provider: provider,
            clients: [BrowserClient(id: "client-1", name: "Browser", key: key, associatedAt: now)],
            approveAssociation: { _ in false },
            confirmSave: { _ in .decline },
            now: { now }
        )

        let ok = try BrowserRequest.signed(.getLogin, clientID: "client-1", key: key,
                                           payload: BrowserPayload.GetLogin(id: bankID, url: "https://www.bank.example/signin"),
                                           date: now)
        let fetched = try await service.handle(ok).result(BrowserResult.Login.self, key: key, nonce: ok.nonce)
        #expect(fetched.id == bankID)
        #expect(fetched.username == "alice")
        #expect(fetched.password == "bank-secret")
        #expect(fetched.hasTOTP == true)

        let emptyReq = try BrowserRequest.signed(.getLogin, clientID: "client-1", key: key,
                                                 payload: BrowserPayload.GetLogin(id: emptyID, url: "https://bank.example"),
                                                 date: now)
        let emptyFetched = try await service.handle(emptyReq).result(BrowserResult.Login.self, key: key, nonce: emptyReq.nonce)
        #expect(emptyFetched.hasTOTP == false)

        for url in ["https://bank.example.evil.io", "https://evilbank.example", "http://bank.example"] {
            let phish = try BrowserRequest.signed(.getLogin, clientID: "client-1", key: key,
                                                  payload: BrowserPayload.GetLogin(id: bankID, url: url), date: now)
            #expect(await service.handle(phish).error == .notFound, "\(url)")
        }

        let unknown = try BrowserRequest.signed(.getLogin, clientID: "client-1", key: key,
                                                payload: BrowserPayload.GetLogin(id: UUID(), url: "https://bank.example"),
                                                date: now)
        #expect(await service.handle(unknown).error == .notFound)
    }

    // MARK: copy-secret & generate-password (copy: true)

    @Test func copySecretCopiesNativelyWithoutLeakingSecretOverIPC() async throws {
        let vault = try makeVault([
            login("Bank", ["https://bank.example"], user: "alice@bank.example", password: "top-secret-pw",
                  totp: "JBSWY3DPEHPK3PXP"),
            login("EmptySteam", ["https://bank.example"], user: "s", password: "p", totp: "steam://"),
            login("EmptyURI", ["https://bank.example"], user: "u", password: "p",
                  totp: "otpauth://totp/Bank:u?secret="),
        ])
        let bankID = vault.credentials.first { $0.title.value == "Bank" }!.id
        let emptySteamID = vault.credentials.first { $0.title.value == "EmptySteam" }!.id
        let emptyURIID = vault.credentials.first { $0.title.value == "EmptyURI" }!.id
        let provider = TestProvider(vault)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let key = Data((1...32).map { UInt8($0) })
        var copiedSecrets: [String] = []
        let service = BrowserService(
            provider: provider,
            clients: [BrowserClient(id: "client-1", name: "Browser", key: key, associatedAt: now)],
            approveAssociation: { _ in false },
            confirmSave: { _ in .decline },
            copyToClipboard: { secret in
                copiedSecrets.append(secret)
                return 90
            },
            now: { now }
        )

        let expectedTOTP = TOTP("JBSWY3DPEHPK3PXP")!.code(at: now)
        let cases: [(BrowserPayload.CopySecret.Field, String)] = [
            (.username, "alice@bank.example"),
            (.password, "top-secret-pw"),
            (.totp, expectedTOTP),
        ]

        for (field, expected) in cases {
            let req = try BrowserRequest.signed(
                .copySecret,
                clientID: "client-1",
                key: key,
                payload: BrowserPayload.CopySecret(id: bankID, url: "https://secure.bank.example", field: field),
                date: now
            )
            let response = await service.handle(req)
            let raw = try #require(response.payload)
            #expect(!raw.contains(expected), "secret must never be echoed back over IPC for \(field)")
            let result = try response.result(BrowserResult.Copied.self, key: key, nonce: req.nonce)
            #expect(result == BrowserResult.Copied(copied: true, clearAfterSeconds: 90))
        }
        #expect(copiedSecrets == ["alice@bank.example", "top-secret-pw", expectedTOTP])

        // Empty-secret TOTP entries must be refused without touching the clipboard.
        let countBeforeRefusals = copiedSecrets.count
        for id in [emptySteamID, emptyURIID] {
            let req = try BrowserRequest.signed(
                .copySecret,
                clientID: "client-1",
                key: key,
                payload: BrowserPayload.CopySecret(id: id, url: "https://bank.example", field: .totp),
                date: now
            )
            #expect(await service.handle(req).error == .notFound)
        }

        // Phishing URLs must be refused without touching the clipboard.
        for url in ["https://bank.example.evil.io", "https://evilbank.example", "http://bank.example"] {
            let req = try BrowserRequest.signed(
                .copySecret,
                clientID: "client-1",
                key: key,
                payload: BrowserPayload.CopySecret(id: bankID, url: url, field: .password),
                date: now
            )
            #expect(await service.handle(req).error == .notFound, "\(url)")
        }
        #expect(copiedSecrets.count == countBeforeRefusals)

        // When copyToClipboard is not wired, copy-secret returns copied: false cleanly.
        let unwired = BrowserService(
            provider: provider,
            clients: [BrowserClient(id: "client-1", name: "Browser", key: key, associatedAt: now)],
            approveAssociation: { _ in false },
            confirmSave: { _ in .decline },
            now: { now }
        )
        let unwiredReq = try BrowserRequest.signed(
            .copySecret,
            clientID: "client-1",
            key: key,
            payload: BrowserPayload.CopySecret(id: bankID, url: "https://bank.example", field: .password),
            date: now
        )
        let unwiredResult = try await unwired.handle(unwiredReq).result(BrowserResult.Copied.self, key: key, nonce: unwiredReq.nonce)
        #expect(unwiredResult == BrowserResult.Copied(copied: false, clearAfterSeconds: nil))
    }

    @Test func generatePasswordCopiesNativelyOnlyWhenCopyIsTrue() async throws {
        let provider = TestProvider(try makeVault([]))
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let key = Data((1...32).map { UInt8($0) })
        var copied: [String] = []
        let service = BrowserService(
            provider: provider,
            clients: [BrowserClient(id: "client-1", name: "Browser", key: key, associatedAt: now)],
            approveAssociation: { _ in false },
            confirmSave: { _ in .decline },
            copyToClipboard: { secret in
                copied.append(secret)
                return 60
            },
            now: { now }
        )

        let noCopy = try BrowserRequest.signed(.generatePassword, clientID: "client-1", key: key,
                                               payload: BrowserPayload.GeneratePassword(length: 24), date: now)
        let pw1 = try await service.handle(noCopy).result(BrowserResult.GeneratedPassword.self, key: key, nonce: noCopy.nonce).password
        #expect(pw1.count == 24)
        #expect(copied.isEmpty)

        let withCopy = try BrowserRequest.signed(.generatePassword, clientID: "client-1", key: key,
                                                 payload: BrowserPayload.GeneratePassword(length: 28, copy: true), date: now)
        let pw2 = try await service.handle(withCopy).result(BrowserResult.GeneratedPassword.self, key: key, nonce: withCopy.nonce).password
        #expect(pw2.count == 28)
        #expect(copied == [pw2])
    }

    // MARK: Two-level nonce caps & concurrent association

    @Test func associateNonceCapIsIsolatedFromAuthenticatedClientsAndPrunesOnExpiry() async throws {
        let provider = TestProvider(try makeVault([]))
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let clientKey = Data((1...32).map { UInt8($0) })
        let attackerKey = Data(repeating: 0xAA, count: 32)
        var promptCount = 0
        let service = BrowserService(
            provider: provider,
            clients: [BrowserClient(id: "client-1", name: "Trusted", key: clientKey, associatedAt: clock)],
            approveAssociation: { _ in
                promptCount += 1
                return false
            },
            confirmSave: { _ in .decline },
            now: { clock }
        )

        var firstAssoc: BrowserRequest?
        for i in 0..<BrowserService.maxAssociateNonces {
            let req = try BrowserRequest.signed(
                .associate,
                clientID: "attacker-\(i)",
                key: attackerKey,
                payload: BrowserPayload.Associate(key: attackerKey.base64EncodedString(), name: "Attacker"),
                nonce: String(format: "assoc-nonce-%08d", i),
                date: clock
            )
            if firstAssoc == nil { firstAssoc = req }
            #expect(await service.handle(req).error == .denied)
        }
        #expect(promptCount == BrowserService.maxAssociateNonces)

        // Cap reached: next unique .associate fails closed without prompting or evicting live nonces.
        let overflow = try BrowserRequest.signed(
            .associate,
            clientID: "attacker-overflow",
            key: attackerKey,
            payload: BrowserPayload.Associate(key: attackerKey.base64EncodedString(), name: "Overflow"),
            nonce: "assoc-nonce-overflow01",
            date: clock
        )
        #expect(await service.handle(overflow).error == .denied)
        #expect(promptCount == BrowserService.maxAssociateNonces)

        // Replaying an earlier live .associate nonce is still detected as a replay (never evicted).
        #expect(await service.handle(firstAssoc!).error == .replayedNonce)

        // Authenticated client is completely unaffected by unauthenticated .associate flooding.
        let status = try BrowserRequest.signed(.status, clientID: "client-1", key: clientKey,
                                               payload: BrowserPayload.Empty(), date: clock)
        let state = try await service.handle(status).result(BrowserResult.Status.self, key: clientKey, nonce: status.nonce).state
        #expect(state == .unlocked)

        // Advance past skew window: expired .associate nonces are pruned before enforcing cap.
        clock = clock.addingTimeInterval(BrowserService.maxClockSkew + 1)
        let afterExpiry = try BrowserRequest.signed(
            .associate,
            clientID: "fresh-client",
            key: attackerKey,
            payload: BrowserPayload.Associate(key: attackerKey.base64EncodedString(), name: "Fresh"),
            nonce: "assoc-nonce-after-exp1",
            date: clock
        )
        #expect(await service.handle(afterExpiry).error == .denied)
        #expect(promptCount == BrowserService.maxAssociateNonces + 1)
    }

    @Test func concurrentAssociateIsRejectedAndNonceIsRecordedBeforeAwaitingApproval() async throws {
        let provider = TestProvider(try makeVault([]))
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var pendingContinuation: CheckedContinuation<Bool, Never>?
        let service = BrowserService(
            provider: provider,
            approveAssociation: { _ in
                await withCheckedContinuation { continuation in
                    pendingContinuation = continuation
                }
            },
            confirmSave: { _ in .decline },
            now: { now }
        )

        let key1 = Data(repeating: 0x11, count: 32)
        let key2 = Data(repeating: 0x22, count: 32)
        let req1 = try BrowserRequest.signed(
            .associate,
            clientID: "client-a",
            key: key1,
            payload: BrowserPayload.Associate(key: key1.base64EncodedString(), name: "First"),
            nonce: "concurrent-nonce-0001",
            date: now
        )
        let req2 = try BrowserRequest.signed(
            .associate,
            clientID: "client-b",
            key: key2,
            payload: BrowserPayload.Associate(key: key2.base64EncodedString(), name: "Second"),
            nonce: "concurrent-nonce-0002",
            date: now
        )

        let firstTask = Task { @MainActor in await service.handle(req1) }
        while pendingContinuation == nil { await Task.yield() }

        // Same nonce replayed while approval is pending -> rejected as replayedNonce.
        #expect(await service.handle(req1).error == .replayedNonce)
        // Different concurrent .associate -> rejected as denied.
        #expect(await service.handle(req2).error == .denied)

        pendingContinuation?.resume(returning: true)
        let response1 = await firstTask.value
        let assoc = try response1.result(BrowserResult.Associate.self, key: key1, nonce: req1.nonce)
        #expect(assoc.clientID == "client-a")
    }

    @Test func authenticatedClientNonceCapFailsClosedPerClientAndPrunesOnExpiry() async throws {
        let provider = TestProvider(try makeVault([]))
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let key1 = Data(repeating: 0x31, count: 32)
        let key2 = Data(repeating: 0x32, count: 32)
        let service = BrowserService(
            provider: provider,
            clients: [
                BrowserClient(id: "client-1", name: "Browser 1", key: key1, associatedAt: clock),
                BrowserClient(id: "client-2", name: "Browser 2", key: key2, associatedAt: clock),
            ],
            approveAssociation: { _ in false },
            confirmSave: { _ in .decline },
            now: { clock }
        )

        var firstReq: BrowserRequest?
        for i in 0..<BrowserService.maxNoncesPerClient {
            let req = try BrowserRequest.signed(
                .status,
                clientID: "client-1",
                key: key1,
                payload: BrowserPayload.Empty(),
                nonce: String(format: "client-nonce-%08d", i),
                date: clock
            )
            if firstReq == nil { firstReq = req }
            #expect(await service.handle(req).error == nil)
        }

        // Next unique nonce for client-1 fails closed without evicting live nonces.
        let overflow = try BrowserRequest.signed(
            .status,
            clientID: "client-1",
            key: key1,
            payload: BrowserPayload.Empty(),
            nonce: "client-nonce-overflow1",
            date: clock
        )
        #expect(await service.handle(overflow).error == .denied)

        // First nonce is still tracked and rejected as replay.
        #expect(await service.handle(firstReq!).error == .replayedNonce)

        // Another client has its own independent nonce cap.
        let other = try BrowserRequest.signed(
            .status,
            clientID: "client-2",
            key: key2,
            payload: BrowserPayload.Empty(),
            nonce: "client2-nonce-000001",
            date: clock
        )
        #expect(await service.handle(other).error == nil)

        // Advance clock past skew window: expired nonces are pruned before cap check.
        clock = clock.addingTimeInterval(BrowserService.maxClockSkew + 1)
        let recovered = try BrowserRequest.signed(
            .status,
            clientID: "client-1",
            key: key1,
            payload: BrowserPayload.Empty(),
            nonce: "client-nonce-recovered",
            date: clock
        )
        #expect(await service.handle(recovered).error == nil)
    }

    // MARK: NativeHostManifest.install

    @Test func nativeHostManifestDoesNotFabricateUninstalledBrowsersAndIsIdempotent() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "vkb-least-priv-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        // Create an installed Brave profile directory and a regular file pretending to be Vivaldi.
        let braveProfile = root.appending(path: NativeHostManifest.Browser.brave.profileDirectory, directoryHint: .isDirectory)
        try fm.createDirectory(at: braveProfile, withIntermediateDirectories: true)
        let vivaldiFile = root.appending(path: NativeHostManifest.Browser.vivaldi.profileDirectory, directoryHint: .notDirectory)
        #expect(fm.createFile(atPath: vivaldiFile.path(percentEncoded: false), contents: Data("not a dir".utf8)))

        let manifest = try NativeHostManifest(
            hostPath: "/Applications/VaultKeep.app/Contents/Helpers/vaultkeep-browser-host",
            extensionIDs: [NativeHostManifest.developmentExtensionID]
        )

        let expected = [NativeHostManifest.Browser.chrome, .brave].map {
            NativeHostManifest.manifestURL(for: $0, applicationSupport: root)
        }
        let first = try manifest.install(applicationSupport: root)
        #expect(first == expected)

        // Calling install a second time succeeds cleanly when NativeMessagingHosts already exists.
        let second = try manifest.install(applicationSupport: root)
        #expect(second == expected)

        // Uninstalled non-Chrome browsers must NOT have had directories fabricated.
        for browser in NativeHostManifest.Browser.allCases where browser != .chrome && browser != .brave && browser != .vivaldi {
            let profile = root.appending(path: browser.profileDirectory, directoryHint: .isDirectory)
            #expect(!fm.fileExists(atPath: profile.path(percentEncoded: false)), "unexpected directory for \(browser)")
        }
        // Regular file at Vivaldi's profile path was left untouched.
        #expect(fm.contents(atPath: vivaldiFile.path(percentEncoded: false)) == Data("not a dir".utf8))
    }
}
