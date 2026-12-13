#if os(macOS)
import Foundation
import Observation
import Security
import VaultBrowser
import VaultCore

/// Mac only: serves the Chrome extension through `BrowserSocketServer` and turns its association and save
/// requests into prompts the UI answers (`pendingAssociation`, `pendingSave`). Approved extension keys are
/// kept in the Keychain.
@MainActor
@Observable
public final class BrowserCoordinator: BrowserVaultProvider {
    public enum HostInstallError: Error, LocalizedError, Equatable, Sendable {
        case missingExecutable(String)

        public var errorDescription: String? {
            switch self {
            case .missingExecutable(let path):
                "The browser helper executable was not found or is not executable at \(path)."
            }
        }
    }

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
    @ObservationIgnored private let clientStore: KeychainValue<[BrowserClient]>
    @ObservationIgnored private var service: BrowserService!
    @ObservationIgnored private var server: BrowserSocketServer?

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
                // One prompt at a time; a second association request while one is open is declined, never left hanging.
                guard let self, self.pendingAssociation == nil else { return false }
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
            serverError = nil
        } catch {
            serverError = "\(error)"
        }
    }

    public func stop() {
        server?.stop()
        server = nil
        answerAssociation(false)
        answerSave(.decline)
    }

    // MARK: Prompts

    public func answerAssociation(_ approved: Bool) {
        let pending = pendingAssociation
        pendingAssociation = nil
        pending?.reply.resume(returning: approved)
    }

    public func answerSave(_ decision: BrowserSaveDecision) {
        let pending = pendingSave
        pendingSave = nil
        pending?.reply.resume(returning: decision)
    }

    public func revoke(_ clientID: String) {
        service.revoke(clientID: clientID)
    }

    /// Writes the native messaging host manifests for `extensionIDs`, pointing at the host embedded in the app.
    public func installNativeHost(extensionIDs: [String]) throws -> [URL] {
        let host = Bundle.main.bundleURL.appending(path: "Contents/Helpers/vaultkeep-browser-host")
        let hostPath = host.path(percentEncoded: false)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: hostPath, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              FileManager.default.isExecutableFile(atPath: hostPath)
        else {
            throw HostInstallError.missingExecutable(hostPath)
        }
        return try NativeHostManifest(hostPath: hostPath, extensionIDs: extensionIDs).install()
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
