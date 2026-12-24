#if os(macOS)
import Foundation
import LocalTransport
import Observation
import Security
import VaultBrowser
import VaultCore

/// Mac only: serves the Chrome extension through a `LocalSocketServer` and turns its association and save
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
    /// Counts logins from the browser that could not be saved, so the UI can show the app and its warning.
    public private(set) var failedSaveCount = 0

    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let onChange: @MainActor () -> Void
    @ObservationIgnored private let clientStore: KeychainValue<[BrowserClient]>
    @ObservationIgnored private var service: BrowserService!
    @ObservationIgnored private var server: LocalSocketServer?

    /// - Parameter onChange: called after a browser save changed the vault (e.g. to wake sync).
    public init(session: VaultSession, keychainAccessGroup: String?, onChange: @escaping @MainActor () -> Void) {
        self.session = session
        self.onChange = onChange
        clientStore = KeychainValue(service: "app.vaultkeep.browser-clients", account: "chrome",
                                    accessGroup: keychainAccessGroup)
        let stored = (try? clientStore.load()) ?? []
        clients = stored
        service = BrowserService(
            provider: self, clients: stored,
            approveAssociation: { [weak self] request in
                guard let self else { return false }
                return await withCheckedContinuation { self.pendingAssociation = .init(request: request, reply: $0) }
            },
            confirmSave: { [weak self] request in
                // One prompt at a time; a second submission while one is open is declined, never left hanging.
                guard let self, self.pendingSave == nil else { return .decline }
                return await withCheckedContinuation { self.pendingSave = .init(request: request, reply: $0) }
            },
            clientsDidChange: { [weak self] clients in self?.persist(clients) })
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

    public func start(socketPath: String = BrowserConfiguration.defaultSocketPath()) {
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

    public func answerAssociation(_ approved: Bool) {
        pendingAssociation?.reply.resume(returning: approved)
        pendingAssociation = nil
    }

    public func answerSave(_ decision: BrowserSaveDecision) {
        pendingSave?.reply.resume(returning: decision)
        pendingSave = nil
    }

    public func revoke(_ clientID: String) {
        service.revoke(clientID: clientID)
    }

    /// Writes the native messaging host manifests for `extensionIDs`, pointing at the host embedded in the app.
    public func installNativeHost(extensionIDs: [String]) throws -> [URL] {
        try NativeHostManifest.register(appBundle: Bundle.main.bundleURL, extensionIDs: extensionIDs)
    }

    private func persist(_ clients: [BrowserClient]) {
        self.clients = clients
        do {
            try clientStore.save(clients)
        } catch KeychainValue<[BrowserClient]>.Failure.keychain(errSecMissingEntitlement) {
            // Unsigned development build: the data-protection Keychain needs a signed app with a keychain access
            // group. Approvals then last until the app quits; the extension pairs again on its next request.
        } catch {
            serverError = "\(error)"
        }
    }
}
#endif
