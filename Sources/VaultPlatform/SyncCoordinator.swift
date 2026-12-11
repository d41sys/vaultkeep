#if canImport(MultipeerConnectivity)
import Foundation
import Observation
import VaultCore
import VaultSync

/// Runs pairing and device-to-device sync for the app over `MultipeerTransport`.
///
/// Lifecycle: `start()` when the app becomes active, `stop()` when it resigns (iOS suspends networking anyway).
/// While the vault is locked, connected peers wait: a sync only runs on an unlocked vault, because merging needs
/// the vault key. A connection stays open after a sync; both sides sync again after a local change or every
/// `resyncInterval`, whichever comes first, and the protocol pairs the two runs up by itself.
///
/// Pairing keys live in the Keychain (`KeychainValue<SyncState>`); invites are single-use.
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

    @ObservationIgnored public let device: DeviceInfo
    @ObservationIgnored public var resyncInterval: Duration = .seconds(15)
    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let stateStore: KeychainValue<SyncState>
    @ObservationIgnored private var state: SyncState
    @ObservationIgnored private let transport: MultipeerTransport
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var activeInvite: PairingInvite?
    @ObservationIgnored private var joinInvite: PairingInvite?
    /// Wakes every connection's sync loop; bumped on local saves and on unlock.
    @ObservationIgnored private var wakeups: [UUID: AsyncStream<Void>.Continuation] = [:]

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
        guard listener == nil else { return }
        let connections = transport.connections
        listener = Task { [weak self] in
            for await connection in connections {
                guard let self else { return }
                Task { await self.handle(connection) }
            }
        }
    }

    public func stop() {
        transport.stop()
    }

    /// Call after any local change so connected peers get it now instead of at the next interval.
    public func vaultDidChange() {
        for wakeup in wakeups.values { wakeup.yield() }
    }

    // MARK: Pairing

    /// Shows a fresh invite on this device (it must have an unlocked vault). Valid for 5 minutes, one use.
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
        state.remove(id)
        peers[id] = nil
        persist()
    }

    // MARK: Connections

    private func handle(_ connection: MultipeerTransport.Connection) async {
        let peer = connection.peerDeviceID
        do {
            switch connection.purpose {
            case .hostPairing:
                guard let invite = activeInvite, let vault = session.vault else {
                    throw VaultSession.SessionError.locked
                }
                activeInvite = nil // single use, whatever the outcome
                let paired = try await Pairing.host(invite, identity: vault.identity, over: connection.channel)
                didPair(paired)
                try await syncLoop(over: connection.channel, with: paired)
            case .joinPairing:
                guard let invite = joinInvite else { return }
                joinInvite = nil
                let result = try await Pairing.join(invite, as: device, currentVaultID: try currentVaultID(),
                                                    over: connection.channel)
                if case .noVault = session.state {
                    try session.adoptJoinedVault(UnlockedVault.join(result.identity))
                }
                didPair(result.device)
                try await syncLoop(over: connection.channel, with: result.device)
            case .sync:
                guard let paired = state.pairedDevices[peer] else { return }
                try await syncLoop(over: connection.channel, with: paired)
            }
        } catch SyncError.channelClosed {
            peers[peer]?.isConnected = false
        } catch {
            if case .sync = connection.purpose {} else {
                pairingStatus = .failed(Self.describe(error))
                transport.setPairingMode(.off)
            }
            peers[peer] = PeerStatus(lastSync: peers[peer]?.lastSync, isConnected: false, lastError: Self.describe(error))
        }
    }

    /// After pairing, the device with the smaller id string initiates, matching the transport's rule for syncs.
    private func syncLoop(over channel: any SyncChannel, with paired: PairedDevice) async throws {
        let secure = device.id.uuidString < paired.id.uuidString
            ? try await SecureSession.initiate(over: channel, as: device.id, to: paired)
            : try await SecureSession.accept(over: channel, as: device.id, pairedDevices: state.pairedDevices)
        let (wakeup, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        wakeups[paired.id] = continuation
        defer { wakeups[paired.id] = nil; continuation.finish() }
        peers[paired.id, default: PeerStatus(isConnected: true)].isConnected = true

        while !Task.isCancelled {
            if let vault = session.vault, state.pairedDevices[paired.id] != nil {
                let summary = try await SyncEngine.sync(vault, over: secure, state: state)
                state.record(summary)
                persist()
                if !summary.changedIDs.isEmpty || summary.passwordChanged { try session.save() }
                peers[paired.id] = PeerStatus(lastSync: Date(), isConnected: true, lastError: nil)
            }
            await Self.wait(for: wakeup, upTo: resyncInterval)
        }
    }

    private static func wait(for wakeup: AsyncStream<Void>, upTo interval: Duration) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for await _ in wakeup { return } }
            group.addTask { try? await Task.sleep(for: interval) }
            await group.next()
            group.cancelAll()
        }
    }

    private func didPair(_ device: PairedDevice) {
        state.add(device)
        persist()
        transport.setPairingMode(.off)
        pairingStatus = .paired(deviceName: device.name)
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
        case VaultSession.SessionError.locked: "Unlock the vault first."
        default: error.localizedDescription
        }
    }
}
#endif
