#if canImport(MultipeerConnectivity)
import Foundation
import MultipeerConnectivity

/// The network under `SyncCoordinator`. `MultipeerTransport` is the real one; tests use a stand-in.
public protocol SyncTransport: Sendable {
    var events: AsyncStream<MultipeerTransport.Event> { get }
    func start()
    func stop()
    func setPairedDevices(_ ids: Set<UUID>)
    func setPairingMode(_ mode: MultipeerTransport.PairingMode)
    func connectDiscoveredPeers()
    func disconnect(_ connection: MultipeerTransport.Connection)
}

/// Finds nearby VaultKeep devices over Wi-Fi / peer-to-peer Wi-Fi / Bluetooth and vends one `SyncChannel` per
/// connected peer. It only decides who may connect; authentication is the PSK handshake run on the channel
/// (`Pairing` or `SecureSession`), since discovery info and invitation contexts are unauthenticated.
///
/// Every running device both advertises and browses `vaultkeep-sync`, with its device id in the discovery info.
/// For a paired device, the side with the lexicographically smaller id string invites and initiates the session,
/// so two devices open one connection, not two. A joining device invites the inviter named in its `PairingInvite`.
/// Invitations are auto-accepted only from paired device ids, or pairing requests while hosting.
///
/// Each peer gets its own `MCSession`, so one connection can be dropped (`disconnect`) without touching the others.
///
/// iOS suspends networking in the background: call `start()` when the app becomes active and `stop()` when it
/// resigns. The iOS app's Info.plist needs `NSLocalNetworkUsageDescription` and `NSBonjourServices` with
/// `_vaultkeep-sync._tcp` and `_vaultkeep-sync._udp`.
public final class MultipeerTransport: NSObject, SyncTransport, @unchecked Sendable {
    public static let serviceType = "vaultkeep-sync"

    public enum PairingMode: Equatable, Sendable {
        case off
        /// Showing a `PairingInvite`: accept pairing connections from unknown devices.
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
        /// Open until the peer disconnects, `disconnect` drops it or the transport stops; then `receive()` throws
        /// `channelClosed`.
        public let channel: any SyncChannel

        public init(peerDeviceID: UUID, purpose: Purpose, channel: any SyncChannel) {
            self.peerDeviceID = peerDeviceID
            self.purpose = purpose
            self.channel = channel
        }
    }

    public enum Event: Sendable {
        case connected(Connection)
        /// The device declined an invitation or did not answer it. `connectDiscoveredPeers` invites it again if it is
        /// still nearby.
        case invitationFailed(UUID)
        /// The system did not let this device look for others or show itself. The transport has stopped.
        case searchFailed
    }

    /// What happens on the network, in order. Finishes when the transport is deallocated.
    public let events: AsyncStream<Event>

    private struct InvitationContext: Codable {
        var device: UUID
        var pairing: Bool
    }

    private struct Running {
        let advertiser: MCNearbyServiceAdvertiser
        let browser: MCNearbyServiceBrowser
    }

    /// One invited, accepted or connected peer, until it disconnects.
    private struct Link {
        let session: MCSession
        let device: UUID
        let purpose: Purpose
        /// Set once the peer is connected.
        var channel: MultipeerChannel?
    }

    private let device: DeviceInfo
    private let localPeer: MCPeerID
    private let continuation: AsyncStream<Event>.Continuation
    // All mutable state below is guarded by `lock`. MultipeerConnectivity calls are made outside it,
    // because MC may call delegate methods (which take the lock) from within them.
    private let lock = NSLock()
    private var running: Running?
    private var pairedDeviceIDs: Set<UUID>
    private var pairingMode = PairingMode.off
    /// Peers seen by the browser, with the device id from their discovery info.
    private var discovered: [MCPeerID: UUID] = [:]
    private var links: [MCPeerID: Link] = [:]

    public init(device: DeviceInfo, pairedDeviceIDs: Set<UUID>) {
        self.device = device
        self.pairedDeviceIDs = pairedDeviceIDs
        // The display name is broadcast in the clear; the device id avoids leaking the user's device name.
        localPeer = MCPeerID(displayName: device.id.uuidString)
        (events, continuation) = AsyncStream.makeStream()
        super.init()
    }

    deinit {
        continuation.finish()
    }

    public func start() {
        let started: Running? = lock.withLock {
            guard running == nil else { return nil }
            let advertiser = MCNearbyServiceAdvertiser(peer: localPeer, discoveryInfo: ["device": device.id.uuidString],
                                                       serviceType: Self.serviceType)
            let browser = MCNearbyServiceBrowser(peer: localPeer, serviceType: Self.serviceType)
            advertiser.delegate = self
            browser.delegate = self
            running = Running(advertiser: advertiser, browser: browser)
            return running
        }
        started?.advertiser.startAdvertisingPeer()
        started?.browser.startBrowsingForPeers()
    }

    /// Stops discovery and disconnects every peer; their channels close.
    public func stop() {
        let (stopped, open): (Running?, [Link]) = lock.withLock {
            defer {
                running = nil
                discovered = [:]
                links = [:]
            }
            return (running, Array(links.values))
        }
        guard let stopped else { return }
        stopped.advertiser.stopAdvertisingPeer()
        stopped.browser.stopBrowsingForPeers()
        for link in open { Self.close(link) }
    }

    /// Call after pairing or unpairing so the transport connects to (and accepts) exactly the paired devices.
    public func setPairedDevices(_ ids: Set<UUID>) {
        lock.withLock { pairedDeviceIDs = ids }
        connectDiscoveredPeers()
    }

    public func setPairingMode(_ mode: PairingMode) {
        lock.withLock { pairingMode = mode }
        connectDiscoveredPeers()
    }

    /// Drops one connection; its channel closes on both devices. A later invitation can connect the peer again.
    public func disconnect(_ connection: Connection) {
        guard let channel = connection.channel as? MultipeerChannel else { return }
        let dropped: Link? = lock.withLock {
            guard let peer = links.first(where: { $0.value.channel === channel })?.key else { return nil }
            return links.removeValue(forKey: peer)
        }
        if let dropped { Self.close(dropped) }
    }

    /// Invites every discovered peer the connection policy allows and that has no connection yet. Runs by itself
    /// when a peer is discovered and when the policy changes; call it to retry after a connection ended.
    public func connectDiscoveredPeers() {
        let (browser, invitations): (MCNearbyServiceBrowser?, [(MCPeerID, MCSession, Data)]) = lock.withLock {
            guard let running else { return (nil, []) }
            let invitations = discovered.compactMap { peer, id in
                reserveInvitation(peer, device: id).map { (peer, $0.0, $0.1) }
            }
            return (running.browser, invitations)
        }
        guard let browser else { return }
        for (peer, session, context) in invitations {
            browser.invitePeer(peer, to: session, withContext: context, timeout: 30)
        }
    }

    /// Stops, so that `start` tries again.
    private func searchFailed(_ isCurrent: (Running) -> Bool) {
        guard lock.withLock({ running.map(isCurrent) ?? false }) else { return }
        stop()
        continuation.yield(.searchFailed)
    }

    private static func close(_ link: Link) {
        link.session.disconnect()
        link.channel?.mailbox.close()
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

    private func makeLink(to peer: MCPeerID, device id: UUID, purpose: Purpose) -> MCSession {
        let session = MCSession(peer: localPeer, securityIdentity: nil, encryptionPreference: .required)
        session.delegate = self
        links[peer] = Link(session: session, device: id, purpose: purpose)
        return session
    }

    /// Reserves `peer` for an outgoing invitation if policy allows; returns its session and the invitation context.
    private func reserveInvitation(_ peer: MCPeerID, device id: UUID) -> (MCSession, Data)? {
        guard links[peer] == nil, let purpose = outgoingPurpose(for: id),
              let context = try? JSONEncoder().encode(InvitationContext(device: device.id, pairing: purpose == .joinPairing))
        else { return nil }
        return (makeLink(to: peer, device: id, purpose: purpose), context)
    }
}

extension MultipeerTransport: MCNearbyServiceBrowserDelegate {
    public func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID,
                        withDiscoveryInfo info: [String: String]?) {
        guard let id = info?["device"].flatMap(UUID.init(uuidString:)) else { return }
        let invitation: (MCSession, Data)? = lock.withLock {
            guard let running, running.browser === browser else { return nil }
            discovered[peerID] = id
            return reserveInvitation(peerID, device: id)
        }
        if let (session, context) = invitation {
            browser.invitePeer(peerID, to: session, withContext: context, timeout: 30)
        }
    }

    public func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        lock.withLock { _ = discovered.removeValue(forKey: peerID) }
    }

    public func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: any Error) {
        searchFailed { $0.browser === browser }
    }
}

extension MultipeerTransport: MCNearbyServiceAdvertiserDelegate {
    public func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID,
                           withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        let decoded = context.flatMap { try? JSONDecoder().decode(InvitationContext.self, from: $0) }
        let session: MCSession? = lock.withLock {
            guard let running, running.advertiser === advertiser, let decoded, links[peerID] == nil,
                  let purpose = incomingPurpose(for: decoded) else { return nil }
            return makeLink(to: peerID, device: decoded.device, purpose: purpose)
        }
        invitationHandler(session != nil, session)
    }

    public func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: any Error) {
        searchFailed { $0.advertiser === advertiser }
    }
}

extension MultipeerTransport: MCSessionDelegate {
    public func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        switch state {
        case .connected:
            let (connection, isDropped): (Connection?, Bool) = lock.withLock {
                guard let link = links[peerID], link.session === session else { return (nil, true) }
                guard link.channel == nil else { return (nil, false) }
                let channel = MultipeerChannel(session: session, peer: peerID)
                links[peerID]?.channel = channel
                return (Connection(peerDeviceID: link.device, purpose: link.purpose, channel: channel), false)
            }
            if let connection { continuation.yield(.connected(connection)) }
            // `stop` or `disconnect` dropped this link while the devices were still connecting.
            if isDropped { session.disconnect() }
        case .notConnected:
            // Also reached when an invitation is declined or times out. A session of a link that was already
            // dropped or replaced is ignored.
            let ended: Link? = lock.withLock {
                guard links[peerID]?.session === session else { return nil }
                return links.removeValue(forKey: peerID)
            }
            guard let ended else { return }
            if let channel = ended.channel {
                channel.mailbox.close()
            } else {
                continuation.yield(.invitationFailed(ended.device))
            }
        case .connecting:
            break
        @unknown default:
            break
        }
    }

    public func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        let channel: MultipeerChannel? = lock.withLock {
            guard let link = links[peerID], link.session === session else { return nil }
            return link.channel
        }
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
