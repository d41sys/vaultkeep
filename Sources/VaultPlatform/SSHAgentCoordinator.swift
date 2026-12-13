#if os(macOS)
import Darwin
import Foundation
import Observation
import Security
import VaultCore

/// Mac-only coordinator for the opt-in local SSH agent (`SSHAgentSocketServer`).
///
/// Security invariants:
/// - Disabled by default (opt-in via `setEnabled(true)`).
/// - Entitlement-aware socket path resolution lives here in `VaultPlatform`, keeping `VaultCore` free of `Security`.
/// - Single `@MainActor` `resolvePending(id:approved:)` continuation guard with 60s default-deny timeout
///   and immediate deny on `vaultDidLock()` / `stop()`.
/// - Zero private-key caching: after approval succeeds, the credential is re-fetched live from `session.vault`,
///   validated against the requested key blob, signed, and all transient seed bytes are zeroized via `memset_s`.
@MainActor
@Observable
public final class SSHAgentCoordinator {
    public nonisolated static let defaultAppGroupID = "group.dev.vaultkeep"
    public nonisolated static let socketFileName = "ssh-agent.sock"
    public nonisolated static let socketPathEnvironmentKey = "VAULTKEEP_SSH_AUTH_SOCK"
    public nonisolated static let approvalTimeout: Duration = .seconds(60)
    private nonisolated static let enabledDefaultsKey = "VaultKeepSSHAgentEnabled"

    public struct PendingApproval: Identifiable, Sendable {
        public let id: UUID
        public let credentialID: UUID
        public let keyTitle: String
        public let fingerprintSHA256: String
        public let purpose: SSHSigningPurpose
        public let peer: SSHAgentPeerInfo
        public let requestedAt: Date
    }

    public private(set) var isEnabled: Bool
    public private(set) var isRunning = false
    public private(set) var socketPath: String
    public private(set) var pendingApproval: PendingApproval?
    public private(set) var serverError: String?

    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var server: SSHAgentSocketServer?
    @ObservationIgnored private var pendingContinuation: (
        id: UUID,
        continuation: CheckedContinuation<Bool, Never>,
        timeoutTask: Task<Void, Never>
    )?

    public init(
        session: VaultSession,
        appGroupID: String = defaultAppGroupID,
        socketPath: String? = nil,
        defaults: UserDefaults = .standard
    ) {
        self.session = session
        self.defaults = defaults
        self.socketPath = socketPath ?? Self.defaultSocketPath(appGroupID: appGroupID)
        self.isEnabled = defaults.bool(forKey: Self.enabledDefaultsKey)
    }

    // MARK: Socket Path Resolution (Entitlement-Aware)

    /// Resolves the default Unix socket path for the local SSH agent:
    /// 1. `$VAULTKEEP_SSH_AUTH_SOCK` if non-empty.
    /// 2. `~/Library/Group Containers/<appGroupID>/ssh-agent.sock` when signed with `appGroupID`.
    /// 3. `~/Library/Application Support/VaultKeep/ssh-agent.sock` for unsigned/development builds.
    /// Falls back to a short user-owned directory if a long home path would exceed `sockaddr_un.sun_path` (< 104 B).
    public nonisolated static func defaultSocketPath(
        appGroupID: String = defaultAppGroupID,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let override = environment[socketPathEnvironmentKey], !override.isEmpty {
            return override
        }
        let home = userHomeDirectory
        let preferred: String
        if isEntitled(toAppGroup: appGroupID) {
            preferred = home.appending(path: "Library/Group Containers/\(appGroupID)/\(socketFileName)")
                .path(percentEncoded: false)
        } else {
            preferred = home.appending(path: "Library/Application Support/VaultKeep/\(socketFileName)")
                .path(percentEncoded: false)
        }
        let maxBytes = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        if preferred.utf8.count < maxBytes {
            return preferred
        }
        let fallback = URL(filePath: NSTemporaryDirectory(), directoryHint: .isDirectory)
            .appending(path: "vk-ssh-\(Darwin.geteuid())/a.sock")
            .path(percentEncoded: false)
        return fallback
    }

    /// Shell export snippet for configuring `SSH_AUTH_SOCK`.
    public var shellExportSnippet: String {
        let escaped = socketPath.replacingOccurrences(of: "'", with: "'\\''")
        return "export SSH_AUTH_SOCK='\(escaped)'"
    }

    private nonisolated static func isEntitled(toAppGroup group: String) -> Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              let groups = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil)
        else { return false }
        return (groups as? [String])?.contains(group) ?? false
    }

    private nonisolated static var userHomeDirectory: URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(filePath: String(cString: dir), directoryHint: .isDirectory)
        }
        return URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)
    }

    // MARK: Lifecycle

    /// Starts the socket server ONLY if the user has explicitly opted in (`isEnabled == true`).
    public func startIfEnabled() {
        guard isEnabled else { return }
        start()
    }

    /// Toggles opt-in SSH agent serving and persists the preference.
    public func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        defaults.set(enabled, forKey: Self.enabledDefaultsKey)
        if enabled {
            start()
        } else {
            stop()
        }
    }

    public func start() {
        guard server == nil else { return }
        let path = socketPath
        let socketServer = SSHAgentSocketServer(
            path: path,
            listIdentities: { [weak self] in
                await self?.listIdentities() ?? []
            },
            sign: { [weak self] request in
                await self?.handleSignRequest(request)
            }
        )
        do {
            try socketServer.start()
            self.server = socketServer
            self.isRunning = true
            self.serverError = nil
        } catch {
            self.server = nil
            self.isRunning = false
            self.serverError = Self.describe(error)
        }
    }

    /// Stops serving, immediately denies any pending approval prompt, and unlinks the socket.
    public func stop() {
        denyPendingIfAny()
        server?.stop()
        server = nil
        isRunning = false
    }

    /// Called by `AppModel.observeSession()` whenever the vault locks; immediately denies any waiting prompt.
    public func vaultDidLock() {
        denyPendingIfAny()
    }

    // MARK: Approval Prompt Guard

    /// Answers the currently displayed signing approval request.
    public func answerApproval(_ approved: Bool) {
        guard let id = pendingApproval?.id else { return }
        resolvePending(id: id, approved: approved)
    }

    /// Single continuation resolution point: structurally prevents double-resume across user clicks,
    /// 60s timeout expiry, `vaultDidLock()`, and `stop()`.
    private func resolvePending(id: UUID, approved: Bool) {
        guard let current = pendingContinuation, current.id == id else { return }
        pendingContinuation = nil
        pendingApproval = nil
        current.timeoutTask.cancel()
        current.continuation.resume(returning: approved)
    }

    private func denyPendingIfAny() {
        if let current = pendingContinuation {
            resolvePending(id: current.id, approved: false)
        }
    }

    // MARK: Protocol Callbacks

    private func listIdentities() -> [SSHAgentIdentity] {
        guard let vault = session.vault else { return [] }
        return vault.credentials.compactMap { credential -> SSHAgentIdentity? in
            guard let publicKey = SSHKeyCodec.extractPublicKey(from: credential) else { return nil }
            let comment = publicKey.comment.isEmpty ? credential.title.value : publicKey.comment
            return SSHAgentIdentity(
                keyBlob: publicKey.wireBlob,
                comment: comment,
                fingerprintSHA256: publicKey.fingerprintSHA256
            )
        }
    }

    private func handleSignRequest(_ request: SSHAgentSignRequest) async -> Data? {
        // 1. Pre-check while unlocked: locate matching key metadata without caching private material.
        guard let vault = session.vault else { return nil }
        guard let match = vault.credentials.first(where: { credential in
            SSHKeyCodec.extractPublicKey(from: credential)?.wireBlob == request.keyBlob
        }),
        let publicKey = SSHKeyCodec.extractPublicKey(from: match) else {
            return nil
        }

        // One approval prompt at a time; concurrent requests fail closed rather than stacking prompts.
        guard pendingContinuation == nil else { return nil }

        let credentialID = match.id
        let title = match.title.value.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyTitle = title.isEmpty ? (publicKey.comment.isEmpty ? "SSH Key" : publicKey.comment) : title

        // 2. Request explicit user approval (default-deny after 60s or on vault lock / agent stop).
        let approved = await requestUserApproval(
            credentialID: credentialID,
            keyTitle: keyTitle,
            fingerprintSHA256: publicKey.fingerprintSHA256,
            purpose: request.purpose,
            peer: request.peer
        )
        guard approved else { return nil }

        // 3. Re-fetch live from `session.vault` AFTER approval returns `true` (never cache unlocked keys).
        guard let unlockedVault = session.vault,
              let freshCredential = unlockedVault[credentialID],
              let privateKeyPEM = SSHKeyCodec.extractPrivateKeyPEM(from: freshCredential) else {
            return nil
        }

        guard let signatureBlob = try? SSHKeyCodec.sign(
            data: request.data,
            expectedPublicKeyBlob: request.keyBlob,
            privateKeyPEM: privateKeyPEM
        ) else {
            return nil
        }

        session.noteActivity()
        return signatureBlob
    }

    private func requestUserApproval(
        credentialID: UUID,
        keyTitle: String,
        fingerprintSHA256: String,
        purpose: SSHSigningPurpose,
        peer: SSHAgentPeerInfo
    ) async -> Bool {
        let requestID = UUID()
        let approval = PendingApproval(
            id: requestID,
            credentialID: credentialID,
            keyTitle: keyTitle,
            fingerprintSHA256: fingerprintSHA256,
            purpose: purpose,
            peer: peer,
            requestedAt: Date()
        )

        return await withCheckedContinuation { continuation in
            let timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.approvalTimeout)
                self?.resolvePending(id: requestID, approved: false)
            }
            self.pendingApproval = approval
            self.pendingContinuation = (id: requestID, continuation: continuation, timeoutTask: timeoutTask)
        }
    }

    private static func describe(_ error: SSHAgentSocketError) -> String {
        switch error {
        case .alreadyRunning:
            return "Another SSH agent is already listening on this socket path."
        case .pathOccupied:
            return "The socket path already exists as a regular file."
        case .pathTooLong:
            return "The SSH agent socket path exceeds the system limit."
        case .insecureParentDirectory:
            return "The socket directory does not have owner-only permissions."
        case .system(let call, let code):
            return "Could not start the SSH agent (\(call): \(String(cString: strerror(code))))."
        }
    }
}
#endif
