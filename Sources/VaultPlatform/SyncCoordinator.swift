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
    public enum PairingStatus: Equatable {
        case idle
        /// Show `invite.encoded` as a QR code until it expires.
        case hosting(PairingInvite)
        case joining(inviterName: String)
        case paired(deviceName: String)
        case failed(String)
    }

    public struct PeerStatus: Equatable, Sendable {
        public var lastSync: Date?
        public var isConnected: Bool
        public var lastError: String?
        public var lastRecordsSent: Int
        public var lastRecordsReceived: Int
        public var consecutiveFailures: Int
        public var nextRetryAt: Date?

        public init(
            lastSync: Date? = nil,
            isConnected: Bool = false,
            lastError: String? = nil,
            lastRecordsSent: Int = 0,
            lastRecordsReceived: Int = 0,
            consecutiveFailures: Int = 0,
            nextRetryAt: Date? = nil
        ) {
            self.lastSync = lastSync
            self.isConnected = isConnected
            self.lastError = lastError
            self.lastRecordsSent = lastRecordsSent
            self.lastRecordsReceived = lastRecordsReceived
            self.consecutiveFailures = consecutiveFailures
            self.nextRetryAt = nextRetryAt
        }
    }

    public private(set) var pairedDevices: [PairedDevice] = []
    public private(set) var peers: [UUID: PeerStatus] = [:]
    public private(set) var pairingStatus = PairingStatus.idle
    /// Set when the Keychain could not be read or written.
    public private(set) var storageError: String?
    public private(set) var transportHealth = TransportHealth()
    public private(set) var recentEvents: [SyncEvent] = []
    public private(set) var recentConflicts: [SyncConflictSnapshot] = []
    public private(set) var isManualSyncing = false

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
    @ObservationIgnored private var healthListener: Task<Void, Never>?
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var backoff = SyncReconnectBackoff()
    @ObservationIgnored private var retryTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var eventLog = SyncEventLog()
    @ObservationIgnored private var manualSyncResetTask: Task<Void, Never>?
    @ObservationIgnored private var activeInvite: PairingInvite?
    @ObservationIgnored private var joinInvite: PairingInvite?
    @ObservationIgnored private var links: [UUID: Link] = [:]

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
        transportHealth = transport.currentHealth
        pairedDevices = Self.sorted(loaded)
    }

    // MARK: Lifecycle

    public func start() {
        let wasRunning = isRunning
        isRunning = true
        transport.start()
        transport.connectDiscoveredPeers()
        transportHealth = transport.currentHealth
        if !wasRunning {
            recordEvent(.transportStarted, detail: "Sync transport started")
        }
        if listener == nil {
            let connections = transport.connections
            listener = Task { [weak self] in
                for await connection in connections {
                    guard let self else { return }
                    self.accept(connection)
                }
            }
        }
        if healthListener == nil {
            let healthUpdates = transport.healthUpdates
            healthListener = Task { [weak self] in
                for await health in healthUpdates {
                    guard let self else { return }
                    self.applyTransportHealth(health)
                }
            }
        }
    }

    public func stop() {
        let wasRunning = isRunning
        isRunning = false
        manualSyncResetTask?.cancel()
        manualSyncResetTask = nil
        isManualSyncing = false
        cancelAllRetryTasks()
        for link in links.values { link.task.cancel() }
        transport.stop()
        transportHealth = transport.currentHealth
        if wasRunning {
            recordEvent(.transportStopped, detail: "Sync transport stopped")
        }
    }

    /// Call after any local change, and after unlocking, so connected peers sync now instead of at the next
    /// interval. Also retries peers whose last connection failed.
    public func vaultDidChange() {
        for link in links.values { link.wake?.yield() }
        transport.connectDiscoveredPeers()
    }

    /// Triggers an immediate sync pass across connected and nearby peers, clearing any pending backoff timers.
    public func syncNow() {
        cancelAllRetryTasks()
        backoff.resetAll()
        for id in peers.keys {
            peers[id]?.consecutiveFailures = 0
            peers[id]?.nextRetryAt = nil
        }
        recordEvent(.manualSyncRequested, detail: "Manual sync requested")

        if !isRunning {
            start()
        } else {
            transport.connectDiscoveredPeers()
        }

        let hasLiveSyncTarget = session.vault != nil && !links.isEmpty
        isManualSyncing = true
        for link in links.values { link.wake?.yield() }

        manualSyncResetTask?.cancel()
        let timeout: Duration = hasLiveSyncTarget ? .seconds(5) : .milliseconds(600)
        manualSyncResetTask = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.isManualSyncing = false
            self.manualSyncResetTask = nil
        }
    }

    /// Clears redacted sync events and conflict diff snapshots.
    public func clearDiagnostics() {
        eventLog.clear()
        recentEvents = []
        recentConflicts = []
    }

    /// Symmetric short verification code (`XXXX-XXXX-XXXX`) matching the code shown on the paired peer.
    public func fingerprint(for pairedDevice: PairedDevice) -> String {
        PairingFingerprint.shortCode(
            pairingKey: pairedDevice.pairingKey,
            localDeviceID: device.id,
            peerDeviceID: pairedDevice.id
        )
    }

    /// Call when the vault locks: ends the syncs that still hold it, withdraws a pairing invite, and wipes diagnostics.
    public func vaultDidLock() {
        manualSyncResetTask?.cancel()
        manualSyncResetTask = nil
        isManualSyncing = false
        for (peer, link) in links where link.isSyncing { drop(peer) }
        if case .hosting = pairingStatus { cancelPairing() }
        clearDiagnostics()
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
    }

    public func unpair(_ id: UUID) {
        retryTasks[id]?.cancel()
        retryTasks[id] = nil
        backoff.reset(for: id)
        state.remove(id)
        peers[id] = nil
        recentConflicts.removeAll { $0.peerID == id }
        persist()
        drop(id)
    }

    // MARK: Connections

    private func accept(_ connection: MultipeerTransport.Connection) {
        let peer = connection.peerDeviceID
        retryTasks[peer]?.cancel()
        retryTasks[peer] = nil
        links[peer]?.task.cancel()
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(connection, token: token)
        }
        links[peer] = Link(token: token, connection: connection, task: task)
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

        // Intentional disconnects (stop, unpair, vaultDidLock, task cancellation) must not pollute backoff or logs.
        if failure is CancellationError || !isRunning {
            if state.pairedDevices[peer] != nil {
                var status = peers[peer] ?? PeerStatus()
                status.isConnected = false
                peers[peer] = status
            }
            return
        }

        guard state.pairedDevices[peer] != nil else { return }

        var status = peers[peer] ?? PeerStatus()
        status.isConnected = false

        let closedQuietly = failure == nil || failure as? SyncError == .channelClosed
        if closedQuietly {
            recordEvent(.peerDisconnected, peerID: peer, detail: "Peer disconnected")
            let delay = backoff.recordFailure(for: peer)
            status.consecutiveFailures = backoff.failureCount(for: peer)
            status.nextRetryAt = backoff.nextRetryDate(for: peer)
            peers[peer] = status
            recordEvent(.retryScheduled, peerID: peer, detail: "Reconnect scheduled in \(Int(delay.rounded()))s")
            scheduleRetry(for: peer, delay: delay)
            return
        }

        if let failure {
            let safeError = SyncEventLog.sanitizeError(failure)
            recordEvent(.syncFailed, peerID: peer, detail: safeError)
            status.lastError = Self.describe(failure)
            if SyncReconnectBackoff.isRetryable(failure) {
                let delay = backoff.recordFailure(for: peer)
                status.consecutiveFailures = backoff.failureCount(for: peer)
                status.nextRetryAt = backoff.nextRetryDate(for: peer)
                peers[peer] = status
                recordEvent(.retryScheduled, peerID: peer, detail: "Retry scheduled in \(Int(delay.rounded()))s")
                scheduleRetry(for: peer, delay: delay)
            } else {
                backoff.reset(for: peer)
                status.consecutiveFailures = 0
                status.nextRetryAt = nil
                peers[peer] = status
            }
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
                guard let self, self.activeInvite == invite else { return false }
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
        joinInvite = nil
        do {
            let result = try await Pairing.join(invite, as: device, currentVaultID: try currentVaultID(), over: channel)
            if case .noVault = session.state {
                try session.adoptJoinedVault(UnlockedVault.join(result.identity))
            }
            didPair(result.device)
            return result.device
        } catch {
            failPairing(error)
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
        var connectedStatus = peers[paired.id] ?? PeerStatus()
        connectedStatus.isConnected = true
        connectedStatus.lastError = nil
        connectedStatus.nextRetryAt = nil
        peers[paired.id] = connectedStatus
        recordEvent(.peerConnected, peerID: paired.id, detail: "Encrypted session established")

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
        defer {
            if links[peer]?.token == token { links[peer]?.isSyncing = false }
            if isManualSyncing, !links.values.contains(where: { $0.isSyncing }) {
                isManualSyncing = false
                manualSyncResetTask?.cancel()
                manualSyncResetTask = nil
            }
        }
        let beforeHistoryCounts = Dictionary(
            uniqueKeysWithValues: vault.credentials.map { ($0.id, $0.passwordHistory.count) }
        )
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

        let afterHistoryCounts = Dictionary(
            uniqueKeysWithValues: vault.credentials.map { ($0.id, $0.passwordHistory.count) }
        )
        let detectedConflicts = SyncDiffInspector.detectPasswordConflicts(
            peerID: peer,
            changedIDs: summary.changedIDs,
            beforeHistoryCounts: beforeHistoryCounts,
            afterHistoryCounts: afterHistoryCounts
        )
        if !detectedConflicts.isEmpty {
            recentConflicts = Array((detectedConflicts + recentConflicts).prefix(SyncEventLog.defaultCapacity))
            for conflict in detectedConflicts {
                let count = conflict.addedHistoryEntries
                recordEvent(
                    .conflictArchived,
                    peerID: peer,
                    detail: "Archived \(count) competing password revision\(count == 1 ? "" : "s")"
                )
            }
        }

        backoff.reset(for: peer)
        retryTasks[peer]?.cancel()
        retryTasks[peer] = nil

        if state.pairedDevices[peer] != nil {
            peers[peer] = PeerStatus(
                lastSync: Date(),
                isConnected: true,
                lastError: nil,
                lastRecordsSent: summary.recordsSent,
                lastRecordsReceived: summary.recordsReceived,
                consecutiveFailures: 0,
                nextRetryAt: nil
            )
        }
        recordEvent(
            .syncSucceeded,
            peerID: peer,
            detail: "Sent \(summary.recordsSent), received \(summary.recordsReceived)"
        )
    }

    private func scheduleRetry(for peer: UUID, delay: TimeInterval) {
        guard isRunning, state.pairedDevices[peer] != nil else { return }
        retryTasks[peer]?.cancel()
        retryTasks[peer] = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self, self.isRunning, !Task.isCancelled else { return }
            self.retryTasks[peer] = nil
            if var status = self.peers[peer] {
                status.nextRetryAt = nil
                self.peers[peer] = status
            }
            self.transport.connectDiscoveredPeers()
        }
    }

    private func cancelAllRetryTasks() {
        for task in retryTasks.values { task.cancel() }
        retryTasks.removeAll()
    }

    private func applyTransportHealth(_ health: TransportHealth) {
        let previous = transportHealth
        transportHealth = health
        if let err = health.advertisingError, err != previous.advertisingError {
            recordEvent(.transportError, detail: "Advertising failed: \(err)")
        }
        if let err = health.browsingError, err != previous.browsingError {
            recordEvent(.transportError, detail: "Discovery failed: \(err)")
        }
    }

    private func recordEvent(_ kind: SyncEvent.Kind, peerID: UUID? = nil, detail: String) {
        eventLog.record(kind: kind, peerID: peerID, detail: detail)
        recentEvents = eventLog.events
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
        case SyncError.unknownDevice, SyncError.rejectedByPeer(.unknownDevice):
            "The other device no longer recognizes this pairing. Pair again."
        case SyncError.unexpectedDevice, SyncError.rejectedByPeer(.unexpectedDevice):
            "The peer identity did not match this paired device."
        case SyncError.unsupportedVersion:
            "The other device uses an incompatible VaultKeep sync version. Update both apps."
        case SyncError.channelClosed, is CancellationError:
            "The other device closed the connection. Check that it is unlocked and still showing the code."
        case VaultSession.SessionError.locked: "Unlock the vault first."
        default: SyncEventLog.sanitizeError(error)
        }
    }
}
#endif
