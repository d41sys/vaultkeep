import Foundation
import Synchronization
import Testing
import VaultCore
import VaultPlatform
import VaultSync

// MARK: Fixtures

/// Stands in for the local network: records whether this device is visible on it. Like the real one, it closes the
/// connections it drops.
private final class FakeNetwork: SyncTransport {
    let connections: AsyncStream<MultipeerTransport.Connection>
    private let continuation: AsyncStream<MultipeerTransport.Connection>.Continuation
    private let running = Mutex(false)
    private let channels = Mutex<[MemoryChannel]>([])

    init() { (connections, continuation) = AsyncStream.makeStream() }

    var isRunning: Bool { running.withLock { $0 } }

    /// Connects the coordinator under test to `device`, which holds the other end of the returned channel.
    /// `onStep` runs after each message the coordinator sends or receives, before it goes on.
    func connect(_ device: DeviceInfo, for purpose: MultipeerTransport.Purpose,
                 onStep: @escaping @Sendable (MemoryChannel.Step) async -> Void = { _ in }) -> MemoryChannel {
        let (near, far) = MemoryChannel.pair(onStep: onStep)
        channels.withLock { $0.append(near) }
        continuation.yield(.init(peerDeviceID: device.id, purpose: purpose, channel: near))
        return far
    }

    func start() { running.withLock { $0 = true } }
    func stop() {
        running.withLock { $0 = false }
        for channel in channels.withLock({ $0 }) { channel.close() }
    }
    func setPairedDevices(_ ids: Set<UUID>) {}
    func setPairingMode(_ mode: MultipeerTransport.PairingMode) {}
    func connectDiscoveredPeers() {}
    func disconnect(_ connection: MultipeerTransport.Connection) { (connection.channel as? MemoryChannel)?.close() }
}

/// One end of an in-memory link. Closing one end closes both.
private final class MemoryChannel: SyncChannel {
    /// How many messages this end has sent or received so far.
    enum Step: Equatable { case sent(Int), received(Int) }

    private let onStep: @Sendable (Step) async -> Void
    private let counts = Mutex((sent: 0, received: 0))
    private let incoming: AsyncStream<Data>
    private let ownInbox: AsyncStream<Data>.Continuation
    private let outgoing: AsyncStream<Data>.Continuation

    private init(incoming: AsyncStream<Data>, ownInbox: AsyncStream<Data>.Continuation,
                 outgoing: AsyncStream<Data>.Continuation, onStep: @escaping @Sendable (Step) async -> Void) {
        self.onStep = onStep
        self.incoming = incoming
        self.ownInbox = ownInbox
        self.outgoing = outgoing
    }

    func close() {
        ownInbox.finish()
        outgoing.finish()
    }

    static func pair(onStep: @escaping @Sendable (Step) async -> Void) -> (MemoryChannel, MemoryChannel) {
        let (toA, sendToA) = AsyncStream<Data>.makeStream()
        let (toB, sendToB) = AsyncStream<Data>.makeStream()
        return (MemoryChannel(incoming: toA, ownInbox: sendToA, outgoing: sendToB, onStep: onStep),
                MemoryChannel(incoming: toB, ownInbox: sendToB, outgoing: sendToA, onStep: { _ in }))
    }

    func send(_ data: Data) async throws {
        outgoing.yield(data)
        await onStep(.sent(counts.withLock { $0.sent += 1; return $0.sent }))
    }

    func receive() async throws -> Data {
        for await data in incoming {
            await onStep(.received(counts.withLock { $0.received += 1; return $0.received }))
            return data
        }
        throw SyncError.channelClosed
    }
}

/// The other device's end of a link that breaks before a message goes out, once `isBroken` holds.
private struct BreakingChannel: SyncChannel {
    let base: MemoryChannel
    let isBroken: @MainActor @Sendable () -> Bool

    func send(_ data: Data) async throws {
        guard await !isBroken() else { throw SyncError.channelClosed }
        try await base.send(data)
    }

    func receive() async throws -> Data { try await base.receive() }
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

    @Test(arguments: [false, true])
    func givingUpDuringTheHandshakePairsNothing(syncIsOn: Bool) async throws {
        let sync = coordinator()
        sync.isEnabled = syncIsOn
        let inviter = DeviceInfo(id: UUID(), name: "Other Mac")
        let invite = PairingInvite(inviter: inviter)
        let identity = try UnlockedVault.create(password: "other password", kdf: TemporaryVaultFolder.kdf).identity
        try sync.join(scannedText: invite.encoded)

        // The user gives up right before the other device sends its vault.
        _ = try? await Pairing.host(invite, identity: identity, over: network.connect(inviter, for: .joinPairing),
                                    claim: { @MainActor in sync.cancelPairing(); return true })
        try await Task.sleep(for: .milliseconds(100))

        #expect(sync.pairingStatus == .idle)
        #expect(sync.pairedDevices.isEmpty)
        #expect(network.isRunning == syncIsOn)
        #expect(!folder.store.exists)
    }

    @Test func aJoinInterruptedAtItsLastMessageKeepsSyncOff() async throws {
        let sync = coordinator()
        let inviter = DeviceInfo(id: UUID(), name: "Other Mac")
        let invite = PairingInvite(inviter: inviter)
        let identity = try UnlockedVault.create(password: "other password", kdf: TemporaryVaultFolder.kdf).identity
        try sync.join(scannedText: invite.encoded)

        // The app leaves the foreground. The joiner's fourth message tells the other device that it has the vault.
        let other = network.connect(inviter, for: .joinPairing) { if $0 == .sent(4) { await sync.stop() } }
        _ = try await Pairing.host(invite, identity: identity, over: other)
        await settle { sync.pairingStatus != .joining(inviterName: "Other Mac") }

        #expect(!sync.isEnabled)
        #expect(!network.isRunning)
        #expect(sync.pairedDevices.isEmpty)
        #expect(!folder.store.exists)
    }

    @Test func aCodeWithdrawnAtTheLastMessageKeepsTheDeviceButShowsNoResult() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let sync = coordinator(session)
        sync.isEnabled = true
        try sync.beginHosting()
        guard case .hosting(let invite) = sync.pairingStatus else { Issue.record("no code"); return }
        let joiner = DeviceInfo(id: UUID(), name: "Other Mac")

        let other = network.connect(joiner, for: .hostPairing) { if $0 == .received(4) { await sync.cancelPairing() } }
        _ = try await Pairing.join(invite, as: joiner, currentVaultID: nil, over: other)
        await settle { !sync.pairedDevices.isEmpty }

        #expect(sync.pairedDevices.map(\.id) == [joiner.id])
        #expect(sync.pairingStatus == .idle)
    }

    @Test func anAttemptTheUserGaveUpDoesNotEndTheNextOne() async throws {
        let sync = coordinator()
        sync.isEnabled = true
        let first = DeviceInfo(id: UUID(), name: "First Mac"), second = DeviceInfo(id: UUID(), name: "Second Mac")
        try sync.join(scannedText: PairingInvite(inviter: first).encoded)
        let toFirst = network.connect(first, for: .joinPairing)
        _ = try await toFirst.receive()

        sync.cancelPairing()
        try sync.join(scannedText: PairingInvite(inviter: second).encoded)
        toFirst.close()
        try await Task.sleep(for: .milliseconds(100))

        #expect(sync.pairingStatus == .joining(inviterName: "Second Mac"))
    }

    @Test func waitingForADeviceEndsWhenItsCodeExpires() async throws {
        let sync = coordinator()
        // Codes last 5 minutes; this one has a moment left.
        let invite = PairingInvite(inviter: DeviceInfo(id: UUID(), name: "Other Mac"), now: Date(timeIntervalSinceNow: -299.7))
        try sync.join(scannedText: invite.encoded)
        #expect(network.isRunning)

        await settle { !network.isRunning }

        #expect(!network.isRunning)
        #expect(sync.pairingStatus == .failed("The pairing code expired. Show a new one."))
    }

    @Test func aLateConnectionToAnAbandonedDeviceDoesNotEndTheNextAttempt() async throws {
        let sync = coordinator()
        sync.isEnabled = true
        let first = DeviceInfo(id: UUID(), name: "First Mac"), second = DeviceInfo(id: UUID(), name: "Second Mac")
        try sync.join(scannedText: PairingInvite(inviter: first).encoded)
        sync.cancelPairing()
        try sync.join(scannedText: PairingInvite(inviter: second).encoded)

        network.connect(first, for: .joinPairing).close()
        try await Task.sleep(for: .milliseconds(100))

        #expect(sync.pairingStatus == .joining(inviterName: "Second Mac"))
    }

    @Test func aCodeWithAnAbsurdExpiryIsHarmless() async throws {
        let sync = coordinator()
        var invite = PairingInvite(inviter: DeviceInfo(id: UUID(), name: "Other Mac"))
        invite.expires = Date(timeIntervalSince1970: 1e300)

        try sync.join(scannedText: invite.encoded)
        try await Task.sleep(for: .milliseconds(100))

        #expect(sync.pairingStatus == .joining(inviterName: "Other Mac"))
    }

    /// The old version can only say that it was refused, so this device has to say what to do. Its code stays valid.
    @Test func anOlderVersionThatTriesTheCodeIsReported() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let sync = coordinator(session)
        sync.isEnabled = true
        try sync.beginHosting()
        guard case .hosting(let invite) = sync.pairingStatus else { Issue.record("no code"); return }
        #expect(!sync.hasMetOtherVersion)

        let old = network.connect(DeviceInfo(id: UUID(), name: "Old Mac"), for: .hostPairing)
        let hello = #"{"version":1,"device":"\#(UUID().uuidString)","ephemeral":"\#(Data(count: 32).base64EncodedString())"}"#
        try await old.send(Data(hello.utf8))
        await settle { sync.hasMetOtherVersion }
        #expect(sync.hasMetOtherVersion && sync.pairingStatus == .hosting(invite))

        let peer = DeviceInfo(id: UUID(), name: "Other Mac")
        _ = try await Pairing.join(invite, as: peer, currentVaultID: nil, over: network.connect(peer, for: .hostPairing))
        await settle { sync.pairingStatus == .paired(deviceName: "Other Mac") }
        #expect(sync.pairingStatus == .paired(deviceName: "Other Mac"))
    }

    @Test func turningSyncOffAndOnDuringASyncLosesNothing() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let sync = coordinator(session)
        sync.isEnabled = true
        try sync.beginHosting()
        guard case .hosting(let invite) = sync.pairingStatus else { Issue.record("no code"); return }
        let hasReceived = { @MainActor in session.vault?.credentials.contains { $0.title.value == "From peer" } ?? false }

        // The user turns sync off once the login from the other device is merged. That device's acknowledgement
        // never arrives.
        let peer = DeviceInfo(id: UUID(), name: "Other Mac")
        let first = network.connect(peer, for: .hostPairing) { _ in
            await MainActor.run { if hasReceived() { sync.isEnabled = false } }
        }
        let pairing = try await Pairing.join(invite, as: peer, currentVaultID: nil, over: first)
        let peerVault = UnlockedVault.join(pairing.identity)
        peerVault.add(CredentialDraft(title: "From peer", username: "bob", password: "secret"))
        let breaking = BreakingChannel(base: first) { peerVault.credentials.contains { $0.title.value == "Example" } }
        await #expect(throws: SyncError.channelClosed) {
            try await runPeer(peer, peerVault, pairedWith: pairing.device, over: breaking)
        }
        await settle { !sync.isEnabled }
        #expect(!sync.isEnabled)

        sync.isEnabled = true
        try await runPeer(peer, peerVault, pairedWith: pairing.device, over: connectForSync(peer))
        await settle { sync.peers[peer.id]?.lastSync != nil }
        #expect(sync.peers[peer.id]?.lastSync != nil)
        session.lock()
        try await session.unlock(password: TemporaryVaultFolder.password)

        #expect(session.vault?.credentials.map(\.title.value) == ["Example", "From peer"])
    }

    @Test func aVaultLockedAndUnlockedDuringASyncStillGetsWhatThePeerSent() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let sync = coordinator(session)
        sync.isEnabled = true
        try sync.beginHosting()
        guard case .hosting(let invite) = sync.pairingStatus else { Issue.record("no code"); return }

        // Once paired, every message finds the vault unlocked as a new object. The coordinator is not told of the
        // locks, as when a sync ends before it hears of them.
        let peer = DeviceInfo(id: UUID(), name: "Other Mac")
        let first = network.connect(peer, for: .hostPairing) { _ in
            guard await !sync.pairedDevices.isEmpty else { return }
            await session.lock()
            try? await session.unlock(password: TemporaryVaultFolder.password)
        }
        let pairing = try await Pairing.join(invite, as: peer, currentVaultID: nil, over: first)
        let peerVault = UnlockedVault.join(pairing.identity)
        peerVault.add(CredentialDraft(title: "From peer", username: "bob", password: "secret"))
        await #expect(throws: SyncError.channelClosed, "what did not reach the disk must not be acknowledged") {
            try await runPeer(peer, peerVault, pairedWith: pairing.device, over: first)
        }

        try await runPeer(peer, peerVault, pairedWith: pairing.device, over: connectForSync(peer))
        session.lock()
        try await session.unlock(password: TemporaryVaultFolder.password)

        #expect(session.vault?.credentials.map(\.title.value) == ["Example", "From peer"])
    }

    /// Ending the connection would only make the other device reconnect and send the same logins again and again.
    @Test func aDeviceThatCannotSaveStaysConnectedAndSyncsOnceItCan() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let sync = coordinator(session)
        sync.isEnabled = true
        try sync.beginHosting()
        guard case .hosting(let invite) = sync.pairingStatus else { Issue.record("no code"); return }
        let peer = DeviceInfo(id: UUID(), name: "Other Mac")
        let first = network.connect(peer, for: .hostPairing)
        let pairing = try await Pairing.join(invite, as: peer, currentVaultID: nil, over: first)
        let peerVault = UnlockedVault.join(pairing.identity)
        peerVault.add(CredentialDraft(title: "From peer", username: "bob", password: "secret"))

        try folder.setWritable(false)
        await #expect(throws: SyncError.channelClosed) {
            try await runPeer(peer, peerVault, pairedWith: pairing.device, over: first)
        }

        var hasEnded = false
        let again = connectForSync(peer)
        let waiting = Task {
            defer { hasEnded = true }
            try await runPeer(peer, peerVault, pairedWith: pairing.device, over: again)
        }
        await settle { sync.peers[peer.id]?.lastError != nil && sync.peers[peer.id]?.isConnected == true }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!hasEnded)
        #expect(sync.peers[peer.id]?.lastError != nil)

        try folder.setWritable(true)
        try session.save()
        sync.vaultDidChange()
        try await waiting.value

        await settle { sync.peers[peer.id]?.lastSync != nil }
        #expect(sync.peers[peer.id]?.lastError == nil)
        session.lock()
        try await session.unlock(password: TemporaryVaultFolder.password)
        #expect(session.vault?.credentials.map(\.title.value) == ["Example", "From peer"])
    }

    /// Also when the file is one the user starts from after nothing is left of the vault here.
    @Test(arguments: [false, true])
    func afterABackupReplacedTheVaultAPeerStillReceivesAndKeepsLaterChanges(fromACopy: Bool) async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let sync = coordinator(session)
        sync.isEnabled = true
        try sync.beginHosting()
        guard case .hosting(let invite) = sync.pairingStatus else { Issue.record("no code"); return }
        let peer = DeviceInfo(id: UUID(), name: "Other Mac")
        let first = network.connect(peer, for: .hostPairing)
        let pairing = try await Pairing.join(invite, as: peer, currentVaultID: nil, over: first)
        let peerVault = UnlockedVault.join(pairing.identity)
        var peerState = SyncState()
        peerState.add(pairing.device)
        /// One sync of a device that, unlike `runPeer`, asks only for what is new to it.
        func syncPeer(over channel: MemoryChannel) async throws {
            let before = sync.peers[peer.id]?.lastSync
            let secure = peer.id.uuidString < pairing.device.id.uuidString
                ? try await SecureSession.initiate(over: channel, as: peer.id, to: pairing.device)
                : try await SecureSession.accept(over: channel, as: peer.id,
                                                 pairedDevices: [pairing.device.id: pairing.device])
            peerState.record(try await SyncEngine.sync(peerVault, over: secure, state: peerState) {})
            await settle { sync.peers[peer.id]?.lastSync != before }
        }

        try await syncPeer(over: first)
        _ = try folder.store.makeBackup(of: try #require(session.vault))
        let copy = FileManager.default.temporaryDirectory.appending(path: "copy-\(UUID().uuidString).vaultkeep")
        defer { try? FileManager.default.removeItem(at: copy) }
        try session.saveEncryptedCopy(to: copy)
        // Both devices move on, and each learns how far the other got.
        for i in 0..<5 { try session.add(CredentialDraft(title: "Later \(i)")) }
        peerVault.add(CredentialDraft(title: "From peer"))
        try await syncPeer(over: connectForSync(peer))
        #expect(session.vault?.credentials.count == 7)

        session.lock()
        if fromACopy {
            try FileManager.default.removeItem(at: folder.store.directory)
            try session.reloadFromDisk()
            try await session.openFile(copy, password: TemporaryVaultFolder.password)
            try session.startFromOpenedFile()
        } else {
            try await session.openBackupToRecover(folder.store.datedBackups().first,
                                                  password: TemporaryVaultFolder.password)
            try session.replaceVaultWithOpenedBackup()
        }
        let example = try #require(session.vault?.credentials.first { $0.title.value == "Example" })
        var draft = CredentialDraft(example)
        draft.username = "after the restore"
        try session.update(example.id, to: draft)
        // Enough changes to pass the number the peer was told, had the old numbering gone on.
        for i in 0..<8 { try session.add(CredentialDraft(title: "New \(i)")) }
        try await syncPeer(over: connectForSync(peer))

        #expect(peerVault[example.id]?.username.value == "after the restore")
        #expect(peerVault.credentials.count == 15)
        #expect(session.vault?.credentials.contains { $0.title.value == "From peer" } == true)
        #expect(session.vault?.credentials.count == 15)
    }

    /// Otherwise the marker it stores says that this device has logins the backup does not have.
    @Test func aSyncThatEndsAfterABackupReplacedTheVaultDoesNotCountForIt() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        _ = try folder.store.makeBackup(of: try #require(session.vault))
        let backup = try #require(try folder.store.datedBackups().first)
        let sync = coordinator(session)
        sync.isEnabled = true
        try sync.beginHosting()
        guard case .hosting(let invite) = sync.pairingStatus else { Issue.record("no code"); return }
        let peer = DeviceInfo(id: UUID(), name: "Other Mac")
        // The first message that arrives after the peer's login was saved is the last one of the sync.
        let restoreOnceSaved = { @MainActor @Sendable in
            guard session.vault?.credentials.contains(where: { $0.title.value == "From peer" }) == true else { return }
            session.lock()
            try? await session.openBackupToRecover(backup, password: TemporaryVaultFolder.password)
            try? session.replaceVaultWithOpenedBackup()
        }
        let first = network.connect(peer, for: .hostPairing) { step in
            if case .received = step { await restoreOnceSaved() }
        }
        let pairing = try await Pairing.join(invite, as: peer, currentVaultID: nil, over: first)
        let peerVault = UnlockedVault.join(pairing.identity)
        peerVault.add(CredentialDraft(title: "From peer", username: "bob", password: "secret"))
        try await runPeer(peer, peerVault, pairedWith: pairing.device, over: first)
        await settle { session.vault?.credentials.map(\.title.value) == ["Example"] }
        #expect(session.vault?.credentials.map(\.title.value) == ["Example"])

        try await runPeer(peer, peerVault, pairedWith: pairing.device, over: connectForSync(peer))

        #expect(session.vault?.credentials.map(\.title.value) == ["Example", "From peer"])
    }

    /// The coordinator works out by itself which side starts the session, so the value here does not matter.
    private func connectForSync(_ peer: DeviceInfo) -> MemoryChannel {
        network.connect(peer, for: .sync(initiates: true))
    }

    /// One sync on the other device, which keeps nothing on disk and asks for everything each time.
    private func runPeer(_ peer: DeviceInfo, _ vault: UnlockedVault, pairedWith device: PairedDevice,
                         over channel: any SyncChannel) async throws {
        let secure = peer.id.uuidString < device.id.uuidString
            ? try await SecureSession.initiate(over: channel, as: peer.id, to: device)
            : try await SecureSession.accept(over: channel, as: peer.id, pairedDevices: [device.id: device])
        var state = SyncState()
        state.add(device)
        _ = try await SyncEngine.sync(vault, over: secure, state: state) {}
    }

    /// Lets the coordinator's own tasks run until `condition` holds, for at most 1000 turns. Not a deadline:
    /// on a busy machine it can pass before the main actor has given them a turn.
    private func settle(until condition: () -> Bool) async {
        for _ in 0..<1000 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }
}
