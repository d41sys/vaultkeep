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
    let events: AsyncStream<MultipeerTransport.Event>
    private let continuation: AsyncStream<MultipeerTransport.Event>.Continuation
    private let running = Mutex(false)
    private let channels = Mutex<[MemoryChannel]>([])
    private let rounds = Mutex(0)

    init() { (events, continuation) = AsyncStream.makeStream() }

    var isRunning: Bool { running.withLock { $0 } }
    /// How often the coordinator had the discovered devices invited.
    var invitationRounds: Int { rounds.withLock { $0 } }

    func report(_ event: MultipeerTransport.Event) { continuation.yield(event) }

    /// Connects the coordinator under test to `device`, which holds the other end of the returned channel.
    /// `onStep` runs after each message the coordinator sends or receives, before it goes on.
    func connect(_ device: DeviceInfo, for purpose: MultipeerTransport.Purpose,
                 onStep: @escaping @Sendable (MemoryChannel.Step) async -> Void = { _ in }) -> MemoryChannel {
        let (near, far) = MemoryChannel.pair(onStep: onStep)
        channels.withLock { $0.append(near) }
        continuation.yield(.connected(.init(peerDeviceID: device.id, purpose: purpose, channel: near)))
        return far
    }

    func start() { running.withLock { $0 = true } }
    func stop() {
        running.withLock { $0 = false }
        for channel in channels.withLock({ $0 }) { channel.close() }
    }
    func setPairedDevices(_ ids: Set<UUID>) {}
    func setPairingMode(_ mode: MultipeerTransport.PairingMode) {}
    func connectDiscoveredPeers() { rounds.withLock { $0 += 1 } }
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

/// The waits between attempts, each held until `end()` or until it is cancelled.
@MainActor
private final class HeldWaits {
    private(set) var asked = 0
    private var waiting: [Int: CheckedContinuation<Void, any Error>] = [:]
    var held: Int { waiting.count }

    func next() async throws {
        asked += 1
        let number = asked
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiting[number] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in self.waiting.removeValue(forKey: number)?.resume(throwing: CancellationError()) }
        }
    }

    func end() {
        for continuation in waiting.values { continuation.resume() }
        waiting = [:]
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct SyncSwitchTests {
    let folder = TemporaryVaultFolder()
    private let settings = TemporaryDefaults()
    private let network = FakeNetwork()

    private func coordinator(_ session: VaultSession? = nil) -> SyncCoordinator {
        SyncCoordinator(session: session ?? folder.session(), device: DeviceInfo(id: UUID(), name: "Test Mac"),
                        keychainAccessGroup: nil, defaults: settings, transport: network)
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

    /// An inviter can repeat the id of the vault that this device names to it: only the key shows that it has the vault.
    @Test func aDeviceWithAVaultPairsOnlyWithTheSameVaultKey() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let own = try #require(session.vault).identity
        var changed = own
        changed.vaultKey = Data(repeating: 1, count: 32)
        let other = changed
        let sync = coordinator(session)
        let inviter = DeviceInfo(id: UUID(), name: "Other Mac")

        let first = PairingInvite(inviter: inviter)
        try sync.join(scannedText: first.encoded)
        await #expect(throws: SyncError.rejectedByPeer(.vaultMismatch)) {
            try await Pairing.host(first, identity: other, over: network.connect(inviter, for: .joinPairing))
        }
        await settle { sync.pairingStatus == .failed("This device already holds a different vault.") }
        #expect(sync.pairedDevices.isEmpty)
        #expect(!sync.isEnabled)

        let second = PairingInvite(inviter: inviter)
        try sync.join(scannedText: second.encoded)
        _ = try await Pairing.host(second, identity: own, over: network.connect(inviter, for: .joinPairing))
        await settle { sync.pairingStatus == .paired(deviceName: "Other Mac") }
        #expect(sync.pairedDevices.map(\.id) == [inviter.id])
    }

    @Test func aLockedVaultIsNotPairedWith() async throws {
        try folder.saveExampleVault()
        let sync = coordinator()
        let inviter = DeviceInfo(id: UUID(), name: "Other Mac")

        try sync.join(scannedText: PairingInvite(inviter: inviter).encoded)
        _ = network.connect(inviter, for: .joinPairing)
        await settle { sync.pairingStatus == .failed("Unlock the vault first.") }

        #expect(sync.pairedDevices.isEmpty)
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
        _ = try await Pairing.join(invite, as: joiner, current: nil, over: other)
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
        let invite = PairingInvite(inviter: DeviceInfo(id: UUID(), name: "Other Mac"), now: Date(timeIntervalSinceNow: -298))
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
        _ = try await Pairing.join(invite, as: peer, current: nil, over: network.connect(peer, for: .hostPairing))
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
        let pairing = try await Pairing.join(invite, as: peer, current: nil, over: first)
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
        let pairing = try await Pairing.join(invite, as: peer, current: nil, over: first)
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
        let pairing = try await Pairing.join(invite, as: peer, current: nil, over: first)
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
        let pairing = try await Pairing.join(invite, as: peer, current: nil, over: first)
        let peerVault = UnlockedVault.join(pairing.identity)
        var peerState = SyncState()
        peerState.add(pairing.device)
        func syncPeer(over channel: MemoryChannel) async throws {
            peerState = try await self.syncPeer(peer, peerVault, peerState, with: pairing.device, and: sync, over: channel)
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
        let pairing = try await Pairing.join(invite, as: peer, current: nil, over: first)
        let peerVault = UnlockedVault.join(pairing.identity)
        peerVault.add(CredentialDraft(title: "From peer", username: "bob", password: "secret"))
        try await runPeer(peer, peerVault, pairedWith: pairing.device, over: first)
        await settle { session.vault?.credentials.map(\.title.value) == ["Example"] }
        #expect(session.vault?.credentials.map(\.title.value) == ["Example"])

        try await runPeer(peer, peerVault, pairedWith: pairing.device, over: connectForSync(peer))

        #expect(session.vault?.credentials.map(\.title.value) == ["Example", "From peer"])
    }

    // MARK: Devices that share an id

    @Test func anIdMovesToNoOtherHardware() {
        let first = DeviceInfo.id(in: settings, hardware: "first Mac")
        #expect(DeviceInfo.id(in: settings, hardware: "first Mac") == first)
        #expect(DeviceInfo.id(in: settings, hardware: nil) == first, "nothing says that it is another device")

        // The settings are on another Mac now.
        let second = DeviceInfo.id(in: settings, hardware: "second Mac")

        #expect(second != first)
        #expect(DeviceInfo.id(in: settings, hardware: "second Mac") == second)
    }

    @Test func anIdFromBeforeTheHardwareWasNotedStays() {
        let id = UUID()
        DeviceInfo.store(id, in: settings)

        #expect(DeviceInfo.id(in: settings, hardware: "this Mac") == id)
        #expect(DeviceInfo.id(in: settings, hardware: "another Mac") != id)
    }

    @Test func aCodeFromADeviceWithTheSameIdPairsNothingAndHasTheNextLaunchMakeANewId() throws {
        let id = DeviceInfo.id(in: settings, hardware: "this Mac")
        let sync = SyncCoordinator(session: folder.session(), device: DeviceInfo(id: id, name: "Test Mac"),
                                   keychainAccessGroup: nil, defaults: settings, transport: network,
                                   storeDeviceID: { [settings] in DeviceInfo.store($0, in: settings) })

        try sync.join(scannedText: PairingInvite(inviter: DeviceInfo(id: id, name: "Other Mac")).encoded)

        guard case .failed = sync.pairingStatus else { Issue.record("no message"); return }
        #expect(sync.pairedDevices.isEmpty)
        #expect(!network.isRunning)
        #expect(DeviceInfo.id(in: settings, hardware: "this Mac") != id)
    }

    /// As an older version does, which does not compare the ids itself.
    @Test func aDeviceWithTheSameIdThatEntersTheCodeIsRefusedWithAMessage() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let sync = coordinator(session)
        sync.isEnabled = true
        try sync.beginHosting()
        guard case .hosting(let invite) = sync.pairingStatus else { Issue.record("no code"); return }
        let twin = DeviceInfo(id: sync.device.id, name: "Other Mac")

        await #expect(throws: SyncError.rejectedByPeer(.unexpectedDevice)) {
            try await Pairing.join(invite, as: twin, current: nil, over: network.connect(twin, for: .hostPairing))
        }
        await settle { sync.pairingStatus != .hosting(invite) }

        guard case .failed = sync.pairingStatus else { Issue.record("no message"); return }
        #expect(sync.pairedDevices.isEmpty)
    }

    // MARK: Joining again

    /// What the other devices know of this one, and it of them, is from the vault that it lost.
    @Test func afterJoiningAgainThroughOneDeviceAnotherStillSyncsEverything() async throws {
        let session = folder.session()
        let sync = coordinator(session)
        let first = DeviceInfo(id: UUID(), name: "First Mac"), second = DeviceInfo(id: UUID(), name: "Second Mac")
        let firstVault = try UnlockedVault.create(password: TemporaryVaultFolder.password, kdf: TemporaryVaultFolder.kdf)
        let secondVault = UnlockedVault.join(firstVault.identity)
        firstVault.add(CredentialDraft(title: "Only on the first"))

        let (paired, toFirst) = try await joinVault(of: first, firstVault, with: sync)
        var firstState = SyncState()
        firstState.add(paired)
        firstState = try await syncPeer(first, firstVault, firstState, with: paired, and: sync, over: toFirst)
        for i in 0..<3 { try session.add(CredentialDraft(title: "Before \(i)")) }
        firstState = try await syncPeer(first, firstVault, firstState, with: paired, and: sync, over: connectForSync(first))
        #expect(firstVault.credentials.count == 4)

        session.lock()
        try FileManager.default.removeItem(at: folder.store.directory)
        try session.reloadFromDisk()
        for i in 0..<10 { secondVault.add(CredentialDraft(title: "Second \(i)")) }
        let (pairedAgain, toSecond) = try await joinVault(of: second, secondVault, with: sync)
        var secondState = SyncState()
        secondState.add(pairedAgain)
        _ = try await syncPeer(second, secondVault, secondState, with: pairedAgain, and: sync, over: toSecond)
        #expect(session.vault?.credentials.count == 10)

        _ = try await syncPeer(first, firstVault, firstState, with: paired, and: sync, over: connectForSync(first))

        #expect(session.vault?.credentials.count == 14)
        #expect(firstVault.credentials.count == 14)
    }

    // MARK: Connections that fail or stay silent

    @Test func aDeviceThatDeclinedAnInvitationIsInvitedAgain() async throws {
        let sync = coordinator()
        sync.reconnectDelay = .zero
        let inviter = DeviceInfo(id: UUID(), name: "Other Mac")
        try sync.join(scannedText: PairingInvite(inviter: inviter).encoded)
        let before = network.invitationRounds

        network.report(.invitationFailed(inviter.id))
        await settle { network.invitationRounds > before }

        #expect(network.invitationRounds == before + 1)
    }

    @Test func aDeviceThatDeclinesAgainAndAgainIsNotInvitedMoreOften() async throws {
        let sync = coordinator()
        let waits = HeldWaits()
        sync.wait = { _ in try await waits.next() }
        let inviter = DeviceInfo(id: UUID(), name: "Other Mac")
        try sync.join(scannedText: PairingInvite(inviter: inviter).encoded)
        let before = network.invitationRounds

        for _ in 1...4 { network.report(.invitationFailed(inviter.id)) }
        await settle { waits.asked == 4 && waits.held == 1 }
        #expect(waits.asked == 4 && waits.held == 1)
        waits.end()
        await settle { network.invitationRounds > before }

        #expect(network.invitationRounds == before + 1)
    }

    @Test func aSilentConnectionNeitherEndsAWorkingOneNorStaysOpen() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let sync = coordinator(session)
        sync.isEnabled = true
        try sync.beginHosting()
        guard case .hosting(let invite) = sync.pairingStatus else { Issue.record("no code"); return }
        let peer = DeviceInfo(id: UUID(), name: "Other Mac")
        let channel = network.connect(peer, for: .hostPairing)
        let pairing = try await Pairing.join(invite, as: peer, current: nil, over: channel)
        let peerVault = UnlockedVault.join(pairing.identity)
        let secure = try await secureSession(peer, with: pairing.device, over: channel)
        var state = SyncState()
        state.add(pairing.device)
        state.record(try await SyncEngine.sync(peerVault, over: secure, state: state) {})

        // Anyone can say that they are the peer.
        sync.handshakeLimit = .milliseconds(1)
        let silent = connectForSync(peer)
        await #expect(throws: SyncError.channelClosed) { while true { _ = try await silent.receive() } }

        peerVault.add(CredentialDraft(title: "From peer"))
        sync.vaultDidChange()
        _ = try await SyncEngine.sync(peerVault, over: secure, state: state) {}
        #expect(session.vault?.credentials.map(\.title.value) == ["Example", "From peer"])
    }

    @Test func aConnectionThatProvesWhoItIsReplacesTheOneBefore() async throws {
        let sync = coordinator()
        let peer = DeviceInfo(id: UUID(), name: "Other Mac")
        let vault = try UnlockedVault.create(password: "other password", kdf: TemporaryVaultFolder.kdf)
        let (paired, old) = try await joinVault(of: peer, vault, with: sync)
        _ = try await secureSession(peer, with: paired, over: old)
        await settle { sync.peers[peer.id]?.isConnected == true }

        _ = try await secureSession(peer, with: paired, over: connectForSync(peer))

        await #expect(throws: SyncError.channelClosed) { while true { _ = try await old.receive() } }
    }

    @Test func aSilentDeviceDoesNotEndTheAttemptToJoin() async throws {
        let sync = coordinator()
        let inviter = DeviceInfo(id: UUID(), name: "Other Mac")
        let invite = PairingInvite(inviter: inviter)
        let identity = try UnlockedVault.create(password: "other password", kdf: TemporaryVaultFolder.kdf).identity
        try sync.join(scannedText: invite.encoded)

        let limit = sync.handshakeLimit
        sync.handshakeLimit = .milliseconds(1)
        let silent = network.connect(inviter, for: .joinPairing)
        await #expect(throws: SyncError.channelClosed) { while true { _ = try await silent.receive() } }
        #expect(sync.pairingStatus == .joining(inviterName: "Other Mac"))

        sync.handshakeLimit = limit
        _ = try await Pairing.host(invite, identity: identity, over: network.connect(inviter, for: .joinPairing))
        await settle { sync.pairingStatus == .paired(deviceName: "Other Mac") }
        #expect(sync.pairingStatus == .paired(deviceName: "Other Mac"))
    }

    @Test func aDeviceThatMayNotUseTheLocalNetworkSaysSoUntilItTriesAgain() async {
        let sync = coordinator()
        sync.isEnabled = true

        network.report(.searchFailed)
        await settle { sync.cannotSearch }
        #expect(sync.cannotSearch)

        sync.start()
        #expect(!sync.cannotSearch)
    }

    @Test func joiningWithoutTheLocalNetworkFailsAtOnce() async throws {
        let sync = coordinator()
        try sync.join(scannedText: PairingInvite(inviter: DeviceInfo(id: UUID(), name: "Other Mac")).encoded)

        network.report(.searchFailed)
        await settle { sync.pairingStatus == .failed(SyncCoordinator.searchFailed) }

        #expect(sync.pairingStatus == .failed(SyncCoordinator.searchFailed))
    }

    // MARK: The other device

    /// Shows a code on `peer`, which the coordinator joins. Returns this device as `peer` knows it, and the connection,
    /// on which the sync follows.
    private func joinVault(of peer: DeviceInfo, _ vault: UnlockedVault,
                           with sync: SyncCoordinator) async throws -> (PairedDevice, MemoryChannel) {
        let invite = PairingInvite(inviter: peer)
        try sync.join(scannedText: invite.encoded)
        let channel = network.connect(peer, for: .joinPairing)
        let paired = try await Pairing.host(invite, identity: vault.identity, over: channel)
        await settle { sync.pairingStatus == .paired(deviceName: peer.name) }
        return (paired, channel)
    }

    /// One sync of a device that, unlike `runPeer`, asks only for what is new to it. Returns what it knows afterwards.
    private func syncPeer(_ peer: DeviceInfo, _ vault: UnlockedVault, _ state: SyncState, with device: PairedDevice,
                          and sync: SyncCoordinator, over channel: MemoryChannel) async throws -> SyncState {
        let before = sync.peers[peer.id]?.lastSync
        let secure = try await secureSession(peer, with: device, over: channel)
        var state = state
        state.record(try await SyncEngine.sync(vault, over: secure, state: state) {})
        await settle { sync.peers[peer.id]?.lastSync != before }
        return state
    }

    private func secureSession(_ peer: DeviceInfo, with device: PairedDevice,
                               over channel: any SyncChannel) async throws -> SecureSession {
        peer.id.uuidString < device.id.uuidString
            ? try await SecureSession.initiate(over: channel, as: peer.id, to: device)
            : try await SecureSession.accept(over: channel, as: peer.id, pairedDevices: [device.id: device])
    }

    /// The coordinator works out by itself which side starts the session, so the value here does not matter.
    private func connectForSync(_ peer: DeviceInfo) -> MemoryChannel {
        network.connect(peer, for: .sync(initiates: true))
    }

    /// One sync on the other device, which keeps nothing on disk and asks for everything each time.
    private func runPeer(_ peer: DeviceInfo, _ vault: UnlockedVault, pairedWith device: PairedDevice,
                         over channel: any SyncChannel) async throws {
        let secure = try await secureSession(peer, with: device, over: channel)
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
