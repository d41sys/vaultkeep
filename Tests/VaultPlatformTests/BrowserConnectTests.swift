#if os(macOS)
import Foundation
import LocalAuthentication
import Synchronization
import Testing
@testable import VaultBrowser
import VaultCore
@testable import VaultPlatform

/// Stands in for the system's authentication dialog.
final class Dialog: AuthenticationContext, Sendable {
    enum Behaviour: Sendable {
        case confirms
        case refuses
        /// The dialog stays up until it is taken down, and then says yes, as if the user had confirmed just then.
        case staysOpen
    }

    let behaviour: Behaviour
    private let closed = AsyncStream.makeStream(of: Void.self)
    private let asked = Mutex<[String]>([])
    private let takenDown = Atomic(false)

    init(_ behaviour: Behaviour) { self.behaviour = behaviour }

    var reasons: [String] { asked.withLock { $0 } }
    var wasTakenDown: Bool { takenDown.load(ordering: .sequentiallyConsistent) }

    func canEvaluatePolicy(_ policy: LAPolicy, error: NSErrorPointer) -> Bool { true }

    func evaluatePolicy(_ policy: LAPolicy, localizedReason: String) async throws -> Bool {
        asked.withLock { $0.append(localizedReason) }
        switch behaviour {
        case .confirms: return true
        case .refuses: throw LAError(.userCancel)
        case .staysOpen:
            for await _ in closed.stream {}
            return true
        }
    }

    func invalidate() {
        takenDown.store(true, ordering: .sequentiallyConsistent)
        closed.continuation.finish()
    }
}

/// Connecting a browser, from its request to what the app keeps.
@MainActor
@Suite struct BrowserConnectTests {
    @MainActor
    private final class App {
        let folder = TemporaryVaultFolder()
        let dialog: Dialog
        let session: VaultSession
        let browser: BrowserCoordinator
        /// One per prompt that started its timer: cancelling a wait ends its stream.
        private var timers: [AsyncStream<Void>.Continuation] = []
        let key = Data(repeating: 9, count: 32)

        init(_ behaviour: Dialog.Behaviour = .confirms) async throws {
            let dialog = Dialog(behaviour)
            self.dialog = dialog
            try folder.saveExampleVault()
            session = folder.session()
            try await session.unlock(password: TemporaryVaultFolder.password)
            var started: (AsyncStream<Void>.Continuation) -> Void = { _ in }
            browser = BrowserCoordinator(
                session: session, keychainAccessGroup: nil,
                // Never the app's own item.
                keychainService: "app.vaultkeep.tests.\(UUID().uuidString)",
                authentication: DeviceOwnerAuthentication { dialog },
                sleep: { _ in
                    let (timedOut, timer) = AsyncStream.makeStream(of: Void.self)
                    started(timer)
                    for await _ in timedOut {}
                },
                onChange: {})
            started = { [unowned self] in timers.append($0) }
        }

        /// Ends the time the user has to answer.
        func letTheTimeRunOut() { timers.forEach { $0.finish() } }

        /// Sends the request and waits for its prompt.
        func connect() async throws -> Task<BrowserResponse, Never> {
            let request = try BrowserRequest.signed(
                .associate, clientID: "client-001", key: key,
                payload: BrowserPayload.Associate(key: key.base64EncodedString(), name: "Chrome extension"))
            let service = browser.service!
            let response = Task { await service.handle(request) }
            while browser.pendingAssociation == nil { await Task.yield() }
            return response
        }

        /// The connected browser submits a new login; waits for the save prompt.
        func save() async throws -> (response: Task<BrowserResponse, Never>, nonce: String) {
            let request = try BrowserRequest.signed(
                .saveLogin, clientID: "client-001", key: key,
                payload: BrowserPayload.SaveLogin(url: "https://shop.example/signup", username: "alice",
                                                  password: "new-password", offersNever: true))
            let service = browser.service!
            let response = Task { await service.handle(request) }
            while browser.pendingSave == nil { await Task.yield() }
            return (response, request.nonce)
        }

        /// The connected browser asks to add its page's site; waits for the window.
        func addSite() async throws -> (response: Task<BrowserResponse, Never>, nonce: String) {
            let request = try BrowserRequest.signed(
                .addSite, clientID: "client-001", key: key,
                payload: BrowserPayload.AddSite(url: "https://shop.example/login"))
            let service = browser.service!
            let response = Task { await service.handle(request) }
            while browser.pendingAddSite == nil { await Task.yield() }
            return (response, request.nonce)
        }

        func added(_ add: (response: Task<BrowserResponse, Never>, nonce: String)) async throws -> BrowserResult.AddSite {
            try await add.response.value.result(BrowserResult.AddSite.self, key: key, nonce: add.nonce)
        }

        func outcome(of save: (response: Task<BrowserResponse, Never>, nonce: String)) async throws -> BrowserResult.SaveLogin.Outcome {
            try await save.response.value.result(BrowserResult.SaveLogin.self, key: key, nonce: save.nonce).result
        }

        /// Clicks Approve and waits for the system's dialog.
        func approve() async {
            browser.answerAssociation(browser.pendingAssociation!.id, allow: true)
            while dialog.reasons.isEmpty { await Task.yield() }
        }
    }

    @Test func approvingAsksTheSystemWhoTheUserIsAndThenKeepsTheBrowser() async throws {
        let app = try await App()
        let response = try await app.connect()
        let code = try #require(app.browser.pendingAssociation?.request.code)
        await app.approve()

        #expect(await response.value.error == nil)
        #expect(app.browser.clients.map(\.id) == ["client-001"])
        #expect(app.browser.pendingAssociation == nil)
        #expect(app.dialog.reasons == ["connect the browser that shows the code \(code.prefix(3)) \(code.suffix(3))"])
    }

    @Test func aClickAloneIsNotEnough() async throws {
        let app = try await App(.refuses)
        let response = try await app.connect()
        await app.approve()

        #expect(await response.value.error == .denied)
        #expect(app.browser.clients.isEmpty)
    }

    /// `refusal` is also what closing the prompt's window answers.
    enum Ending: CaseIterable { case refusal, lock, timeout, browserGone }

    /// Also when the system says yes after that.
    @Test(arguments: Ending.allCases)
    func noBrowserIsKeptOnceThePromptHasEnded(ending: Ending) async throws {
        let app = try await App(.staysOpen)
        let response = try await app.connect()
        let id = try #require(app.browser.pendingAssociation?.id)
        await app.approve()
        #expect(app.browser.pendingAssociation?.isAuthenticating == true)

        switch ending {
        case .refusal: app.browser.answerAssociation(id, allow: false)
        case .lock: app.session.lock()
        case .timeout: app.letTheTimeRunOut()
        case .browserGone: response.cancel()
        }

        #expect(await response.value.error == (ending == .lock ? .locked : .denied))
        #expect(app.dialog.wasTakenDown)
        #expect(app.browser.pendingAssociation == nil)
        #expect(app.browser.clients.isEmpty)
    }

    /// A window that closes late must not answer the request that came after its own.
    @Test func anAnswerToAnEarlierPromptDoesNothing() async throws {
        let app = try await App()
        let first = try await app.connect()
        let earlier = try #require(app.browser.pendingAssociation?.id)
        app.browser.answerAssociation(earlier, allow: false)
        _ = await first.value

        let second = try await app.connect()
        app.browser.answerAssociation(earlier, allow: true)
        app.browser.answerAssociation(earlier, allow: false)
        #expect(app.browser.pendingAssociation != nil)
        #expect(app.browser.pendingAssociation?.isAuthenticating == false)
        app.browser.answerAssociation(app.browser.pendingAssociation!.id, allow: false)
        _ = await second.value
        #expect(app.browser.clients.isEmpty)
    }

    @Test func closingTheSavePromptIsNotNeverForTheSite() async throws {
        let app = try await App()
        let response = try await app.connect()
        await app.approve()
        _ = await response.value
        let saved = app.session.vault!.credentials.count

        let closed = try await app.save()
        let earlier = try #require(app.browser.pendingSave?.id)
        app.browser.answerSave(earlier, .decline)
        #expect(try await app.outcome(of: closed) == .declined)

        let never = try await app.save()
        // A window that closes late answers nothing.
        app.browser.answerSave(earlier, .decline)
        app.browser.answerSave(try #require(app.browser.pendingSave?.id), .never)
        #expect(try await app.outcome(of: never) == .never)
        #expect(app.session.vault!.credentials.count == saved)
        #expect(app.browser.pendingSave == nil)
    }

    /// The answer is on disk before the browser hears it, and a window that closes late answers nothing.
    @Test func theChosenLoginGetsTheSiteInTheVaultFile() async throws {
        let app = try await App()
        let response = try await app.connect()
        await app.approve()
        _ = await response.value
        let id = app.session.vault!.credentials[0].id

        let first = try await app.addSite()
        let earlier = try #require(app.browser.pendingAddSite?.id)
        app.browser.answerAddSite(earlier, login: nil)
        #expect(try await app.added(first).result == .declined)

        let add = try await app.addSite()
        app.browser.answerAddSite(earlier, login: nil)
        app.browser.answerAddSite(try #require(app.browser.pendingAddSite?.id), login: id)
        #expect(try await app.added(add).result == .added)
        #expect(app.browser.pendingAddSite == nil)

        let reopened = app.folder.session()
        try await reopened.unlock(password: TemporaryVaultFolder.password)
        #expect(reopened.vault?[id]?.fills(on: "https://shop.example/login") == true)
    }

    /// Reported as locked, not as the user's no: the browser then lists the login as not saved.
    @Test func lockingClosesTheSavePromptAndSaysSo() async throws {
        let app = try await App()
        let response = try await app.connect()
        await app.approve()
        _ = await response.value

        let save = try await app.save()
        app.session.lock()
        try #require(app.browser.pendingSave == nil)
        #expect(await save.response.value.error == .locked)
    }

    /// The window lists the logins, so it does not stay up over a locked vault.
    @Test func lockingClosesTheWindowThatAddsASite() async throws {
        let app = try await App()
        let response = try await app.connect()
        await app.approve()
        _ = await response.value

        let add = try await app.addSite()
        app.session.lock()
        try #require(app.browser.pendingAddSite == nil)
        #expect(await add.response.value.error == .locked)
    }

    /// The window shows which card it is, and a yes given later must not reach a page that asked before.
    @Test func lockingClosesTheWindowThatAsksAboutACard() async throws {
        let app = try await App()
        let response = try await app.connect()
        await app.approve()
        _ = await response.value
        let vault = try #require(app.session.vault)
        let id = vault.add(CredentialDraft(title: "Everyday", kind: .card, card: CardDetails(number: "5555555555554444"))).id

        let request = try BrowserRequest.signed(
            .fillCard, clientID: "client-001", key: app.key,
            payload: BrowserPayload.FillCard(id: id, url: "https://shop.example/pay", asksForCode: true))
        let service = try #require(app.browser.service)
        let fill = Task { await service.handle(request) }
        while app.browser.pendingCard == nil { await Task.yield() }
        let asked = try #require(app.browser.pendingCard?.id)
        app.session.lock()
        #expect(app.browser.pendingCard == nil)
        app.browser.answerCard(asked, .fill(includingCode: true))
        #expect(await fill.value.error == .locked)
    }

    /// A page asks, not the user: that must not keep the vault open, and its window goes when nobody waits for it.
    @Test func theWindowForASignInGoesWithThePageAndKeepsNothingOpen() async throws {
        let app = try await App()
        let response = try await app.connect()
        await app.approve()
        _ = await response.value
        let vault = try #require(app.session.vault)
        _ = vault.add(CredentialDraft(title: "Router", urls: ["http://router.test"], username: "admin", password: "secret"))
        let service = try #require(app.browser.service)
        func ask() throws -> Task<BrowserResponse, Never> {
            let request = try BrowserRequest.signed(.signIn, clientID: "client-001", key: app.key,
                                                    payload: BrowserPayload.SignIn(url: "http://router.test/"))
            return Task { await service.handle(request) }
        }

        let before = ContinuousClock.now
        let first = try ask()
        while app.browser.pendingSignIn == nil { await Task.yield() }
        #expect(app.session.lastActivity < before)
        // Another page that asks is left to the browser, and brings nothing forward.
        #expect(await (try ask()).value.error == .busy)
        #expect(app.browser.askedAgainCount == 0)
        first.cancel()
        _ = await first.value
        #expect(app.browser.pendingSignIn == nil)

        let second = try ask()
        while app.browser.pendingSignIn == nil { await Task.yield() }
        app.session.lock()
        #expect(app.browser.pendingSignIn == nil)
        #expect(await second.value.error == .locked)
    }

    /// A window that opens is the user at work, so the vault does not lock under it at once. Any program of the user
    /// can ask to be connected, so that must not keep the vault open.
    @Test func onlyAnApprovedBrowsersWindowCountsAsActivity() async throws {
        let app = try await App()
        var before = ContinuousClock.now
        let response = try await app.connect()
        #expect(app.session.lastActivity < before)
        await app.approve()
        _ = await response.value

        before = .now
        let save = try await app.save()
        #expect(app.session.lastActivity >= before)
        app.browser.answerSave(try #require(app.browser.pendingSave?.id), .decline)
        _ = await save.response.value

        before = .now
        let add = try await app.addSite()
        #expect(app.session.lastActivity >= before)
        app.browser.answerAddSite(try #require(app.browser.pendingAddSite?.id), login: nil)
        _ = await add.response.value
    }


    @Test func askingToConnectWhileAWindowIsOpenDoesNotBringItForward() async throws {
        let app = try await App()
        let response = try await app.connect()
        await app.approve()
        _ = await response.value
        let save = try await app.save()

        let key = Data(repeating: 1, count: 32)
        let other = try BrowserRequest.signed(.associate, clientID: "client-002", key: key,
                                              payload: BrowserPayload.Associate(key: key.base64EncodedString(), name: "Other"))
        #expect(await app.browser.service!.handle(other).error == .busy)
        #expect(app.browser.askedAgainCount == 0)
        app.browser.answerSave(try #require(app.browser.pendingSave?.id), .decline)
        _ = await save.response.value
    }

}

/// The offer at launch to point Chrome at this copy.
@MainActor
@Suite struct BrowserReconnectTests {
    private let folder = TemporaryVaultFolder()
    private var support: URL { folder.store.directory.appending(path: "Application Support") }
    private var app: URL { folder.store.directory.appending(path: "VaultKeep.app") }
    private var manifest: URL { NativeHostManifest.manifestURL(for: .chrome, applicationSupport: support) }

    private func launch(registered: String) throws -> (BrowserCoordinator, Data) {
        let host = app.appending(path: "Contents/Helpers/vaultkeep-browser-host")
        try FileManager.default.createDirectory(at: host.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: host.path(percentEncoded: false), contents: Data(),
                                               attributes: [.posixPermissions: 0o755]))
        try NativeHostManifest(hostPath: registered, extensionIDs: []).install(applicationSupport: support)
        let browser = BrowserCoordinator(session: folder.session(), keychainAccessGroup: nil,
                                         keychainService: "vkb-test-\(UUID().uuidString)", onChange: {})
        browser.checkRegistration(appBundle: app, applicationSupport: support, temporaryFolders: [])
        return (browser, try Data(contentsOf: manifest))
    }

    private let other = "/Applications/Old/VaultKeep.app/Contents/Helpers/vaultkeep-browser-host"

    @Test func anotherCopysRegistrationIsOfferedAndOnlyAYesChangesIt() throws {
        let (browser, before) = try launch(registered: other)
        #expect(browser.reconnectOffer?.browsers == [.chrome])
        #expect(try Data(contentsOf: manifest) == before)
        try browser.reconnect()
        #expect(browser.reconnectOffer == nil)
        #expect(try Data(contentsOf: manifest) != before)
    }

    @Test func turningItDownChangesNothing() throws {
        let (browser, before) = try launch(registered: other)
        browser.declineReconnect()
        #expect(browser.reconnectOffer == nil)
        #expect(try Data(contentsOf: manifest) == before)
    }

    @Test func theOfferStaysWhenTheRegistrationCannotBeWritten() throws {
        let (browser, before) = try launch(registered: other)
        let hosts = manifest.deletingLastPathComponent().path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: hosts)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hosts) }
        #expect(throws: (any Error).self) { try browser.reconnect() }
        #expect(browser.reconnectOffer != nil)
        #expect(try Data(contentsOf: manifest) == before)
    }
}
#endif
