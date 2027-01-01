#if canImport(MultipeerConnectivity)
import Foundation
import Observation
import VaultCore
import VaultSync

/// Runs pairing and device-to-device sync for the app over `MultipeerTransport`.
///
/// Lifecycle: `start()` when the app becomes active, `stop()` when it resigns (iOS suspends networking anyway).
/// Nothing runs until the user turns sync on (`isEnabled`) or joins a vault.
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
/// Pairing keys live in the Keychain (`KeychainValue<SyncState>`), or only in memory if the build is not signed for
/// it. An invite pairs one device.
@MainActor
@Observable
public final class SyncCoordinator {
    public enum PairingStatus: Equatable {
        case idle
        /// Show `invite.encoded` as a QR code until it expires.
        case hosting(PairingInvite)
        case joining(inviterName: String)
        case paired(deviceName: String)
        case failed(String)
    }

    /// Showing a pairing code needs sync, which is off.
    public struct SyncIsOff: Error {}

    public struct PeerStatus: Equatable {
        public var lastSync: Date?
        public var isConnected: Bool
        public var lastError: String?
    }

    /// Whether the user turned sync on. Off for a new user, and remembered between launches. While it is off this
    /// device neither advertises itself nor looks for others, except to join the vault of a device whose code the
    /// user entered. Joining turns sync on once it succeeds, because the vault's logins arrive with the first sync.
    public var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Self.enabledKey)
            if isEnabled {
                start()
            } else {
                // Also stops, now that sync is off.
                cancelPairing()
            }
        }
    }
    /// False in a build that is not signed for the Keychain: its pairings then last until the app quits.
    public let keepsPairings: Bool
    public private(set) var pairedDevices: [PairedDevice] = []
    public private(set) var peers: [UUID: PeerStatus] = [:]
    public private(set) var pairingStatus = PairingStatus.idle
    /// A device with another version of VaultKeep tried the code on show. The code stays valid: anyone nearby can send that.
    public private(set) var hasMetOtherVersion = false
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
        /// The devices are still pairing.
        var isPairing: Bool
    }

    @ObservationIgnored public let device: DeviceInfo
    @ObservationIgnored public var resyncInterval: Duration = .seconds(15)
    /// How long to wait before reconnecting after a connection closed, so a peer that keeps failing is not hammered.
    @ObservationIgnored public var reconnectDelay: Duration = .seconds(2)
    private static let enabledKey = "VaultKeepSyncEnabled"
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let stateStore: KeychainValue<SyncState>
    @ObservationIgnored private var state: SyncState
    @ObservationIgnored private let transport: any SyncTransport
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var activeInvite: PairingInvite?
    /// The invite being joined, until that succeeds, fails or is cancelled, and the session's `lockCount` when the
    /// user started: a lock since then wins.
    @ObservationIgnored private var joinInvite: (invite: PairingInvite, lockCountAtStart: Int)?
    @ObservationIgnored private var links: [UUID: Link] = [:]

    public init(session: VaultSession, device: DeviceInfo, keychainAccessGroup: String?,
                defaults: UserDefaults = .standard, transport: (any SyncTransport)? = nil) {
        self.defaults = defaults
        isEnabled = defaults.bool(forKey: Self.enabledKey)
        self.session = session
        self.device = device
        stateStore = KeychainValue(service: "app.vaultkeep.sync-state", account: device.id.uuidString,
                                   accessGroup: keychainAccessGroup)
        keepsPairings = BiometricKeyStore.hasKeychainEntitlement
        var loaded = SyncState()
        var loadError: String?
        do { loaded = try stateStore.load() ?? SyncState() } catch { loadError = "\(error)" }
        state = loaded
        storageError = loadError
        self.transport = transport
            ?? MultipeerTransport(device: device, pairedDeviceIDs: Set(loaded.pairedDevices.keys))
        pairedDevices = Self.sorted(loaded)
        session.willReplaceVaultFile = { [weak self] in self?.forgetSyncProgress() }
    }

    // MARK: Lifecycle

    /// Does nothing while sync is off and no pairing code is being joined.
    public func start() {
        guard isEnabled || joinInvite != nil else { return }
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
        for link in links.values { link.task.cancel() }
        transport.stop()
    }

    /// Call after any local change, and after unlocking, so connected peers sync now instead of at the next
    /// interval. Also retries peers whose last connection failed.
    public func vaultDidChange() {
        for link in links.values { link.wake?.yield() }
        transport.connectDiscoveredPeers()
    }

    /// Call when the vault locks: ends the syncs that still hold it and withdraws a pairing invite.
    public func vaultDidLock() {
        for (peer, link) in links where link.isSyncing { drop(peer) }
        if case .hosting = pairingStatus { cancelPairing() }
    }

    // MARK: Pairing

    /// Shows a fresh invite on this device (it must have an unlocked vault). Valid for 5 minutes, one device.
    public func beginHosting() throws {
        guard isEnabled else { throw SyncIsOff() }
        guard session.vault != nil else { throw VaultSession.SessionError.locked }
        let invite = PairingInvite(inviter: device)
        activeInvite = invite
        hasMetOtherVersion = false
        pairingStatus = .hosting(invite)
        transport.setPairingMode(.hosting)
    }

    /// Connects to the device that shows `scannedText`. On a device without a vault, pairing installs the
    /// inviter's vault (`VaultSession.adoptJoinedVault`); it then opens with the inviter's master password. Gives up
    /// when the code expires.
    public func join(scannedText: String) throws {
        let invite = try PairingInvite(scanned: scannedText)
        guard !invite.isExpired() else { throw SyncError.inviteExpired }
        joinInvite = (invite, session.lockCount)
        pairingStatus = .joining(inviterName: invite.deviceName)
        transport.setPairingMode(.joining(inviterID: invite.deviceID))
        start()
        // The date comes from the scanned code, so it does not decide alone how long this device stays visible.
        let remaining = min(PairingInvite.lifetime, invite.expires.timeIntervalSinceNow)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(remaining))
            guard let self, self.joinInvite?.invite == invite else { return }
            self.failPairing(SyncError.inviteExpired)
        }
    }

    public func cancelPairing() { endPairing(.idle) }

    /// Withdraws the code, ends connections that are still pairing, and leaves the network if sync is off.
    private func endPairing(_ status: PairingStatus) {
        activeInvite = nil
        joinInvite = nil
        pairingStatus = status
        transport.setPairingMode(.off)
        for (peer, link) in links where link.isPairing { drop(peer) }
        if !isEnabled { stop() }
    }

    public func unpair(_ id: UUID) {
        state.remove(id)
        peers[id] = nil
        persist()
        drop(id)
    }

    /// The vault is about to go back to a backup: the next sync asks every device for all its changes again.
    private func forgetSyncProgress() {
        let before = state
        state.resetWatermarks()
        if state != before { persist() }
    }

    // MARK: Connections

    private func accept(_ connection: MultipeerTransport.Connection) {
        let peer = connection.peerDeviceID
        links[peer]?.task.cancel()
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(connection, token: token)
        }
        let isPairing = connection.purpose == .hostPairing || connection.purpose == .joinPairing
        links[peer] = Link(token: token, connection: connection, task: task, isPairing: isPairing)
    }

    /// Cancels the peer's connection task and closes its channel on both devices.
    private func drop(_ peer: UUID) {
        guard let link = links[peer] else { return }
        link.task.cancel()
        transport.disconnect(link.connection)
    }

    private func run(_ connection: MultipeerTransport.Connection, token: UUID) async {
        let peer = connection.peerDeviceID
        var failure: (any Error)?
        do { try await serve(connection, token: token) } catch { failure = error }
        transport.disconnect(connection)
        // A newer connection to this peer owns its state now.
        guard links[peer]?.token == token else { return }
        links[peer] = nil

        let closedQuietly = failure == nil || failure is CancellationError || failure as? SyncError == .channelClosed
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
            paired = try await joinPairing(with: connection.peerDeviceID, over: connection.channel)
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
                guard let self, self.activeInvite == invite else { return false }
                self.activeInvite = nil
                claimed = true
                return true
            }
            didPair(paired)
            // The other device has the vault now, so it stays paired even if the user withdrew the code meanwhile.
            if pairingStatus == .hosting(invite) { endPairing(.paired(deviceName: paired.name)) }
            return paired
        } catch {
            // The device that claimed the invite did not finish: this code is used up, so say so, unless the user
            // withdrew it.
            if pairingStatus == .hosting(invite) {
                if claimed { failPairing(error) } else if case SyncError.unsupportedVersion = error { hasMetOtherVersion = true }
            }
            throw error
        }
    }

    private func joinPairing(with peer: UUID, over channel: any SyncChannel) async throws -> PairedDevice {
        // A device whose code the user gave up can still connect late.
        guard let (invite, lockCountAtStart) = joinInvite, invite.deviceID == peer else { throw CancellationError() }
        do {
            let result = try await Pairing.join(invite, as: device, currentVaultID: try currentVaultID(), over: channel)
            // The user may have given up, or the app left the foreground, while the last message was on its way.
            try Task.checkCancellation()
            guard joinInvite?.invite == invite else { throw CancellationError() }
            if case .noVault = session.state {
                try session.adoptJoinedVault(UnlockedVault.join(result.identity), lockCountAtStart: lockCountAtStart)
            }
            didPair(result.device)
            isEnabled = true
            endPairing(.paired(deviceName: result.device.name))
            return result.device
        } catch {
            // Nothing to report to a user who gave up.
            if joinInvite?.invite == invite { failPairing(error) }
            throw error
        }
    }

    /// After pairing, the device with the smaller id string initiates, matching the transport's rule for syncs.
    private func syncLoop(over channel: any SyncChannel, with paired: PairedDevice, token: UUID) async throws {
        let secure = device.id.uuidString < paired.id.uuidString
            ? try await SecureSession.initiate(over: channel, as: device.id, to: paired)
            : try await SecureSession.accept(over: channel, as: device.id, pairedDevices: state.pairedDevices)
        guard links[paired.id]?.token == token else { throw CancellationError() }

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
                // While the vault cannot be saved, nothing could be acknowledged. Ending the connection would only make
                // the peer reconnect and send the same again, so it waits, as it does for a locked vault.
                do {
                    try session.saveUnsavedChanges()
                } catch {
                    peers[paired.id]?.lastError = Self.describe(error)
                }
                if session.failedSave == nil { try await syncOnce(vault, over: secure, with: paired.id, token: token) }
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
        let summary = try await SyncEngine.sync(vault, over: secure, state: state) {
            // The peer may have answered long after this call started: the vault may have locked, or been unlocked
            // again as a new object, and what was merged is gone with the old one. Ending the sync keeps the old
            // watermark, so the peer sends it again after the reconnect that follows a quiet end.
            guard session.vault === vault else { throw CancellationError() }
            try session.save()
        }
        // The vault may be another one now, e.g. a backup without what this sync brought.
        guard session.vault === vault else { throw CancellationError() }
        let before = state
        state.record(summary)
        if state != before { persist() }
        if state.pairedDevices[peer] != nil {
            peers[peer] = PeerStatus(lastSync: Date(), isConnected: true, lastError: nil)
        }
    }

    /// Remembers the device; its connection goes on to sync.
    private func didPair(_ device: PairedDevice) {
        links[device.id]?.isPairing = false
        state.add(device)
        persist()
    }

    private func failPairing(_ error: any Error) { endPairing(.failed(Self.describe(error))) }

    private func currentVaultID() throws -> UUID? {
        switch session.state {
        case .noVault: nil
        case .unlocked(let vault): vault.vaultID
        case .locked: throw VaultSession.SessionError.locked
        case .recovery: throw VaultSession.SessionError.vaultExists
        case .unreachable: throw VaultSession.SessionError.unreachable
        }
    }

    private func persist() {
        if keepsPairings {
            do {
                try stateStore.save(state)
                storageError = nil
            } catch {
                storageError = "\(error)"
            }
        }
        pairedDevices = Self.sorted(state)
        transport.setPairedDevices(Set(state.pairedDevices.keys))
    }

    private static func sorted(_ state: SyncState) -> [PairedDevice] {
        state.pairedDevices.values.sorted { $0.pairedAt < $1.pairedAt }
    }

    /// An older version answers a newer one only that it broke the protocol.
    public nonisolated static let differentVersions =
        "The other device has another version of VaultKeep. Update VaultKeep on both devices."

    static func describe(_ error: any Error) -> String {
        switch error {
        case SyncError.unsupportedVersion, SyncError.rejectedByPeer(.protocolViolation): differentVersions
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
