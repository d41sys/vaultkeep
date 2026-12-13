#if canImport(MultipeerConnectivity)
import Foundation
import MultipeerConnectivity
import Testing
@testable import VaultSync

@Suite struct MultipeerTransportHardeningTests {
    private func makeTransport(
        localID: UUID = UUID(),
        paired: Set<UUID> = []
    ) -> (MultipeerTransport, MCNearbyServiceAdvertiser, MCNearbyServiceBrowser) {
        let transport = MultipeerTransport(device: DeviceInfo(id: localID, name: "Local"), pairedDeviceIDs: paired)
        let advertiser = MCNearbyServiceAdvertiser(
            peer: transport.localPeerID,
            discoveryInfo: ["device": localID.uuidString],
            serviceType: MultipeerTransport.serviceType
        )
        let browser = MCNearbyServiceBrowser(
            peer: transport.localPeerID,
            serviceType: MultipeerTransport.serviceType
        )
        transport.installRunningForTesting(advertiser: advertiser, browser: browser)
        return (transport, advertiser, browser)
    }

    private func paddedContext(device: UUID, pairing: Bool, totalBytes: Int) throws -> Data {
        let base = try JSONEncoder().encode(MultipeerTransport.InvitationContext(device: device, pairing: pairing))
        #expect(base.count <= totalBytes)
        return base + Data(repeating: UInt8(ascii: " "), count: totalBytes - base.count)
    }

    // MARK: - Invitation Context Size Bound

    @Test func invitationContextDecodingEnforces512ByteBound() throws {
        #expect(MultipeerTransport.maxInvitationContextBytes == 512)

        let peerID = UUID()
        let atLimit = try paddedContext(device: peerID, pairing: false, totalBytes: 512)
        let decoded = try #require(MultipeerTransport.decodeInvitationContext(atLimit))
        #expect(decoded == MultipeerTransport.InvitationContext(device: peerID, pairing: false))

        let overLimit = try paddedContext(device: peerID, pairing: false, totalBytes: 513)
        #expect(MultipeerTransport.decodeInvitationContext(overLimit) == nil)
        #expect(MultipeerTransport.decodeInvitationContext(nil) == nil)
        #expect(MultipeerTransport.decodeInvitationContext(Data()) == nil)
        #expect(MultipeerTransport.decodeInvitationContext(Data("not json".utf8)) == nil)
    }

    @Test func advertiserRejectsOversizedInvitationContext() throws {
        let localID = UUID()
        let remoteID = UUID()
        let (transport, advertiser, _) = makeTransport(localID: localID, paired: [remoteID])
        let remotePeer = MCPeerID(displayName: remoteID.uuidString)
        let oversized = try paddedContext(device: remoteID, pairing: false, totalBytes: 513)

        var accepted: Bool?
        var session: MCSession?
        transport.advertiser(advertiser, didReceiveInvitationFromPeer: remotePeer, withContext: oversized) { ok, s in
            accepted = ok
            session = s
        }

        #expect(accepted == false)
        #expect(session == nil)
        #expect(transport.activeLinksSnapshot.isEmpty)
        transport.stop()
    }

    // MARK: - Self-Discovery and Self-Invitation Reflection Rejection

    @Test func policyHelpersRejectLocalDeviceID() {
        let localID = UUID()
        let transport = MultipeerTransport(device: DeviceInfo(id: localID, name: "Local"), pairedDeviceIDs: [localID])

        transport.setPairingMode(.joining(inviterID: localID))
        #expect(transport.outgoingPurpose(for: localID) == nil)

        transport.setPairingMode(.hosting)
        #expect(transport.incomingPurpose(for: .init(device: localID, pairing: true)) == nil)
        #expect(transport.incomingPurpose(for: .init(device: localID, pairing: false)) == nil)
    }

    @Test func browserRejectsSelfPeerAndSelfDeviceUUID() {
        let localID = UUID()
        let otherID = UUID()
        let (transport, _, browser) = makeTransport(localID: localID, paired: [localID, otherID])
        let otherPeer = MCPeerID(displayName: otherID.uuidString)

        // Same MCPeerID as localPeer (even with another device UUID in discoveryInfo).
        transport.browser(browser, foundPeer: transport.localPeerID, withDiscoveryInfo: ["device": otherID.uuidString])
        // Different MCPeerID claiming our local device UUID.
        transport.browser(browser, foundPeer: otherPeer, withDiscoveryInfo: ["device": localID.uuidString])

        #expect(transport.discoveredSnapshot.isEmpty)
        #expect(transport.activeLinksSnapshot.isEmpty)
        transport.stop()
    }

    @Test func advertiserRejectsSelfPeerAndSelfDeviceUUID() throws {
        let localID = UUID()
        let otherID = UUID()
        let (transport, advertiser, _) = makeTransport(localID: localID, paired: [localID, otherID])
        transport.setPairingMode(.hosting)
        let otherPeer = MCPeerID(displayName: otherID.uuidString)

        let selfContext = try JSONEncoder().encode(MultipeerTransport.InvitationContext(device: localID, pairing: true))
        let otherContext = try JSONEncoder().encode(MultipeerTransport.InvitationContext(device: otherID, pairing: true))

        var selfDeviceAccepted: Bool?
        transport.advertiser(advertiser, didReceiveInvitationFromPeer: otherPeer, withContext: selfContext) { ok, session in
            selfDeviceAccepted = ok
            #expect(session == nil)
        }
        #expect(selfDeviceAccepted == false)

        var selfPeerAccepted: Bool?
        transport.advertiser(advertiser, didReceiveInvitationFromPeer: transport.localPeerID, withContext: otherContext) { ok, session in
            selfPeerAccepted = ok
            #expect(session == nil)
        }
        #expect(selfPeerAccepted == false)

        #expect(transport.activeLinksSnapshot.isEmpty)
        transport.stop()
    }

    // MARK: - Unpair Revocation

    @Test func setPairedDevicesRevokesPendingAndActiveSyncLinksForUnpairedPeers() async {
        let localID = UUID()
        let removedPendingID = UUID()
        let removedConnectedID = UUID()
        let keptID = UUID()
        let transport = MultipeerTransport(
            device: DeviceInfo(id: localID, name: "Local"),
            pairedDeviceIDs: [removedPendingID, removedConnectedID, keptID]
        )

        let pendingPeer = MCPeerID(displayName: removedPendingID.uuidString)
        let connectedPeer = MCPeerID(displayName: removedConnectedID.uuidString)
        let keptPeer = MCPeerID(displayName: keptID.uuidString)

        let (pendingSession, _) = transport.installLinkForTesting(
            peer: pendingPeer, device: removedPendingID, purpose: .sync(initiates: true), connected: false
        )
        let (connectedSession, connectedConn) = transport.installLinkForTesting(
            peer: connectedPeer, device: removedConnectedID, purpose: .sync(initiates: false), connected: true
        )
        let (keptSession, keptConn) = transport.installLinkForTesting(
            peer: keptPeer, device: keptID, purpose: .sync(initiates: true), connected: true
        )

        transport.setPairedDevices([keptID])

        let snapshot = transport.activeLinksSnapshot
        #expect(snapshot[pendingPeer] == nil)
        #expect(snapshot[connectedPeer] == nil)
        #expect(snapshot[keptPeer] == .init(device: keptID, purpose: .sync(initiates: true), isConnected: true))

        #expect(pendingSession.delegate == nil)
        #expect(connectedSession.delegate == nil)
        #expect(keptSession.delegate === transport)

        await #expect(throws: SyncError.channelClosed) {
            _ = try await connectedConn!.channel.receive()
        }

        // Kept peer channel stays open and receives frames.
        let payload = Data("still-paired".utf8)
        transport.session(keptSession, didReceive: payload, fromPeer: keptPeer)
        let received = try? await keptConn!.channel.receive()
        #expect(received == payload)

        transport.stop()
    }

    // MARK: - Pairing Mode Transitions & Post-Pairing Sync Preservation

    @Test func hostDidPairPreservesAndUpgradesConnectedLinkWhileClosingPendingAndUnpaired() async throws {
        let localID = UUID()
        let pairedPeerID = UUID()
        let pendingPeerID = UUID()
        let strangerPeerID = UUID()

        let transport = MultipeerTransport(device: DeviceInfo(id: localID, name: "Host"), pairedDeviceIDs: [])
        transport.setPairingMode(.hosting)

        let pairedPeer = MCPeerID(displayName: pairedPeerID.uuidString)
        let pendingPeer = MCPeerID(displayName: pendingPeerID.uuidString)
        let strangerPeer = MCPeerID(displayName: strangerPeerID.uuidString)

        let (pairedSession, pairedConn) = transport.installLinkForTesting(
            peer: pairedPeer, device: pairedPeerID, purpose: .hostPairing, connected: true
        )
        let (pendingSession, _) = transport.installLinkForTesting(
            peer: pendingPeer, device: pendingPeerID, purpose: .hostPairing, connected: false
        )
        let (strangerSession, strangerConn) = transport.installLinkForTesting(
            peer: strangerPeer, device: strangerPeerID, purpose: .hostPairing, connected: true
        )

        // Mirrors SyncCoordinator.didPair(): persist paired devices, then exit pairing mode.
        transport.setPairedDevices([pairedPeerID, pendingPeerID])
        transport.setPairingMode(.off)

        let expectedPurpose = MultipeerTransport.Purpose.sync(initiates: localID.uuidString < pairedPeerID.uuidString)
        let snapshot = transport.activeLinksSnapshot
        #expect(snapshot.count == 1)
        #expect(snapshot[pairedPeer] == .init(device: pairedPeerID, purpose: expectedPurpose, isConnected: true))
        #expect(snapshot[pendingPeer] == nil)
        #expect(snapshot[strangerPeer] == nil)

        // Pending and unpaired pairing links are closed immediately.
        #expect(pendingSession.delegate == nil)
        #expect(strangerSession.delegate == nil)
        await #expect(throws: SyncError.channelClosed) {
            _ = try await strangerConn!.channel.receive()
        }

        // Newly paired link remains open for the immediate post-pairing syncLoop.
        #expect(pairedSession.delegate === transport)
        let frame = Data("post-pairing-sync".utf8)
        transport.session(pairedSession, didReceive: frame, fromPeer: pairedPeer)
        #expect(try await pairedConn!.channel.receive() == frame)

        // Because purpose was upgraded to .sync, a subsequent unpair revokes the link.
        transport.setPairedDevices([])
        #expect(transport.activeLinksSnapshot.isEmpty)
        #expect(pairedSession.delegate == nil)
        await #expect(throws: SyncError.channelClosed) {
            _ = try await pairedConn!.channel.receive()
        }
    }

    @Test func joinDidPairPreservesAndUpgradesConnectedLinkAndSwitchingInviterRevokesUnpaired() async throws {
        let localID = UUID()
        let hostAID = UUID()
        let hostBID = UUID()

        // 1) Successful join + didPair preserves and upgrades the connected joinPairing link.
        let joiner = MultipeerTransport(device: DeviceInfo(id: localID, name: "Joiner"), pairedDeviceIDs: [])
        joiner.setPairingMode(.joining(inviterID: hostAID))
        let hostAPeer = MCPeerID(displayName: hostAID.uuidString)
        let (hostASession, hostAConn) = joiner.installLinkForTesting(
            peer: hostAPeer, device: hostAID, purpose: .joinPairing, connected: true
        )

        joiner.setPairedDevices([hostAID])
        joiner.setPairingMode(.off)

        let expectedPurpose = MultipeerTransport.Purpose.sync(initiates: localID.uuidString < hostAID.uuidString)
        #expect(joiner.activeLinksSnapshot[hostAPeer] == .init(device: hostAID, purpose: expectedPurpose, isConnected: true))
        #expect(hostASession.delegate === joiner)

        let syncFrame = Data("joiner-sync".utf8)
        joiner.session(hostASession, didReceive: syncFrame, fromPeer: hostAPeer)
        #expect(try await hostAConn!.channel.receive() == syncFrame)

        // Future unpair revokes the upgraded link.
        joiner.setPairedDevices([])
        #expect(joiner.activeLinksSnapshot.isEmpty)
        #expect(hostASession.delegate == nil)
        await #expect(throws: SyncError.channelClosed) {
            _ = try await hostAConn!.channel.receive()
        }

        // 2) Switching to a different inviter revokes an unpaired joinPairing link.
        let switcher = MultipeerTransport(device: DeviceInfo(id: localID, name: "Switcher"), pairedDeviceIDs: [])
        switcher.setPairingMode(.joining(inviterID: hostAID))
        let (oldSession, oldConn) = switcher.installLinkForTesting(
            peer: hostAPeer, device: hostAID, purpose: .joinPairing, connected: true
        )
        switcher.setPairingMode(.joining(inviterID: hostBID))

        #expect(switcher.activeLinksSnapshot.isEmpty)
        #expect(oldSession.delegate == nil)
        await #expect(throws: SyncError.channelClosed) {
            _ = try await oldConn!.channel.receive()
        }
    }

    // MARK: - Disconnect, Stop, and Deinit Cleanup

    @Test func disconnectClosesMailboxEvenWhenLinkWasAlreadyRemoved() async {
        let localID = UUID()
        let peerID = UUID()
        let transport = MultipeerTransport(device: DeviceInfo(id: localID, name: "Local"), pairedDeviceIDs: [peerID])
        let remotePeer = MCPeerID(displayName: peerID.uuidString)
        let standaloneSession = MCSession(peer: transport.localPeerID, securityIdentity: nil, encryptionPreference: .required)
        let standaloneChannel = MultipeerChannel(session: standaloneSession, peer: remotePeer)
        let detachedConnection = MultipeerTransport.Connection(
            peerDeviceID: peerID, purpose: .sync(initiates: true), channel: standaloneChannel
        )

        // Link is not in `links`, yet disconnect must still close the channel's mailbox.
        transport.disconnect(detachedConnection)
        await #expect(throws: SyncError.channelClosed) {
            _ = try await standaloneChannel.receive()
        }
    }

    @Test func stopClearsDelegatesAndClosesOpenLinksEvenWhenNotStarted() async {
        let localID = UUID()
        let peerID = UUID()
        let (transport, advertiser, browser) = makeTransport(localID: localID, paired: [peerID])
        let peer = MCPeerID(displayName: peerID.uuidString)
        let (session, conn) = transport.installLinkForTesting(
            peer: peer, device: peerID, purpose: .sync(initiates: true), connected: true
        )

        transport.stop()
        #expect(advertiser.delegate == nil)
        #expect(browser.delegate == nil)
        #expect(session.delegate == nil)
        #expect(transport.activeLinksSnapshot.isEmpty)
        #expect(transport.discoveredSnapshot.isEmpty)
        await #expect(throws: SyncError.channelClosed) {
            _ = try await conn!.channel.receive()
        }

        // Now install a link while `running == nil` (started == false) and call stop().
        let (unstartedSession, unstartedConn) = transport.installLinkForTesting(
            peer: peer, device: peerID, purpose: .sync(initiates: false), connected: true
        )
        transport.stop()
        #expect(unstartedSession.delegate == nil)
        #expect(transport.activeLinksSnapshot.isEmpty)
        await #expect(throws: SyncError.channelClosed) {
            _ = try await unstartedConn!.channel.receive()
        }
    }

    @Test func deinitClearsDelegatesClosesLinksAndFinishesConnectionsStream() async {
        let localID = UUID()
        let peerID = UUID()
        let peer = MCPeerID(displayName: peerID.uuidString)

        var transport: MultipeerTransport? = MultipeerTransport(
            device: DeviceInfo(id: localID, name: "Local"), pairedDeviceIDs: [peerID]
        )
        let advertiser = MCNearbyServiceAdvertiser(
            peer: transport!.localPeerID,
            discoveryInfo: ["device": localID.uuidString],
            serviceType: MultipeerTransport.serviceType
        )
        let browser = MCNearbyServiceBrowser(
            peer: transport!.localPeerID,
            serviceType: MultipeerTransport.serviceType
        )
        transport!.installRunningForTesting(advertiser: advertiser, browser: browser)
        let (session, conn) = transport!.installLinkForTesting(
            peer: peer, device: peerID, purpose: .sync(initiates: true), connected: true
        )
        let stream = transport!.connections

        #expect(advertiser.delegate != nil)
        #expect(browser.delegate != nil)
        #expect(session.delegate != nil)

        transport = nil

        #expect(advertiser.delegate == nil)
        #expect(browser.delegate == nil)
        #expect(session.delegate == nil)
        await #expect(throws: SyncError.channelClosed) {
            _ = try await conn!.channel.receive()
        }

        var yielded = 0
        for await _ in stream { yielded += 1 }
        #expect(yielded == 0)
    }
}
#endif
