#if os(macOS)
import Foundation
import LocalTransport
import Observation
import Security
import VaultBrowser
import VaultCore

/// Mac only: serves the Chrome extension through a `LocalSocketServer` and turns its association, save, add-site,
/// provider, card and sign-in requests into prompts the UI answers (`pendingAssociation`, `pendingSave`, `pendingAddSite`, `pendingCard`,
/// `pendingProvider`, `pendingSignIn`). Approved extension keys are kept in the Keychain.
@MainActor
@Observable
public final class BrowserCoordinator: BrowserVaultProvider {
    public struct ReconnectOffer {
        /// The browsers that start another copy's host.
        public let browsers: [NativeHostManifest.Browser]
        fileprivate let reconnect: () throws -> Void
    }

    public struct PendingAssociation: Identifiable {
        public let id: UUID
        public let request: BrowserAssociationRequest
        /// Approve was clicked, and the system is asking who did.
        public fileprivate(set) var isAuthenticating = false
        fileprivate let reply: CheckedContinuation<Bool, Never>
    }

    public struct PendingSave: Identifiable {
        /// Of this request alone, so that an answer meant for an older password does nothing.
        public var id: UUID { request.id }
        /// Stays when the same login is submitted again, so that the window keeps what the user typed into it.
        public let window: UUID
        public let request: BrowserSaveRequest
        fileprivate let reply: CheckedContinuation<BrowserSaveDecision, Never>
    }

    public struct PendingAddSite: Identifiable {
        public let id = UUID()
        public let request: BrowserAddSiteRequest
        fileprivate let reply: CheckedContinuation<UUID?, Never>
    }

    public struct PendingProvider: Identifiable {
        public let id = UUID()
        public let request: BrowserAddSiteRequest
        fileprivate let reply: CheckedContinuation<BrowserProvider?, Never>
    }

    public struct PendingCard: Identifiable {
        public let id = UUID()
        public let request: BrowserCardRequest
        fileprivate let reply: CheckedContinuation<BrowserCardDecision, Never>
    }

    public struct PendingSignIn: Identifiable {
        public let id: UUID
        public let request: BrowserSignInRequest
        fileprivate let reply: CheckedContinuation<UUID?, Never>
    }

    public private(set) var pendingAssociation: PendingAssociation?
    public private(set) var pendingAddSite: PendingAddSite?
    public private(set) var pendingProvider: PendingProvider?
    public private(set) var pendingSave: PendingSave?
    public private(set) var pendingCard: PendingCard?
    public private(set) var pendingSignIn: PendingSignIn?
    public private(set) var clients: [BrowserClient] = []
    /// Counts the times the browser asked again while a window was open, so the UI can bring it forward.
    public private(set) var askedAgainCount = 0
    public private(set) var serverError: String?
    /// Why the Keychain did not give the connected browsers, which are then not written over.
    public let unreadClients: String?
    /// Set while the user is offered to reconnect a browser that starts another copy's host (`checkRegistration`).
    public private(set) var reconnectOffer: ReconnectOffer?
    /// Counts logins from the browser that could not be saved, so the UI can show the app and its warning.
    public private(set) var failedSaveCount = 0

    /// How long the user has to answer a connect request.
    private static let connectTime = Duration.seconds(60)

    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let authentication: DeviceOwnerAuthentication
    @ObservationIgnored private let sleep: @MainActor (Duration) async -> Void
    @ObservationIgnored private var authenticating: Task<Void, Never>?
    @ObservationIgnored private let onChange: @MainActor () -> Void
    @ObservationIgnored private let clientStore: KeychainValue<[BrowserClient]>
    @ObservationIgnored private(set) var service: BrowserService!
    @ObservationIgnored private var server: LocalSocketServer?

    /// - Parameter onChange: called after a browser save changed the vault (e.g. to wake sync).
    public init(session: VaultSession, keychainAccessGroup: String?,
                keychainService: String = "app.vaultkeep.browser-clients",
                authentication: DeviceOwnerAuthentication = DeviceOwnerAuthentication(),
                sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) },
                onChange: @escaping @MainActor () -> Void) {
        self.session = session
        self.authentication = authentication
        self.sleep = sleep
        self.onChange = onChange
        clientStore = KeychainValue(service: keychainService, account: "chrome", accessGroup: keychainAccessGroup)
        var stored: [BrowserClient] = []
        var unread: String?
        do { stored = try clientStore.load() ?? [] } catch {
            if case KeychainValue<[BrowserClient]>.Failure.keychain = error { unread = "\(error)" }
        }
        unreadClients = unread
        clients = stored
        service = BrowserService(
            provider: self, clients: stored,
            approveAssociation: { [weak self] request in await self?.ask(request) ?? false },
            confirmSave: { [weak self] request in await self?.ask(request) ?? .decline },
            chooseLogin: { [weak self] request in
                guard let self else { return nil }
                self.session.noteActivity()
                return await withCheckedContinuation { self.pendingAddSite = .init(request: request, reply: $0) }
            },
            confirmCard: { [weak self] request in
                guard let self else { return .decline }
                self.session.noteActivity()
                return await withCheckedContinuation { self.pendingCard = .init(request: request, reply: $0) }
            },
            chooseProvider: { [weak self] request in
                guard let self else { return nil }
                self.session.noteActivity()
                return await withCheckedContinuation { self.pendingProvider = .init(request: request, reply: $0) }
            },
            chooseSignIn: { [weak self] request in await self?.ask(request) },
            showPrompt: { [weak self] in self?.askedAgainCount += 1 },
            clientsDidChange: { [weak self] clients in self?.persist(clients) })
        session.onLock { [weak self] in
            guard let self else { return }
            // Their windows show what is in the vault.
            if let pending = pendingSave { answerSave(pending.id, .locked) }
            if let pending = pendingAddSite { answerAddSite(pending.id, login: nil) }
            if let pending = pendingProvider { answerProvider(pending.id, nil) }
            if let pending = pendingCard { answerCard(pending.id, .decline) }
            if let pending = pendingSignIn { answerSignIn(pending.id, login: nil) }
            if let pending = pendingAssociation { finish(pending.id, approved: false) }
        }
    }

    // MARK: BrowserVaultProvider

    public var vault: UnlockedVault? { session.vault }

    public func vaultDidChange() throws {
        let revision = session.revision
        do {
            try session.save()
        } catch {
            // Not for a repeated login: only a new change that is at risk raises the revision.
            if session.revision != revision { failedSaveCount += 1 }
            throw error
        }
        onChange()
    }

    /// Not reported as a change to sync: the list is not sent to other devices.
    public func keepGeneratedPassword(_ password: String, site: String) throws {
        try session.save(adding: (password, site))
    }

    public func copy(_ secret: String) -> Bool {
        // A click on a copy button counts against auto-lock, as in the app. Locking would clear the copy at once.
        session.noteActivity()
        return session.clipboard.copy(secret)
    }

    // MARK: Server

    public func start(socketPath: String = BrowserConfiguration.socketPath()) {
        guard server == nil else { return }
        let service = service!
        let server = LocalSocketServer.browser(path: socketPath) { await service.handle(message: $0) }
        do {
            try server.start()
            self.server = server
            serverError = nil
        } catch {
            serverError = "\(error)"
        }
    }

    public func stop() {
        server?.stop()
        server = nil
    }

    // MARK: Prompts

    /// The user's answer to the connect prompt `id`. Allowing still needs the system to confirm who they are. An
    /// answer to a prompt that has closed does nothing.
    public func answerAssociation(_ id: PendingAssociation.ID, allow: Bool) {
        guard let pending = pendingAssociation, pending.id == id else { return }
        guard allow else { return finish(id, approved: false) }
        guard !pending.isAuthenticating else { return }
        pendingAssociation?.isAuthenticating = true
        let code = pending.request.code
        authenticating = Task { [authentication] in
            let approved = await authentication.confirm(
                "connect the browser that shows the code \(code.prefix(3)) \(code.suffix(3))")
            finish(id, approved: approved)
        }
    }

    /// Shows the prompt until the user answers, the time runs out, the vault locks or the browser stops waiting.
    private func ask(_ request: BrowserAssociationRequest) async -> Bool {
        let id = UUID()
        let timeout = Task { [sleep] in
            await sleep(Self.connectTime)
            guard !Task.isCancelled else { return }
            finish(id, approved: false)
        }
        defer { timeout.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { pendingAssociation = .init(id: id, request: request, reply: $0) }
        } onCancel: {
            Task { @MainActor in self.finish(id, approved: false) }
        }
    }

    /// Takes the connect prompt down, and the system's dialog with it.
    private func finish(_ id: PendingAssociation.ID, approved: Bool) {
        guard let pending = pendingAssociation, pending.id == id else { return }
        authenticating?.cancel()
        authenticating = nil
        pendingAssociation = nil
        pending.reply.resume(returning: approved)
    }

    /// Shows the login until the user answers or the vault locks. A prompt that is open already is about the same login,
    /// submitted before this.
    private func ask(_ request: BrowserSaveRequest) async -> BrowserSaveDecision {
        session.noteActivity()
        return await withCheckedContinuation { reply in
            let older = pendingSave
            pendingSave = .init(window: older?.window ?? UUID(), request: request, reply: reply)
            older?.reply.resume(returning: .superseded)
        }
    }

    /// An answer to a window that has closed, or to a request that a newer one replaced, does nothing.
    public func answerSave(_ id: PendingSave.ID, _ decision: BrowserSaveDecision) {
        guard let pending = pendingSave, pending.id == id else { return }
        pendingSave = nil
        pending.reply.resume(returning: decision)
    }

    /// The login that gets the site, or nil to add it to none. An answer to a window that has closed does nothing.
    public func answerAddSite(_ id: PendingAddSite.ID, login: UUID?) {
        guard let pending = pendingAddSite, pending.id == id else { return }
        pendingAddSite = nil
        pending.reply.resume(returning: login)
    }

    /// With what the user signs in, or nil to save nothing. An answer to a window that has closed does nothing.
    public func answerProvider(_ id: PendingProvider.ID, _ provider: BrowserProvider?) {
        guard let pending = pendingProvider, pending.id == id else { return }
        pendingProvider = nil
        pending.reply.resume(returning: provider)
    }

    /// An answer to a window that has closed does nothing.
    public func answerCard(_ id: PendingCard.ID, _ decision: BrowserCardDecision) {
        guard let pending = pendingCard, pending.id == id else { return }
        pendingCard = nil
        pending.reply.resume(returning: decision)
    }

    /// Shows the logins until the user answers, the vault locks or the browser stops waiting. Not counted as activity: a
    /// page asks this, and one that asks again and again must not keep the vault open.
    private func ask(_ request: BrowserSignInRequest) async -> UUID? {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { pendingSignIn = .init(id: id, request: request, reply: $0) }
        } onCancel: {
            Task { @MainActor in self.answerSignIn(id, login: nil) }
        }
    }

    /// The login to sign in with, or nil to leave it to the browser. An answer to a window that has closed does nothing.
    public func answerSignIn(_ id: PendingSignIn.ID, login: UUID?) {
        guard let pending = pendingSignIn, pending.id == id else { return }
        pendingSignIn = nil
        pending.reply.resume(returning: login)
    }

    public func revoke(_ clientID: String) {
        service.revoke(clientID: clientID)
    }

    /// Writes the native messaging host manifests for `extensionIDs`, pointing at the host embedded in the app.
    public func installNativeHost(extensionIDs: [String]) throws -> [URL] {
        let written = try NativeHostManifest.register(appBundle: Bundle.main.bundleURL, extensionIDs: extensionIDs)
        reconnectOffer = nil
        return written
    }

    /// Call once at launch: offers to reconnect if a browser's registration starts another copy's host. Changes
    /// nothing by itself.
    public func checkRegistration(appBundle: URL = Bundle.main.bundleURL,
                                  applicationSupport: URL = NativeHostManifest.applicationSupportDirectory,
                                  temporaryFolders: [String] = NativeHostManifest.temporaryFolders) {
        let browsers = NativeHostManifest.browsersStartingAnotherCopy(
            appBundle: appBundle, applicationSupport: applicationSupport, temporaryFolders: temporaryFolders)
        guard !browsers.isEmpty else { return }
        reconnectOffer = ReconnectOffer(browsers: browsers) {
            try NativeHostManifest.reconnect(appBundle: appBundle, applicationSupport: applicationSupport,
                                             temporaryFolders: temporaryFolders)
        }
    }

    /// The user's yes. The offer stays if a registration could not be written.
    public func reconnect() throws {
        try reconnectOffer?.reconnect()
        reconnectOffer = nil
    }

    /// Until the next launch.
    public func declineReconnect() {
        reconnectOffer = nil
    }

    private func persist(_ clients: [BrowserClient]) {
        self.clients = clients
        guard unreadClients == nil else { return }
        do {
            try clientStore.save(clients)
        } catch KeychainValue<[BrowserClient]>.Failure.keychain(errSecMissingEntitlement) {
            // Unsigned development build: the data-protection Keychain needs a signed app with a keychain access
            // group. Approvals then last until the app quits; after that the user clicks Connect in the extension again.
        } catch {
            serverError = "\(error)"
        }
    }
}
#endif
