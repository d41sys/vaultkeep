import Foundation
import Synchronization
import Testing
import VaultCore
import VaultPlatform
import VaultSync

// MARK: Fixtures

/// Stands in for the local network: records whether this device is visible on it.
private final class FakeNetwork: SyncTransport {
    let connections: AsyncStream<MultipeerTransport.Connection>
    private let continuation: AsyncStream<MultipeerTransport.Connection>.Continuation
    private let running = Mutex(false)

    init() { (connections, continuation) = AsyncStream.makeStream() }

    var isRunning: Bool { running.withLock { $0 } }

    /// Connects the coordinator under test to `device`, which holds the other end of the returned channel.
    func connect(_ device: DeviceInfo, for purpose: MultipeerTransport.Purpose) -> MemoryChannel {
        let (near, far) = MemoryChannel.pair()
        continuation.yield(.init(peerDeviceID: device.id, purpose: purpose, channel: near))
        return far
    }

    func start() { running.withLock { $0 = true } }
    func stop() { running.withLock { $0 = false } }
    func setPairedDevices(_ ids: Set<UUID>) {}
    func setPairingMode(_ mode: MultipeerTransport.PairingMode) {}
    func connectDiscoveredPeers() {}
    func disconnect(_ connection: MultipeerTransport.Connection) {}
}

/// One end of an in-memory link.
private final class MemoryChannel: SyncChannel {
    private let incoming: AsyncStream<Data>
    private let outgoing: AsyncStream<Data>.Continuation

    private init(incoming: AsyncStream<Data>, outgoing: AsyncStream<Data>.Continuation) {
        self.incoming = incoming
        self.outgoing = outgoing
    }

    static func pair() -> (MemoryChannel, MemoryChannel) {
        let (toA, sendToA) = AsyncStream<Data>.makeStream()
        let (toB, sendToB) = AsyncStream<Data>.makeStream()
        return (MemoryChannel(incoming: toA, outgoing: sendToB), MemoryChannel(incoming: toB, outgoing: sendToA))
    }

    func send(_ data: Data) async throws { outgoing.yield(data) }

    func receive() async throws -> Data {
        for await data in incoming { return data }
        throw SyncError.channelClosed
    }
}

/// App settings of its own, removed when the test ends.
private final class TemporaryDefaults {
    private let name = "VaultPlatformTests-\(UUID().uuidString)"
    let defaults: UserDefaults

    init() { defaults = UserDefaults(suiteName: name)! }
    deinit { defaults.removePersistentDomain(forName: name) }
}

// MARK: Turning sync on and off

@MainActor
@Suite(.timeLimit(.minutes(1))) struct SyncSwitchTests {
    let folder = TemporaryVaultFolder()
    private let settings = TemporaryDefaults()
    private let network = FakeNetwork()

    private func coordinator(_ session: VaultSession? = nil) -> SyncCoordinator {
        SyncCoordinator(session: session ?? folder.session(), device: DeviceInfo(id: UUID(), name: "Test Mac"),
                        keychainAccessGroup: nil, defaults: settings.defaults, transport: network)
    }

    @Test func aNewUsersMacStaysOffTheNetwork() {
        coordinator().start()

        #expect(!network.isRunning)
    }

    @Test func theChoiceSurvivesARestart() {
        coordinator().isEnabled = true
        #expect(network.isRunning)
        network.stop()

        let afterRestart = coordinator()
        afterRestart.start()

        #expect(afterRestart.isEnabled)
        #expect(network.isRunning)
    }

    @Test func turningSyncOffLeavesTheNetworkAtOnce() {
        let sync = coordinator()
        sync.isEnabled = true

        sync.isEnabled = false

        #expect(!network.isRunning)
        sync.start()
        #expect(!network.isRunning)
        #expect(!coordinator().isEnabled)
    }

    @Test func turningSyncOffWithdrawsAPairingCode() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let sync = coordinator(session)
        sync.isEnabled = true
        try sync.beginHosting()

        sync.isEnabled = false

        #expect(sync.pairingStatus == .idle)
        #expect(throws: SyncCoordinator.SyncIsOff.self) { try sync.beginHosting() }
        #expect(sync.pairingStatus == .idle)
    }

    // A device without a vault cannot reach the Devices screen, so joining a vault turns sync on by itself.

    @Test func joiningAVaultTurnsSyncOn() async throws {
        let session = folder.session()
        let sync = coordinator(session)
        let inviter = DeviceInfo(id: UUID(), name: "Other Mac")
        let invite = PairingInvite(inviter: inviter)
        let identity = try UnlockedVault.create(password: "other password", kdf: TemporaryVaultFolder.kdf).identity

        try sync.join(scannedText: invite.encoded)
        #expect(network.isRunning)
        #expect(!sync.isEnabled)
        _ = try await Pairing.host(invite, identity: identity, over: network.connect(inviter, for: .joinPairing))
        await settle { sync.pairingStatus == .paired(deviceName: "Other Mac") }

        #expect(sync.isEnabled)
        #expect(network.isRunning)
        #expect(coordinator().isEnabled)
        #expect(session.vault?.vaultID == identity.vaultID)
    }

    /// `swift test` runs without a signature that allows the Keychain, just like the preview build.
    @Test func anUnsignedBuildSaysThatPairingsAreNotKept() async throws {
        let sync = coordinator()
        #expect(!sync.keepsPairings)
        let inviter = DeviceInfo(id: UUID(), name: "Other Mac")
        let invite = PairingInvite(inviter: inviter)
        let identity = try UnlockedVault.create(password: "other password", kdf: TemporaryVaultFolder.kdf).identity

        try sync.join(scannedText: invite.encoded)
        _ = try await Pairing.host(invite, identity: identity, over: network.connect(inviter, for: .joinPairing))
        await settle { !sync.pairedDevices.isEmpty }

        // It is no failure the user could do something about.
        #expect(sync.pairedDevices.map(\.name) == ["Other Mac"])
        #expect(sync.storageError == nil)
    }

    @Test func givingUpOnJoiningLeavesTheNetwork() throws {
        let sync = coordinator()
        try sync.join(scannedText: PairingInvite(inviter: DeviceInfo(id: UUID(), name: "Other Mac")).encoded)

        sync.cancelPairing()

        #expect(!network.isRunning)
        #expect(!sync.isEnabled)
    }

    @Test func aFailedJoinLeavesTheNetwork() async throws {
        let sync = coordinator()
        let inviter = DeviceInfo(id: UUID(), name: "Other Mac")
        let identity = try UnlockedVault.create(password: "other password", kdf: TemporaryVaultFolder.kdf).identity
        try sync.join(scannedText: PairingInvite(inviter: inviter).encoded)

        // The other device shows a newer code by now.
        _ = try? await Pairing.host(PairingInvite(inviter: inviter), identity: identity,
                                    over: network.connect(inviter, for: .joinPairing))
        await settle { if case .failed = sync.pairingStatus { true } else { false } }

        #expect(!network.isRunning)
        #expect(!sync.isEnabled)
    }

    @Test func givingUpDuringTheHandshakeStoresNoVault() async throws {
        let session = folder.session()
        let sync = coordinator(session)
        let inviter = DeviceInfo(id: UUID(), name: "Other Mac")
        try sync.join(scannedText: PairingInvite(inviter: inviter).encoded)
        let other = network.connect(inviter, for: .joinPairing)
        _ = try await other.receive()

        sync.cancelPairing()
        await settle { false }

        #expect(sync.pairingStatus == .idle)
        #expect(!network.isRunning)
        #expect(!folder.store.exists)
    }

    /// Lets the coordinator's own tasks run until `condition` holds, or for a moment if it never does.
    private func settle(until condition: () -> Bool) async {
        for _ in 0..<50 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }
}
