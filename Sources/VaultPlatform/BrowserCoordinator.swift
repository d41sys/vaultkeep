#if os(macOS)
import Foundation
import Observation
import Security
import VaultBrowser
import VaultCore

protocol BrowserClientStoring: Sendable {
    func load() throws -> [BrowserClient]?
    func save(_ clients: [BrowserClient]) throws
}

private struct KeychainBrowserClientStore: BrowserClientStoring {
    let storage: KeychainValue<[BrowserClient]>

    func load() throws -> [BrowserClient]? {
        try storage.load()
    }

    func save(_ clients: [BrowserClient]) throws {
        try storage.save(clients)
    }
}

/// Mac only: serves the Chrome extension through `BrowserSocketServer` and turns its association and save
/// requests into prompts the UI answers (`pendingAssociation`, `pendingSave`). Approved extension keys are
/// kept in the Keychain.
@MainActor
@Observable
public final class BrowserCoordinator: BrowserVaultProvider {
    public struct PendingAssociation: Identifiable {
        public let id = UUID()
        public let request: BrowserAssociationRequest
        fileprivate let reply: CheckedContinuation<Bool, Never>
    }

    public struct PendingSave: Identifiable {
        public let id = UUID()
        public let request: BrowserSaveRequest
        fileprivate let reply: CheckedContinuation<BrowserSaveDecision, Never>
    }

    public private(set) var pendingAssociation: PendingAssociation?
    public private(set) var pendingSave: PendingSave?
    public private(set) var clients: [BrowserClient] = []
    public private(set) var serverError: String?

    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let onChange: @MainActor () -> Void
    @ObservationIgnored private let clientStore: any BrowserClientStoring
    @ObservationIgnored private var service: BrowserService!
    @ObservationIgnored private var server: BrowserSocketServer?
    @ObservationIgnored private var socketError: String?
    @ObservationIgnored private var persistenceError: String?

    /// - Parameter onChange: called after a browser save changed the vault (e.g. to wake sync).
    public convenience init(session: VaultSession, keychainAccessGroup: String?, onChange: @escaping @MainActor () -> Void) {
        self.init(
            session: session,
            clientStore: KeychainBrowserClientStore(storage: KeychainValue(
                service: "app.vaultkeep.browser-clients",
                account: "chrome",
                accessGroup: keychainAccessGroup
            )),
            onChange: onChange
        )
    }

    init(session: VaultSession, clientStore: any BrowserClientStoring, onChange: @escaping @MainActor () -> Void,
         now: @escaping () -> Date = Date.init) {
        self.session = session
        self.onChange = onChange
        self.clientStore = clientStore

        let stored: [BrowserClient]
        do {
            stored = try clientStore.load() ?? []
        } catch KeychainValue<[BrowserClient]>.Failure.keychain(errSecMissingEntitlement) {
            stored = []
        } catch {
            stored = []
            persistenceError = "\(error)"
        }
        clients = stored
        refreshServerError()

        service = BrowserService(
            provider: self, clients: stored,
            approveAssociation: { [weak self] request in
                guard let self else { return false }
                return await self.requestAssociation(request)
            },
            confirmSave: { [weak self] request in
                guard let self else { return .decline }
                return await self.requestSave(request)
            },
            clientsDidChange: { [weak self] clients in self?.persist(clients) },
            now: now)
    }

    // MARK: BrowserVaultProvider

    public var vault: UnlockedVault? { session.vault }

    public func vaultDidChange() throws {
        try session.save()
        onChange()
    }

    // MARK: Server

    public func start(socketPath: String = BrowserConfiguration.defaultSocketPath()) {
        guard server == nil else { return }
        let service = service!
        let server = BrowserSocketServer(path: socketPath) { await service.handle(message: $0) }
        do {
            try server.start()
            self.server = server
            socketError = nil
            refreshServerError()
        } catch {
            socketError = "\(error)"
            refreshServerError()
        }
    }

    public func stop() {
        server?.stop()
        server = nil
        cancelPendingPrompts()
    }

    func handle(_ request: BrowserRequest) async -> BrowserResponse {
        await service.handle(request)
    }

    // MARK: Prompts

    func requestAssociation(_ request: BrowserAssociationRequest) async -> Bool {
        // One prompt at a time; a second request while one is open is denied without overwriting the active continuation.
        guard pendingAssociation == nil else { return false }
        return await withCheckedContinuation { pendingAssociation = .init(request: request, reply: $0) }
    }

    func requestSave(_ request: BrowserSaveRequest) async -> BrowserSaveDecision {
        // One prompt at a time; a second submission while one is open is declined, never left hanging.
        guard pendingSave == nil else { return .decline }
        return await withCheckedContinuation { pendingSave = .init(request: request, reply: $0) }
    }

    public func answerAssociation(_ approved: Bool) {
        guard let pending = pendingAssociation else { return }
        pendingAssociation = nil
        pending.reply.resume(returning: approved)
    }

    public func answerSave(_ decision: BrowserSaveDecision) {
        guard let pending = pendingSave else { return }
        pendingSave = nil
        pending.reply.resume(returning: decision)
    }

    public func cancelPendingPrompts() {
        answerAssociation(false)
        answerSave(.decline)
    }

    public func revoke(_ clientID: String) {
        service.revoke(clientID: clientID)
    }

    /// Writes the native messaging host manifests for `extensionIDs`, pointing at the host embedded in the app.
    public func installNativeHost(extensionIDs: [String]) throws -> [URL] {
        let host = Bundle.main.bundleURL.appending(path: "Contents/Helpers/vaultkeep-browser-host")
        return try NativeHostManifest(hostPath: host.path(percentEncoded: false), extensionIDs: extensionIDs).install()
    }

    private func persist(_ clients: [BrowserClient]) {
        self.clients = clients
        do {
            try clientStore.save(clients)
            persistenceError = nil
        } catch KeychainValue<[BrowserClient]>.Failure.keychain(errSecMissingEntitlement) {
            // Unsigned development build: the data-protection Keychain needs a signed app with a keychain access
            // group. Approvals then last until the app quits; the extension pairs again on its next request.
            persistenceError = nil
        } catch {
            persistenceError = "\(error)"
        }
        refreshServerError()
    }

    private func refreshServerError() {
        serverError = socketError ?? persistenceError
    }
}
#endif
