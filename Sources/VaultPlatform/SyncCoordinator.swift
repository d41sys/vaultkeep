#if canImport(MultipeerConnectivity)
import Foundation
import Observation
import VaultCore
import VaultSync

/// Runs pairing and device-to-device sync for the app over `MultipeerTransport`.
///
/// Lifecycle: `start()` when the app becomes active, `stop()` when it resigns (iOS suspends networking anyway).
/// A connection stays open after a sync. Both sides sync again after a local change or every `resyncInterval`,
/// whichever comes first, and the protocol pairs the two runs up by itself.
///
/// A sync needs the unlocked vault, so a locked device keeps its connections but does not sync; its peer waits.
/// When the vault locks while a sync is waiting for the peer, that connection is dropped and reopened, because
/// the waiting sync holds the unlocked vault and nothing else can end it.
///
/// Each peer has at most one live connection: a new one replaces the old one. Every way a connection ends
/// (error, unpair, lock, replacement) also closes it in the transport, so the peer never waits on a dead channel.
///
/// Pairing keys live in the Keychain (`KeychainValue<SyncState>`). An invite pairs one device.
@MainActor
@Observable
public final class SyncCoordinator {
    /// Maximum concurrent unauthenticated connections held pending handshake/pairing.
    public static let maxPendingLinks = 16

    public enum PairingStatus: Equatable {
        case idle
        /// Show `invite.encoded` as a QR code until it expires.
        case hosting(PairingInvite)
        case joining(inviterName: String)
        case paired(deviceName: String)
        case failed(String)
    }

    public struct PeerStatus: Equatable {
        public var lastSync: Date?
        public var isConnected: Bool
        public var lastError: String?
    }

    public private(set) var pairedDevices: [PairedDevice] = []
    public private(set) var peers: [UUID: PeerStatus] = [:]
    public private(set) var pairingStatus = PairingStatus.idle
    /// Set when the Keychain could not be read or written.
    public private(set) var storageError: String?

    /// The live connection to one peer.
    private struct Link {
        /// Tells this connection's task apart from the one that replaced it.
        let token: UUID
        let connection: MultipeerTransport.Connection
        let task: Task<Void, Never>
        /// Wakes the sync loop; nil until the secure session is up.
        var wake: AsyncStream<Void>.Continuation?
        /// A `SyncEngine.sync` call is in flight and holds the unlocked vault.
        var isSyncing = false
    }

    @ObservationIgnored public let device: DeviceInfo
    @ObservationIgnored public var resyncInterval: Duration = .seconds(15)
    /// How long to wait before reconnecting after a connection closed, so a peer that keeps failing is not hammered.
    @ObservationIgnored public var reconnectDelay: Duration = .seconds(2)
    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let stateStore: KeychainValue<SyncState>
    @ObservationIgnored private var state: SyncState
    @ObservationIgnored private let transport: MultipeerTransport
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var activeInvite: PairingInvite?
    @ObservationIgnored private var joinInvite: PairingInvite?
    /// Authenticated peer links only; replaced only after `SecureSession` authenticates.
    @ObservationIgnored private var links: [UUID: Link] = [:]
    /// Unauthenticated connections awaiting pairing or `SecureSession` authentication, keyed by `Link.token`.
    @ObservationIgnored private var pendingLinks: [UUID: Link] = [:]

    var pendingLinkCount: Int { pendingLinks.count }
    var activeLinkCount: Int { links.count }
    var hasJoinInvite: Bool { joinInvite != nil }

    func acceptConnectionForTesting(_ connection: MultipeerTransport.Connection) {
        accept(connection)
    }

    func addPairedDeviceForTesting(_ paired: PairedDevice) {
        state.add(paired)
        pairedDevices = Self.sorted(state)
    }

    public init(session: VaultSession, device: DeviceInfo, keychainAccessGroup: String?) {
        self.session = session
        self.device = device
        stateStore = KeychainValue(service: "app.vaultkeep.sync-state", account: device.id.uuidString,
                                   accessGroup: keychainAccessGroup)
        var loaded = SyncState()
        var loadError: String?
        do { loaded = try stateStore.load() ?? SyncState() } catch { loadError = "\(error)" }
        state = loaded
        storageError = loadError
        transport = MultipeerTransport(device: device, pairedDeviceIDs: Set(loaded.pairedDevices.keys))
        pairedDevices = Self.sorted(loaded)
    }

    // MARK: Lifecycle

    public func start() {
        transport.start()
        transport.connectDiscoveredPeers()
        guard listener == nil else { return }
        let connections = transport.connections
        listener = Task { [weak self] in
            for await connection in connections {
                guard let self else { return }
                self.accept(connection)
            }
        }
    }

    public func stop() {
        for link in pendingLinks.values { link.task.cancel() }
        pendingLinks = [:]
        for link in links.values { link.task.cancel() }
        links = [:]
        for id in peers.keys { peers[id]?.isConnected = false }
        transport.stop()
    }

    /// Call after any local change, and after unlocking, so connected peers sync now instead of at the next
    /// interval. Also retries peers whose last connection failed.
    public func vaultDidChange() {
        for link in links.values { link.wake?.yield() }
        transport.connectDiscoveredPeers()
    }

    /// Call when the vault locks: ends the syncs that still hold it and withdraws any active pairing invite
    /// and in-flight hosting connections.
    public func vaultDidLock() {
        for (peer, link) in links where link.isSyncing { drop(peer) }
        dropPending { $0.connection.purpose == .hostPairing }
        if case .hosting = pairingStatus { cancelPairing() }
    }

    // MARK: Pairing

    /// Shows a fresh invite on this device (it must have an unlocked vault). Valid for 5 minutes, one device.
    public func beginHosting() throws {
        guard session.vault != nil else { throw VaultSession.SessionError.locked }
        let invite = PairingInvite(inviter: device)
        activeInvite = invite
        pairingStatus = .hosting(invite)
        transport.setPairingMode(.hosting)
    }

    /// Connects to the device that shows `scannedText`. On a device without a vault, pairing installs the
    /// inviter's vault (`VaultSession.adoptJoinedVault`); it then opens with the inviter's master password.
    public func join(scannedText: String) throws {
        let invite = try PairingInvite(scanned: scannedText)
        guard !invite.isExpired() else { throw SyncError.inviteExpired }
        joinInvite = invite
        pairingStatus = .joining(inviterName: invite.deviceName)
        transport.setPairingMode(.joining(inviterID: invite.deviceID))
        start()
    }

    public func cancelPairing() {
        activeInvite = nil
        joinInvite = nil
        pairingStatus = .idle
        transport.setPairingMode(.off)
        dropPending { $0.connection.purpose == .hostPairing || $0.connection.purpose == .joinPairing }
    }

    public func unpair(_ id: UUID) {
        state.remove(id)
        peers[id] = nil
        persist()
        drop(id)
        dropPending { $0.connection.peerDeviceID == id }
    }

    // MARK: Connections

    private func accept(_ connection: MultipeerTransport.Connection) {
        guard pendingLinks.count < Self.maxPendingLinks else {
            transport.disconnect(connection)
            return
        }
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(connection, token: token)
        }
        pendingLinks[token] = Link(token: token, connection: connection, task: task)
    }

    /// Promotes a verified pending link into `links[peer]`, replacing any prior authenticated link for `peer`.
    private func promote(token: UUID, for peer: UUID) -> Bool {
        guard !Task.isCancelled, state.pairedDevices[peer] != nil,
              let link = pendingLinks.removeValue(forKey: token)
        else { return false }
        if let existing = links[peer] {
            existing.task.cancel()
            transport.disconnect(existing.connection)
        }
        links[peer] = link
        return true
    }

    /// Cancels the peer's authenticated connection task and closes its channel on both devices.
    private func drop(_ peer: UUID) {
        guard let link = links[peer] else { return }
        link.task.cancel()
        transport.disconnect(link.connection)
    }

    /// Cancels and disconnects every pending link matching `predicate`.
    private func dropPending(where predicate: (Link) -> Bool) {
        let matching = pendingLinks.values.filter(predicate)
        for link in matching {
            pendingLinks.removeValue(forKey: link.token)
            link.task.cancel()
            transport.disconnect(link.connection)
        }
    }

    private func run(_ connection: MultipeerTransport.Connection, token: UUID) async {
        let peer = connection.peerDeviceID
        var failure: (any Error)?
        do { try await serve(connection, token: token) } catch { failure = error }
        transport.disconnect(connection)

        let closedQuietly = failure == nil || failure is CancellationError || failure as? SyncError == .channelClosed
        if pendingLinks.removeValue(forKey: token) != nil {
            // Connection failed before `SecureSession` authenticated; never disturb an active authenticated link.
            let shouldRetryJoin = connection.purpose == .joinPairing && joinInvite != nil
            let shouldRetrySync = links[peer] == nil && state.pairedDevices[peer] != nil && closedQuietly
            if shouldRetryJoin || shouldRetrySync {
                try? await Task.sleep(for: reconnectDelay)
                transport.connectDiscoveredPeers()
            }
            return
        }

        // A newer authenticated connection to this peer owns its state now.
        guard links[peer]?.token == token else { return }
        links[peer] = nil

        if state.pairedDevices[peer] != nil {
            if closedQuietly {
                peers[peer]?.isConnected = false
            } else if let failure {
                peers[peer] = PeerStatus(lastSync: peers[peer]?.lastSync, isConnected: false,
                                         lastError: Self.describe(failure))
            }
        }
        // The peer may still be nearby: it locked, restarted, or dropped the connection on its side.
        if closedQuietly {
            try? await Task.sleep(for: reconnectDelay)
            transport.connectDiscoveredPeers()
        }
    }

    private func serve(_ connection: MultipeerTransport.Connection, token: UUID) async throws {
        let paired: PairedDevice
        switch connection.purpose {
        case .hostPairing:
            paired = try await hostPairing(over: connection.channel)
        case .joinPairing:
            paired = try await joinPairing(over: connection.channel)
        case .sync:
            guard let known = state.pairedDevices[connection.peerDeviceID] else {
                throw SyncError.unknownDevice(connection.peerDeviceID)
            }
            paired = known
        }
        try await syncLoop(over: connection.channel, with: paired, token: token)
    }

    /// Until a device proves it knows the code, a failed attempt leaves the invite valid: the failure may come
    /// from a stranger nearby, who can connect and even send a refusal. The first device that proves it claims
    /// the invite, before the vault is sent to it; any other device with the same code is refused.
    private func hostPairing(over channel: any SyncChannel) async throws -> PairedDevice {
        guard let invite = activeInvite else { throw SyncError.inviteExpired }
        guard let vault = session.vault else { throw VaultSession.SessionError.locked }
        var claimed = false
        do {
            let paired = try await Pairing.host(invite, identity: vault.identity, over: channel) { @MainActor [weak self] in
                guard let self, self.activeInvite == invite, self.session.vault != nil else { return false }
                self.activeInvite = nil
                claimed = true
                return true
            }
            didPair(paired)
            return paired
        } catch {
            // The device that claimed the invite did not finish: this code is used up, so say so.
            if claimed { failPairing(error) }
            throw error
        }
    }

    private func joinPairing(over channel: any SyncChannel) async throws -> PairedDevice {
        guard let invite = joinInvite else { throw SyncError.invalidInvite }
        if invite.isExpired() {
            failPairing(SyncError.inviteExpired)
            throw SyncError.inviteExpired
        }
        do {
            let result = try await Pairing.join(invite, as: device, currentVaultID: try currentVaultID(), over: channel)
            guard joinInvite == invite else { throw CancellationError() }
            if case .noVault = session.state {
                try session.adoptJoinedVault(try UnlockedVault.join(result.identity))
            }
            joinInvite = nil
            didPair(result.device)
            return result.device
        } catch {
            // Keep `joinInvite` alive across unauthenticated / spoofed peer failures until expiry, explicit
            // cancel, or successful authenticated join. Only fail pairing on expiry or local vault errors.
            if invite.isExpired() {
                if joinInvite == invite { failPairing(SyncError.inviteExpired) }
            } else if error is VaultSession.SessionError || error as? SyncError == .vaultMismatch {
                if joinInvite == invite { failPairing(error) }
            }
            throw error
        }
    }

    /// After pairing, the device with the smaller id string initiates, matching the transport's rule for syncs.
    private func syncLoop(over channel: any SyncChannel, with paired: PairedDevice, token: UUID) async throws {
        let secure = device.id.uuidString < paired.id.uuidString
            ? try await SecureSession.initiate(over: channel, as: device.id, to: paired)
            : try await SecureSession.accept(over: channel, as: device.id, pairedDevices: state.pairedDevices)
        guard secure.peerDeviceID == paired.id else { throw SyncError.unexpectedDevice(secure.peerDeviceID) }
        guard promote(token: token, for: paired.id) else { throw CancellationError() }

        // One buffered wakeup is enough: a round syncs everything that changed before it started.
        let (wakeups, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        links[paired.id]?.wake = wake
        var timer: Task<Void, Never>?
        defer {
            timer?.cancel()
            wake.finish()
        }
        peers[paired.id] = PeerStatus(lastSync: peers[paired.id]?.lastSync, isConnected: true, lastError: nil)

        wake.yield()
        // Ends when this task is cancelled: replaced by a newer connection, unpaired, dropped on lock, or stopped.
        for await _ in wakeups {
            timer?.cancel()
            if let vault = session.vault, state.pairedDevices[paired.id] != nil {
                try await syncOnce(vault, over: secure, with: paired.id, token: token)
            }
            let interval = resyncInterval
            timer = Task {
                guard (try? await Task.sleep(for: interval)) != nil else { return }
                wake.yield()
            }
        }
    }

    private func syncOnce(_ vault: UnlockedVault, over secure: SecureSession, with peer: UUID, token: UUID) async throws {
        links[peer]?.isSyncing = true
        defer { if links[peer]?.token == token { links[peer]?.isSyncing = false } }
        let summary = try await SyncEngine.sync(vault, over: secure, state: state)
        // The peer may have answered long after this call started. If the vault locked, or was unlocked again as
        // a new object, what was merged is gone with the old one. Keeping the old watermark makes the peer send
        // it again.
        guard session.vault === vault else { return }
        // Written to disk before the watermark moves, so a failed save cannot lose what the peer sent.
        if !summary.changedIDs.isEmpty || summary.passwordChanged { try session.save() }
        let before = state
        state.record(summary)
        if state != before { persist() }
        if state.pairedDevices[peer] != nil {
            peers[peer] = PeerStatus(lastSync: Date(), isConnected: true, lastError: nil)
        }
    }

    private func didPair(_ device: PairedDevice) {
        state.add(device)
        persist()
        transport.setPairingMode(.off)
        pairingStatus = .paired(deviceName: device.name)
    }

    private func failPairing(_ error: any Error) {
        activeInvite = nil
        joinInvite = nil
        pairingStatus = .failed(Self.describe(error))
        transport.setPairingMode(.off)
    }

    private func currentVaultID() throws -> UUID? {
        switch session.state {
        case .noVault: nil
        case .unlocked(let vault): vault.vaultID
        case .locked: throw VaultSession.SessionError.locked
        }
    }

    private func persist() {
        do {
            try stateStore.save(state)
            storageError = nil
        } catch {
            storageError = "\(error)"
        }
        pairedDevices = Self.sorted(state)
        transport.setPairedDevices(Set(state.pairedDevices.keys))
    }

    private static func sorted(_ state: SyncState) -> [PairedDevice] {
        state.pairedDevices.values.sorted { $0.pairedAt < $1.pairedAt }
    }

    static func describe(_ error: any Error) -> String {
        switch error {
        case SyncError.inviteExpired: "The pairing code expired. Show a new one."
        case SyncError.authenticationFailed, SyncError.rejectedByPeer(.authenticationFailed):
            "The devices could not verify each other. Scan the code again."
        case SyncError.vaultMismatch, SyncError.rejectedByPeer(.vaultMismatch):
            "This device already holds a different vault."
        case SyncError.channelClosed, is CancellationError:
            "The other device closed the connection. Check that it is unlocked and still showing the code."
        case VaultSession.SessionError.locked: "Unlock the vault first."
        default: error.localizedDescription
        }
    }
}
#endif
