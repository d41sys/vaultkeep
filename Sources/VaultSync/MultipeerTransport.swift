#if canImport(MultipeerConnectivity)
import Foundation
import MultipeerConnectivity

/// Finds nearby VaultKeep devices over Wi-Fi / peer-to-peer Wi-Fi / Bluetooth and vends one `SyncChannel` per
/// connected peer. It only decides who may connect; authentication is the PSK handshake run on the channel
/// (`Pairing` or `SecureSession`), since discovery info and invitation contexts are unauthenticated.
///
/// Every running device both advertises and browses `vaultkeep-sync`, with its device id in the discovery info.
/// For a paired device, the side with the lexicographically smaller id string invites and initiates the session,
/// so two devices open one connection, not two. A joining device invites the inviter named in its `PairingInvite`.
/// Invitations are auto-accepted only from paired device ids, or pairing requests while hosting.
///
/// iOS suspends networking in the background: call `start()` when the app becomes active and `stop()` when it
/// resigns. The iOS app's Info.plist needs `NSLocalNetworkUsageDescription` and `NSBonjourServices` with
/// `_vaultkeep-sync._tcp` and `_vaultkeep-sync._udp`.
public final class MultipeerTransport: NSObject, @unchecked Sendable {
    public static let serviceType = "vaultkeep-sync"

    public enum PairingMode: Equatable, Sendable {
        case off
        /// Showing a `PairingInvite`: accept one pairing connection from an unknown device.
        case hosting
        /// Scanned an invite: connect to the inviting device.
        case joining(inviterID: UUID)
    }

    public enum Purpose: Equatable, Sendable {
        /// Run `SecureSession.initiate` if `initiates`, else `SecureSession.accept`, then `SyncEngine.sync`.
        case sync(initiates: Bool)
        /// Run `Pairing.host`.
        case hostPairing
        /// Run `Pairing.join`.
        case joinPairing
    }

    public struct Connection: Sendable {
        public let peerDeviceID: UUID
        public let purpose: Purpose
        /// Open until the peer disconnects or the transport stops; then `receive()` throws `channelClosed`.
        public let channel: any SyncChannel
    }

    /// Connected peers, in connection order. Finishes when the transport is deallocated.
    public let connections: AsyncStream<Connection>

    private struct InvitationContext: Codable {
        var device: UUID
        var pairing: Bool
    }

    private struct Running {
        let session: MCSession
        let advertiser: MCNearbyServiceAdvertiser
        let browser: MCNearbyServiceBrowser
    }

    private let device: DeviceInfo
    private let localPeer: MCPeerID
    private let continuation: AsyncStream<Connection>.Continuation
    // All mutable state below is guarded by `lock`. MultipeerConnectivity calls are made outside it,
    // because MC may call delegate methods (which take the lock) from within them.
    private let lock = NSLock()
    private var running: Running?
    private var pairedDeviceIDs: Set<UUID>
    private var pairingMode = PairingMode.off
    /// Peers seen by the browser, with the device id from their discovery info.
    private var discovered: [MCPeerID: UUID] = [:]
    /// Peers invited or accepted and not yet disconnected.
    private var pending: [MCPeerID: (device: UUID, purpose: Purpose)] = [:]
    private var channels: [MCPeerID: MultipeerChannel] = [:]

    public init(device: DeviceInfo, pairedDeviceIDs: Set<UUID>) {
        self.device = device
        self.pairedDeviceIDs = pairedDeviceIDs
        // The display name is broadcast in the clear; the device id avoids leaking the user's device name.
        localPeer = MCPeerID(displayName: device.id.uuidString)
        (connections, continuation) = AsyncStream.makeStream()
        super.init()
    }

    deinit {
        continuation.finish()
    }

    public func start() {
        let started: Running? = lock.withLock {
            guard running == nil else { return nil }
            let session = MCSession(peer: localPeer, securityIdentity: nil, encryptionPreference: .required)
            let advertiser = MCNearbyServiceAdvertiser(peer: localPeer, discoveryInfo: ["device": device.id.uuidString],
                                                       serviceType: Self.serviceType)
            let browser = MCNearbyServiceBrowser(peer: localPeer, serviceType: Self.serviceType)
            session.delegate = self
            advertiser.delegate = self
            browser.delegate = self
            running = Running(session: session, advertiser: advertiser, browser: browser)
            return running
        }
        started?.advertiser.startAdvertisingPeer()
        started?.browser.startBrowsingForPeers()
    }

    /// Stops discovery and disconnects every peer; their channels close.
    public func stop() {
        let (stopped, open): (Running?, [MultipeerChannel]) = lock.withLock {
            defer {
                running = nil
                discovered = [:]
                pending = [:]
                channels = [:]
            }
            return (running, Array(channels.values))
        }
        guard let stopped else { return }
        stopped.advertiser.stopAdvertisingPeer()
        stopped.browser.stopBrowsingForPeers()
        stopped.session.disconnect()
        for channel in open { channel.mailbox.close() }
    }

    /// Call after pairing or unpairing so the transport connects to (and accepts) exactly the paired devices.
    public func setPairedDevices(_ ids: Set<UUID>) {
        lock.withLock { pairedDeviceIDs = ids }
        inviteDiscoveredPeers()
    }

    public func setPairingMode(_ mode: PairingMode) {
        lock.withLock { pairingMode = mode }
        inviteDiscoveredPeers()
    }

    // MARK: Connection policy (call with `lock` held)

    private func outgoingPurpose(for id: UUID) -> Purpose? {
        if pairingMode == .joining(inviterID: id) { return .joinPairing }
        if pairedDeviceIDs.contains(id), device.id.uuidString < id.uuidString { return .sync(initiates: true) }
        return nil
    }

    private func incomingPurpose(for context: InvitationContext) -> Purpose? {
        if context.pairing { return pairingMode == .hosting ? .hostPairing : nil }
        guard pairedDeviceIDs.contains(context.device) else { return nil }
        return .sync(initiates: device.id.uuidString < context.device.uuidString)
    }

    /// Reserves `peer` for an outgoing invitation if policy allows; returns the invitation context to send.
    private func reserveInvitation(_ peer: MCPeerID, device id: UUID) -> Data? {
        guard pending[peer] == nil, let purpose = outgoingPurpose(for: id) else { return nil }
        pending[peer] = (id, purpose)
        return try? JSONEncoder().encode(InvitationContext(device: device.id, pairing: purpose == .joinPairing))
    }

    private func inviteDiscoveredPeers() {
        let (browser, session, invitations): (MCNearbyServiceBrowser?, MCSession?, [(MCPeerID, Data)]) = lock.withLock {
            guard let running else { return (nil, nil, []) }
            let invitations = discovered.compactMap { peer, id in reserveInvitation(peer, device: id).map { (peer, $0) } }
            return (running.browser, running.session, invitations)
        }
        guard let browser, let session else { return }
        for (peer, context) in invitations {
            browser.invitePeer(peer, to: session, withContext: context, timeout: 30)
        }
    }
}

extension MultipeerTransport: MCNearbyServiceBrowserDelegate {
    public func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID,
                        withDiscoveryInfo info: [String: String]?) {
        guard let id = info?["device"].flatMap(UUID.init(uuidString:)) else { return }
        let invitation: (MCSession, Data)? = lock.withLock {
            guard let running, running.browser === browser else { return nil }
            discovered[peerID] = id
            return reserveInvitation(peerID, device: id).map { (running.session, $0) }
        }
        if let (session, context) = invitation {
            browser.invitePeer(peerID, to: session, withContext: context, timeout: 30)
        }
    }

    public func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        lock.withLock { _ = discovered.removeValue(forKey: peerID) }
    }
}

extension MultipeerTransport: MCNearbyServiceAdvertiserDelegate {
    public func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID,
                           withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        let decoded = context.flatMap { try? JSONDecoder().decode(InvitationContext.self, from: $0) }
        let session: MCSession? = lock.withLock {
            guard let running, running.advertiser === advertiser, let decoded, pending[peerID] == nil,
                  let purpose = incomingPurpose(for: decoded) else { return nil }
            pending[peerID] = (decoded.device, purpose)
            return running.session
        }
        invitationHandler(session != nil, session)
    }
}

extension MultipeerTransport: MCSessionDelegate {
    public func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        switch state {
        case .connected:
            let connection: Connection? = lock.withLock {
                guard running?.session === session, channels[peerID] == nil,
                      let (id, purpose) = pending[peerID] else { return nil }
                let channel = MultipeerChannel(session: session, peer: peerID)
                channels[peerID] = channel
                return Connection(peerDeviceID: id, purpose: purpose, channel: channel)
            }
            if let connection { continuation.yield(connection) }
        case .notConnected:
            let closed: MultipeerChannel? = lock.withLock {
                guard running?.session === session else { return nil }
                pending[peerID] = nil
                return channels.removeValue(forKey: peerID)
            }
            closed?.mailbox.close()
        case .connecting:
            break
        @unknown default:
            break
        }
    }

    public func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        let channel = lock.withLock { channels[peerID] }
        channel?.mailbox.put(data)
    }

    public func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String,
                        fromPeer peerID: MCPeerID) {
        stream.close()
    }

    public func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String,
                        fromPeer peerID: MCPeerID, with progress: Progress) {
        progress.cancel()
    }

    public func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String,
                        fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
}

/// Reliable MCSession messages to one peer. Each `send` is one message, so frame boundaries are preserved.
final class MultipeerChannel: SyncChannel, @unchecked Sendable {
    // MCSession is safe to use from any thread; `peer` is immutable.
    private let session: MCSession
    private let peer: MCPeerID
    let mailbox = Mailbox()

    init(session: MCSession, peer: MCPeerID) {
        self.session = session
        self.peer = peer
    }

    func send(_ data: Data) async throws {
        do { try session.send(data, toPeers: [peer], with: .reliable) } catch { throw SyncError.channelClosed }
    }

    func receive() async throws -> Data { try await mailbox.take() }
}
#endif
