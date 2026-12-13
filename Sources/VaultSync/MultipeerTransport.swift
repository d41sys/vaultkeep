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
/// Each peer gets its own `MCSession`, so one connection can be dropped (`disconnect`) without touching the others.
///
/// iOS suspends networking in the background: call `start()` when the app becomes active and `stop()` when it
/// resigns. The iOS app's Info.plist needs `NSLocalNetworkUsageDescription` and `NSBonjourServices` with
/// `_vaultkeep-sync._tcp` and `_vaultkeep-sync._udp`.
public final class MultipeerTransport: NSObject, @unchecked Sendable {
    public static let serviceType = "vaultkeep-sync"
    public static let stalePendingLinkTimeout: TimeInterval = 20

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
    }

    /// Connected peers, in connection order. Finishes when the transport is deallocated.
    public let connections: AsyncStream<Connection>
    /// Transport health transitions. Finishes when the transport is deallocated.
    public let healthUpdates: AsyncStream<TransportHealth>

    public var currentHealth: TransportHealth {
        lock.withLock { healthSnapshotLocked() }
    }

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
        let createdAt: Date
        /// Set once the peer is connected.
        var channel: MultipeerChannel?
    }

    private let device: DeviceInfo
    private let localPeer: MCPeerID
    private let continuation: AsyncStream<Connection>.Continuation
    private let healthContinuation: AsyncStream<TransportHealth>.Continuation
    // All mutable state below is guarded by `lock` (non-recursive NSLock). MultipeerConnectivity calls and
    // stream yields are made strictly outside it, because MC may invoke delegate methods (which take `lock`)
    // synchronously from within them.
    private let lock = NSLock()
    private var running: Running?
    private var pairedDeviceIDs: Set<UUID>
    private var pairingMode = PairingMode.off
    /// Peers seen by the browser, with the device id from their discovery info.
    private var discovered: [MCPeerID: UUID] = [:]
    private var links: [MCPeerID: Link] = [:]
    private var advertisingError: String?
    private var browsingError: String?

    public init(device: DeviceInfo, pairedDeviceIDs: Set<UUID>) {
        self.device = device
        self.pairedDeviceIDs = pairedDeviceIDs
        // The display name is broadcast in the clear; the device id avoids leaking the user's device name.
        localPeer = MCPeerID(displayName: device.id.uuidString)
        (connections, continuation) = AsyncStream.makeStream()
        (healthUpdates, healthContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        super.init()
    }

    deinit {
        continuation.finish()
        healthContinuation.finish()
    }

    public func start() {
        let (started, health): (Running?, TransportHealth?) = lock.withLock {
            guard running == nil else { return (nil, nil) }
            advertisingError = nil
            browsingError = nil
            let advertiser = MCNearbyServiceAdvertiser(peer: localPeer, discoveryInfo: ["device": device.id.uuidString],
                                                       serviceType: Self.serviceType)
            let browser = MCNearbyServiceBrowser(peer: localPeer, serviceType: Self.serviceType)
            advertiser.delegate = self
            browser.delegate = self
            let active = Running(advertiser: advertiser, browser: browser)
            running = active
            return (active, healthSnapshotLocked())
        }
        if let health { healthContinuation.yield(health) }
        started?.advertiser.startAdvertisingPeer()
        started?.browser.startBrowsingForPeers()
    }

    /// Stops discovery and disconnects every peer; their channels close.
    public func stop() {
        let (stopped, open, health): (Running?, [Link], TransportHealth?) = lock.withLock {
            guard let running else { return (nil, [], nil) }
            self.running = nil
            discovered = [:]
            let open = Array(links.values)
            links = [:]
            advertisingError = nil
            browsingError = nil
            return (running, open, healthSnapshotLocked())
        }
        guard let stopped else { return }
        stopped.advertiser.stopAdvertisingPeer()
        stopped.browser.stopBrowsingForPeers()
        for link in open { Self.close(link) }
        if let health { healthContinuation.yield(health) }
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
        let (dropped, health): (Link?, TransportHealth?) = lock.withLock {
            guard let peer = links.first(where: { $0.value.channel === channel })?.key else { return (nil, nil) }
            let removed = links.removeValue(forKey: peer)
            return (removed, healthSnapshotLocked())
        }
        if let dropped { Self.close(dropped) }
        if let health { healthContinuation.yield(health) }
    }

    /// Drops pending invitations/handshakes that never reached `.connected` within `olderThan` seconds so a stuck
    /// `MCSession` cannot block future reconnects. Returns the number of reaped pending links.
    @discardableResult
    public func reapStalePendingLinks(olderThan: TimeInterval = stalePendingLinkTimeout, now: Date = Date()) -> Int {
        let (stale, health): ([Link], TransportHealth?) = lock.withLock {
            let stalePeers = links.compactMap { peer, link -> MCPeerID? in
                guard link.channel == nil, now.timeIntervalSince(link.createdAt) >= olderThan else { return nil }
                return peer
            }
            guard !stalePeers.isEmpty else { return ([], nil) }
            let removed = stalePeers.compactMap { links.removeValue(forKey: $0) }
            return (removed, healthSnapshotLocked())
        }
        for link in stale { Self.close(link) }
        if let health { healthContinuation.yield(health) }
        return stale.count
    }

    /// Invites every discovered peer the connection policy allows and that has no connection yet. Runs by itself
    /// when a peer is discovered and when the policy changes; call it to retry after a connection ended.
    public func connectDiscoveredPeers() {
        reapStalePendingLinks()
        let (browser, invitations, health): (MCNearbyServiceBrowser?, [(MCPeerID, MCSession, Data)], TransportHealth?) = lock.withLock {
            guard let running else { return (nil, [], nil) }
            let invitations = discovered.compactMap { peer, id in
                reserveInvitation(peer, device: id).map { (peer, $0.0, $0.1) }
            }
            return (running.browser, invitations, invitations.isEmpty ? nil : healthSnapshotLocked())
        }
        if let health { healthContinuation.yield(health) }
        guard let browser else { return }
        for (peer, session, context) in invitations {
            browser.invitePeer(peer, to: session, withContext: context, timeout: 30)
        }
    }

    private static func close(_ link: Link) {
        link.session.disconnect()
        link.channel?.mailbox.close()
    }

    // MARK: Connection policy (call with `lock` held)

    private func healthSnapshotLocked() -> TransportHealth {
        var connected = 0
        var pending = 0
        for link in links.values {
            if link.channel != nil {
                connected += 1
            } else {
                pending += 1
            }
        }
        return TransportHealth(
            isRunning: running != nil,
            advertisingError: advertisingError,
            browsingError: browsingError,
            discoveredPeerCount: discovered.count,
            connectedPeerCount: connected,
            pendingLinkCount: pending
        )
    }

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

    private func makeLink(to peer: MCPeerID, device id: UUID, purpose: Purpose, createdAt: Date = Date()) -> MCSession {
        let session = MCSession(peer: localPeer, securityIdentity: nil, encryptionPreference: .required)
        session.delegate = self
        links[peer] = Link(session: session, device: id, purpose: purpose, createdAt: createdAt)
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
        reapStalePendingLinks()
        let (invitation, health): ((MCSession, Data)?, TransportHealth?) = lock.withLock {
            guard let running, running.browser === browser else { return (nil, nil) }
            discovered[peerID] = id
            let invite = reserveInvitation(peerID, device: id)
            return (invite, healthSnapshotLocked())
        }
        if let health { healthContinuation.yield(health) }
        if let (session, context) = invitation {
            browser.invitePeer(peerID, to: session, withContext: context, timeout: 30)
        }
    }

    public func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        let health: TransportHealth? = lock.withLock {
            guard running?.browser === browser else { return nil }
            guard discovered.removeValue(forKey: peerID) != nil else { return nil }
            return healthSnapshotLocked()
        }
        if let health { healthContinuation.yield(health) }
    }

    public func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: any Error) {
        let sanitized = SyncEventLog.sanitizeError(error)
        let health: TransportHealth? = lock.withLock {
            guard running?.browser === browser else { return nil }
            browsingError = sanitized
            return healthSnapshotLocked()
        }
        if let health { healthContinuation.yield(health) }
    }
}

extension MultipeerTransport: MCNearbyServiceAdvertiserDelegate {
    public func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID,
                           withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        reapStalePendingLinks()
        let decoded = context.flatMap { try? JSONDecoder().decode(InvitationContext.self, from: $0) }
        let (session, health): (MCSession?, TransportHealth?) = lock.withLock {
            guard let running, running.advertiser === advertiser, let decoded, links[peerID] == nil,
                  let purpose = incomingPurpose(for: decoded) else { return (nil, nil) }
            let session = makeLink(to: peerID, device: decoded.device, purpose: purpose)
            return (session, healthSnapshotLocked())
        }
        if let health { healthContinuation.yield(health) }
        invitationHandler(session != nil, session)
    }

    public func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: any Error) {
        let sanitized = SyncEventLog.sanitizeError(error)
        let health: TransportHealth? = lock.withLock {
            guard running?.advertiser === advertiser else { return nil }
            advertisingError = sanitized
            return healthSnapshotLocked()
        }
        if let health { healthContinuation.yield(health) }
    }
}

extension MultipeerTransport: MCSessionDelegate {
    public func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        switch state {
        case .connected:
            let (connection, health): (Connection?, TransportHealth?) = lock.withLock {
                guard let link = links[peerID], link.session === session, link.channel == nil else { return (nil, nil) }
                let channel = MultipeerChannel(session: session, peer: peerID)
                links[peerID]?.channel = channel
                let conn = Connection(peerDeviceID: link.device, purpose: link.purpose, channel: channel)
                return (conn, healthSnapshotLocked())
            }
            if let health { healthContinuation.yield(health) }
            if let connection { continuation.yield(connection) }
        case .notConnected:
            // Also reached when an invitation is declined or times out. A session of a link that was already
            // dropped or replaced is ignored.
            let (ended, health): (Link?, TransportHealth?) = lock.withLock {
                guard links[peerID]?.session === session else { return (nil, nil) }
                let removed = links.removeValue(forKey: peerID)
                return (removed, healthSnapshotLocked())
            }
            ended?.channel?.mailbox.close()
            if let health { healthContinuation.yield(health) }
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
