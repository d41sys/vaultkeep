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
/// Each peer has at most one connection that proved to be from it: a new one replaces the old one once it has proved
/// that too. Anyone nearby can open one under a name that is broadcast in clear, so until then it changes nothing, and
/// it is closed after `handshakeLimit`. Every way a connection ends (error, unpair, lock, replacement) also closes it
/// in the transport, so the peer never waits on a dead channel.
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
    /// The system does not let this device look for others. `start()` tries again.
    public private(set) var cannotSearch = false

    /// One open connection.
    private struct Link {
        let connection: MultipeerTransport.Connection
        let task: Task<Void, Never>
        /// Wakes the sync loop; nil until the secure session is up, which proves that the peer is the paired device.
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
    /// Waits that long. A test holds the wait instead, so that nothing goes by the clock.
    @ObservationIgnored public var wait: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// How long a peer has for the handshake, and for pairing. Both go on without the user.
    @ObservationIgnored public var handshakeLimit: Duration = .seconds(15)
    private static let enabledKey = "VaultKeepSyncEnabled"
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let stateStore: KeychainValue<SyncState>
    @ObservationIgnored private var state: SyncState
    /// The Keychain did not give what it holds, which is then not written over.
    @ObservationIgnored private let leavesStoredState: Bool
    @ObservationIgnored private let transport: any SyncTransport
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var activeInvite: PairingInvite?
    /// The invite being joined, until that succeeds, fails or is cancelled, and the session's `lockCount` when the
    /// user started: a lock since then wins.
    @ObservationIgnored private var joinInvite: (invite: PairingInvite, lockCountAtStart: Int)?
    /// By a token of their own, as a peer can have several.
    @ObservationIgnored private var links: [UUID: Link] = [:]
    /// How many invitations in a row each peer did not accept.
    @ObservationIgnored private var failedInvitations: [UUID: Int] = [:]
    /// The wait before each of them is invited again: one for a peer, however often it did not accept.
    @ObservationIgnored private var invitationRetries: [UUID: Task<Void, Never>] = [:]
    /// Peers whose version cannot take an item this device has.
    @ObservationIgnored private var peersWithoutLargeItems: Set<UUID> = []
    @ObservationIgnored private let storeDeviceID: (UUID?) -> Void

    /// `storeDeviceID` keeps the id of this device for the next launch, or with nil has that make a new one.
    public init(session: VaultSession, device: DeviceInfo, keychainAccessGroup: String?,
                defaults: UserDefaults = .standard, transport: (any SyncTransport)? = nil,
                storeDeviceID: @escaping (UUID?) -> Void = { _ in }) {
        self.defaults = defaults
        self.storeDeviceID = storeDeviceID
        isEnabled = defaults.bool(forKey: Self.enabledKey)
        self.session = session
        self.device = device
        stateStore = KeychainValue(service: "app.vaultkeep.sync-state", account: device.id.uuidString,
                                   accessGroup: keychainAccessGroup)
        keepsPairings = BiometricKeyStore.hasKeychainEntitlement
        var loaded = SyncState()
        var loadError: String?
        var isUnread = false
        do { loaded = try stateStore.load() ?? SyncState() } catch {
            loadError = "\(error)"
            if case KeychainValue<SyncState>.Failure.keychain = error { isUnread = true }
        }
        leavesStoredState = isUnread
        // From a version that paired with a device of the same id, with which nothing ever synced.
        loaded.remove(device.id)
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
        cannotSearch = false
        failedInvitations = [:]
        transport.start()
        transport.connectDiscoveredPeers()
        guard listener == nil else { return }
        let events = transport.events
        listener = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                switch event {
                case .connected(let connection): self.accept(connection)
                case .invitationFailed(let peer): self.inviteAgain(peer)
                case .searchFailed: self.searchDidFail()
                }
            }
        }
    }

    public func stop() {
        cannotSearch = false
        for retry in invitationRetries.values { retry.cancel() }
        invitationRetries = [:]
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
        for link in links.values where link.isSyncing { drop(link) }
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
        guard invite.deviceID != device.id else {
            // Pairings are stored under the id, so a device that has any keeps it.
            if pairedDevices.isEmpty { storeDeviceID(nil) }
            return endPairing(.failed(pairedDevices.isEmpty ? Self.sameDevice : Self.sameDeviceWithPairings))
        }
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
        for link in links.values where link.isPairing { drop(link) }
        if !isEnabled { stop() }
    }

    public func unpair(_ id: UUID) {
        state.remove(id)
        peers[id] = nil
        peersWithoutLargeItems.remove(id)
        persist()
        for link in links.values where link.connection.peerDeviceID == id { drop(link) }
    }

    /// The vault is about to be replaced: the next sync asks every device for all its changes again.
    private func forgetSyncProgress() {
        let before = state
        state.resetWatermarks()
        if state != before { persist() }
    }

    // MARK: Connections

    private func accept(_ connection: MultipeerTransport.Connection) {
        failedInvitations[connection.peerDeviceID] = nil
        invitationRetries.removeValue(forKey: connection.peerDeviceID)?.cancel()
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(connection, token: token)
        }
        let isPairing = connection.purpose == .hostPairing || connection.purpose == .joinPairing
        links[token] = Link(connection: connection, task: task, isPairing: isPairing)
    }

    /// Cancels the connection's task and closes its channel on both devices.
    private func drop(_ link: Link) {
        link.task.cancel()
        transport.disconnect(link.connection)
    }

    /// Tries a device that declined or did not answer again, after a wait that grows each time: it may have been asleep,
    /// or not have noticed yet that the last connection ended. One that no longer knows this device never accepts.
    private func inviteAgain(_ peer: UUID) {
        guard state.pairedDevices[peer] != nil || joinInvite?.invite.deviceID == peer else { return }
        let failures = failedInvitations[peer, default: 0]
        failedInvitations[peer] = failures + 1
        invitationRetries[peer]?.cancel()
        invitationRetries[peer] = reconnect(after: reconnectDelay * (1 << min(failures, 5)))
    }

    /// In a task of its own: the one of a dropped connection is cancelled and would not wait.
    @discardableResult
    private func reconnect(after delay: Duration) -> Task<Void, Never> {
        Task { [weak self, wait] in
            guard (try? await wait(delay)) != nil else { return }
            self?.transport.connectDiscoveredPeers()
        }
    }

    private func searchDidFail() {
        cannotSearch = true
        // Leaves the network, and with it clears the mark, if sync is off.
        if joinInvite != nil { endPairing(.failed(Self.searchFailed)) }
    }

    private func run(_ connection: MultipeerTransport.Connection, token: UUID) async {
        let peer = connection.peerDeviceID
        var failure: (any Error)?
        do { try await serve(connection, token: token) } catch { failure = error }
        transport.disconnect(connection)
        links[token] = nil
        // Another connection to this peer works, so how this one ended says nothing about it.
        guard !links.values.contains(where: { $0.connection.peerDeviceID == peer && $0.wake != nil }) else { return }

        let closedQuietly = failure == nil || failure is CancellationError
            || failure as? SyncError == .channelClosed || failure as? SyncError == .timedOut
        if state.pairedDevices[peer] != nil {
            if closedQuietly {
                peers[peer]?.isConnected = false
            } else if let failure {
                peers[peer] = PeerStatus(lastSync: peers[peer]?.lastSync, isConnected: false,
                                         lastError: Self.describe(failure))
            }
        }
        // The peer may still be nearby: it locked, restarted, or dropped the connection on its side.
        if closedQuietly { reconnect(after: reconnectDelay) }
    }

    /// Runs `work`, or ends it and throws `timedOut` once `limit` has passed. If this task is cancelled, `work` decides
    /// how that ends: it may be done already.
    private nonisolated static func within<T: Sendable>(
        _ limit: Duration, _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await work() }
            group.addTask {
                guard (try? await Task.sleep(for: limit)) != nil else { return nil }
                throw SyncError.timedOut
            }
            while let result = try await group.next() {
                guard let result else { continue }
                group.cancelAll()
                return result
            }
            throw CancellationError()
        }
    }

    private func serve(_ connection: MultipeerTransport.Connection, token: UUID) async throws {
        let paired: PairedDevice
        switch connection.purpose {
        case .hostPairing:
            paired = try await hostPairing(over: connection.channel, token: token)
        case .joinPairing:
            paired = try await joinPairing(with: connection.peerDeviceID, over: connection.channel, token: token)
        case .sync:
            guard let known = state.pairedDevices[connection.peerDeviceID] else {
                throw SyncError.unknownDevice(connection.peerDeviceID)
            }
            paired = known
        }
        // Under another name than the one it proved to have, it could not be found again here.
        guard paired.id == connection.peerDeviceID else { throw CancellationError() }
        try await syncLoop(over: connection.channel, with: paired, token: token)
    }

    /// Until a device proves it knows the code, a failed attempt leaves the invite valid: the failure may come
    /// from a stranger nearby, who can connect and even send a refusal. The first device that proves it claims
    /// the invite, before the vault is sent to it; any other device with the same code is refused.
    private func hostPairing(over channel: any SyncChannel, token: UUID) async throws -> PairedDevice {
        guard let invite = activeInvite else { throw SyncError.inviteExpired }
        guard let vault = session.vault else { throw VaultSession.SessionError.locked }
        let identity = vault.identity
        var claimed = false
        let claim: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self, self.activeInvite == invite else { return false }
            self.activeInvite = nil
            claimed = true
            return true
        }
        do {
            let paired = try await Self.within(handshakeLimit) {
                try await Pairing.host(invite, identity: identity, over: channel) { await claim() }
            }
            didPair(paired, token: token)
            // The other device has the vault now, so it stays paired even if the user withdrew the code meanwhile.
            if pairingStatus == .hosting(invite) { endPairing(.paired(deviceName: paired.name)) }
            return paired
        } catch {
            // The device that claimed the invite did not finish: this code is used up, so say so, unless the user
            // withdrew it. A device that proved to know the code but has this one's id cannot pair at all.
            if pairingStatus == .hosting(invite) {
                if claimed || error as? SyncError == .sameDevice {
                    failPairing(error)
                } else if case SyncError.unsupportedVersion = error {
                    hasMetOtherVersion = true
                }
            }
            throw error
        }
    }

    private func joinPairing(with peer: UUID, over channel: any SyncChannel, token: UUID) async throws -> PairedDevice {
        // A device whose code the user gave up can still connect late.
        guard let (invite, lockCountAtStart) = joinInvite, invite.deviceID == peer else { throw CancellationError() }
        do {
            let device = device, own = try currentIdentity()
            let result = try await Self.within(handshakeLimit) {
                try await Pairing.join(invite, as: device, current: own, over: channel)
            }
            // The user may have given up, or the app left the foreground, while the last message was on its way.
            try Task.checkCancellation()
            guard joinInvite?.invite == invite else { throw CancellationError() }
            if own == nil {
                // This device may have lost a vault that it synced with others.
                forgetSyncProgress()
                // Throws if a vault was made here meanwhile: the inviter was not compared with that one.
                try session.adoptJoinedVault(UnlockedVault.join(result.identity), lockCountAtStart: lockCountAtStart)
            }
            didPair(result.device, token: token)
            isEnabled = true
            endPairing(.paired(deviceName: result.device.name))
            return result.device
        } catch {
            // Nothing to report to a user who gave up. A device that stays silent may not be the one with the code, so
            // this one goes on looking until the code expires.
            if joinInvite?.invite == invite, error as? SyncError != .timedOut { failPairing(error) }
            throw error
        }
    }

    /// After pairing, the device with the smaller id string initiates, matching the transport's rule for syncs.
    private func syncLoop(over channel: any SyncChannel, with paired: PairedDevice, token: UUID) async throws {
        let ownID = device.id
        let secure = try await Self.within(handshakeLimit) {
            ownID.uuidString < paired.id.uuidString
                ? try await SecureSession.initiate(over: channel, as: ownID, to: paired)
                : try await SecureSession.accept(over: channel, as: ownID, pairedDevices: [paired.id: paired])
        }
        try Task.checkCancellation()

        for (other, link) in links
        where other != token && link.connection.peerDeviceID == paired.id && link.wake != nil { drop(link) }
        // One buffered wakeup is enough: a round syncs everything that changed before it started.
        let (wakeups, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        links[token]?.wake = wake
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
        links[token]?.isSyncing = true
        defer { links[token]?.isSyncing = false }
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
            // Later syncs do not offer the item again, but it is still missing there.
            if summary.recordsHeldBack > 0 {
                peersWithoutLargeItems.insert(peer)
            } else if summary.peerTakesLargeRecords {
                peersWithoutLargeItems.remove(peer)
            }
            peers[peer] = PeerStatus(lastSync: Date(), isConnected: true,
                                     lastError: peersWithoutLargeItems.contains(peer) ? Self.itemTooLarge : nil)
        }
    }

    /// Remembers the device; its connection goes on to sync.
    private func didPair(_ paired: PairedDevice, token: UUID) {
        links[token]?.isPairing = false
        state.add(paired)
        // The pairing is stored under this device's id, which an earlier attempt may have given up.
        storeDeviceID(device.id)
        persist()
    }

    private func failPairing(_ error: any Error) { endPairing(.failed(Self.describe(error))) }

    /// Nil on a device without a vault. A locked vault cannot be compared with the inviter's.
    private func currentIdentity() throws -> VaultIdentity? {
        switch session.state {
        case .noVault: nil
        case .unlocked(let vault): vault.identity
        case .locked: throw VaultSession.SessionError.locked
        case .recovery: throw VaultSession.SessionError.vaultExists
        case .unreachable: throw VaultSession.SessionError.unreachable
        }
    }

    private func persist() {
        if keepsPairings, !leavesStoredState {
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

    public nonisolated static let searchFailed =
        "VaultKeep could not look for devices nearby. Check in the system settings that it may use the local network."
    nonisolated static let sameDevice = """
        This code is from this device, or from one that this device was set up from. If it is another device, quit \
        VaultKeep here, open it again and enter a new code.
        """
    nonisolated static let sameDeviceWithPairings = """
        This code is from this device, or from one that this device was set up from. If it is another device, show a \
        code here and enter it there. If that does not work either, unpair the devices here and enter a new code.
        """
    nonisolated static let itemTooLarge =
        "An item is too large for the version of VaultKeep on the other device. Update VaultKeep there."

    static func describe(_ error: any Error) -> String {
        switch error {
        case SyncError.unsupportedVersion, SyncError.rejectedByPeer(.protocolViolation): differentVersions
        case SyncError.inviteExpired: "The pairing code expired. Show a new one."
        // Only a version that does not notice this itself gets as far as the device with the code.
        case SyncError.sameDevice:
            "One of these devices was set up from the other, and they cannot tell each other apart. Update VaultKeep on both devices."
        case SyncError.timedOut: "The other device stopped answering. Try again."
        case SyncError.unknownDevice, SyncError.rejectedByPeer(.unknownDevice):
            "The devices are no longer paired with each other. Pair them again."
        case SyncError.frameTooLarge, SyncError.malformedMessage, SyncError.outOfOrderFrame:
            "The other device sent something VaultKeep could not read. Update VaultKeep on both devices."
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
