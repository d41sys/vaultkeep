import CryptoKit
#if canImport(Darwin)
import Darwin
#endif
import Foundation
import VaultCore

/// An authenticated, encrypted channel to one peer, established by a PSK-authenticated X25519 handshake.
///
/// Frame layout: `length (UInt32 BE, bytes after this field) | counter (UInt64 BE) | ChaChaPoly ciphertext | tag`.
/// The header is the AEAD's associated data and the counter is the nonce, so each direction must deliver
/// counters 0, 1, 2, ... exactly; a replayed, dropped, reordered or modified frame fails the session for good.
/// Each direction has its own key, so counters never collide across directions.
///
/// `send` calls must not overlap each other, nor `receive` calls each other; one send and one receive may overlap.
public actor SecureSession: SyncChannel {
    /// Largest frame accepted on the wire, header and tag included.
    public static let maxFrameSize = 1 << 20
    static let headerSize = 12
    static let tagSize = 16
    /// Largest plaintext that fits in one frame.
    public static let maxPayloadSize = maxFrameSize - headerSize - tagSize

    public nonisolated let localDeviceID: UUID
    public nonisolated let peerDeviceID: UUID
    private let channel: any SyncChannel
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private var sendCounter: UInt64 = 0
    private var receiveCounter: UInt64 = 0
    private var failed = false

    init(channel: any SyncChannel, local: UUID, peer: UUID, sendKey: SymmetricKey, receiveKey: SymmetricKey,
         sendCounter: UInt64 = 0, receiveCounter: UInt64 = 0) {
        self.channel = channel; localDeviceID = local; peerDeviceID = peer
        self.sendKey = sendKey; self.receiveKey = receiveKey
        self.sendCounter = sendCounter; self.receiveCounter = receiveCounter
    }

    public func send(_ payload: Data) async throws {
        guard !failed else { throw SyncError.authenticationFailed }
        guard payload.count <= Self.maxPayloadSize else { throw SyncError.frameTooLarge }
        guard sendCounter < UInt64.max else {
            failed = true
            throw SyncError.authenticationFailed
        }
        let counter = sendCounter
        sendCounter += 1
        do {
            var frame = Data(capacity: Self.headerSize + payload.count + Self.tagSize)
            frame.appendBigEndian(UInt32(8 + payload.count + Self.tagSize))
            frame.appendBigEndian(counter)
            let box = try ChaChaPoly.seal(payload, using: sendKey, nonce: Self.nonce(counter), authenticating: frame)
            frame.append(box.ciphertext)
            frame.append(box.tag)
            try await channel.send(frame)
        } catch {
            failed = true
            throw error
        }
    }

    public func receive() async throws -> Data {
        guard !failed else { throw SyncError.authenticationFailed }
        guard receiveCounter < UInt64.max else {
            failed = true
            throw SyncError.authenticationFailed
        }
        do {
            let frame = try await channel.receive()
            let payload = try open(frame)
            receiveCounter += 1
            return payload
        } catch {
            failed = true
            throw error
        }
    }

    private func open(_ frame: Data) throws -> Data {
        guard frame.count <= Self.maxFrameSize else { throw SyncError.frameTooLarge }
        guard frame.count >= Self.headerSize + Self.tagSize,
              Int(frame.readBigEndian(UInt32.self, at: 0)) == frame.count - 4 else { throw SyncError.malformedMessage }
        let counter = frame.readBigEndian(UInt64.self, at: 4)
        guard counter == receiveCounter else { throw SyncError.outOfOrderFrame }
        let start = frame.startIndex
        let header = frame[start ..< start + Self.headerSize]
        let ciphertext = frame[start + Self.headerSize ..< frame.endIndex - Self.tagSize]
        let tag = frame[frame.endIndex - Self.tagSize ..< frame.endIndex]
        do {
            let box = try ChaChaPoly.SealedBox(nonce: Self.nonce(counter), ciphertext: ciphertext, tag: tag)
            return try ChaChaPoly.open(box, using: receiveKey, authenticating: header)
        } catch {
            throw SyncError.authenticationFailed
        }
    }

    private static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data(repeating: 0, count: 4)
        bytes.appendBigEndian(counter)
        return try! ChaChaPoly.Nonce(data: bytes)
    }
}

extension SecureSession {
    /// Opens a sync session to a paired device. The other side must call `accept`.
    public static func initiate(over channel: any SyncChannel, as local: UUID, to peer: PairedDevice) async throws -> SecureSession {
        try await Handshake.initiate(over: channel, purpose: .session, local: local, peer: peer.id,
                                     psk: SymmetricKey(data: peer.pairingKey)).session
    }

    /// Answers `initiate` from any device in `pairedDevices`; others are rejected with `unknownDevice`.
    public static func accept(over channel: any SyncChannel, as local: UUID,
                              pairedDevices: [UUID: PairedDevice]) async throws -> SecureSession {
        try await Handshake.respond(over: channel, purpose: .session, local: local) { id throws(SyncError) in
            guard let device = pairedDevices[id] else { throw .unknownDevice(id) }
            let key = SymmetricKey(data: device.pairingKey)
            guard key.bitCount == 256 else { throw .authenticationFailed }
            return key
        }.session
    }
}

/// Ephemeral X25519 on both sides, keys from HKDF-SHA256(salt: PSK, info: transcript hash), then key-confirmation
/// MACs both ways. A side whose check fails tells the peer before throwing, so both fail rather than one hanging.
///
/// Messages: initiator → `Hello`, responder → `Reply` (its MAC), initiator → `Finish` (its MAC).
/// The responder proves the key first, so an initiator never reveals a MAC to a responder that lacks the PSK.
enum Handshake {
    enum Purpose: String {
        case pairing = "vaultkeep.pair.v1"
        case session = "vaultkeep.session.v1"
    }

    static let version = 1
    static let maxMessageSize = 1024

    struct Hello: Codable {
        var version: Int
        var device: UUID
        var ephemeral: Data
    }

    enum Reply: Codable {
        case accept(device: UUID, ephemeral: Data, confirmation: Data)
        case reject(RejectReason)
    }

    enum Finish: Codable {
        case confirm(Data)
        case reject(RejectReason)
    }

    struct Keys {
        var initiatorToResponder: SymmetricKey
        var responderToInitiator: SymmetricKey
        var initiatorConfirm: SymmetricKey
        var responderConfirm: SymmetricKey
        /// Secret bound to this handshake, for deriving long-term keys (the pairing key).
        var exporter: SymmetricKey
        var transcript: Data
    }

    struct Outcome {
        var session: SecureSession
        var exporter: SymmetricKey
    }

    static func initiate(over channel: any SyncChannel, purpose: Purpose, local: UUID, peer: UUID,
                         psk: SymmetricKey) async throws -> Outcome {
        guard local != peer else { throw SyncError.unexpectedDevice(peer) }
        guard psk.bitCount == 256 else { throw SyncError.authenticationFailed }
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        try await channel.send(encode(Hello(version: version, device: local, ephemeral: ephemeral.publicKey.rawRepresentation)))
        let reply = try decode(Reply.self, from: await channel.receive())
        guard case let .accept(device, remoteEphemeral, confirmation) = reply else {
            if case let .reject(reason) = reply { throw SyncError.rejectedByPeer(reason) }
            throw SyncError.malformedMessage
        }
        guard device == peer else {
            await sendBestEffort(Finish.reject(.unexpectedDevice), over: channel)
            throw SyncError.unexpectedDevice(device)
        }
        let keys: Keys
        do {
            keys = try derive(purpose: purpose, psk: psk, own: ephemeral, remote: remoteEphemeral,
                              initiator: local, responder: peer,
                              initiatorEphemeral: ephemeral.publicKey.rawRepresentation, responderEphemeral: remoteEphemeral)
        } catch {
            await sendBestEffort(Finish.reject(.protocolViolation), over: channel)
            throw error
        }
        guard HMAC<SHA256>.isValidAuthenticationCode(confirmation, authenticating: keys.transcript,
                                                     using: keys.responderConfirm) else {
            await sendBestEffort(Finish.reject(.authenticationFailed), over: channel)
            throw SyncError.authenticationFailed
        }
        let mac = Data(HMAC<SHA256>.authenticationCode(for: keys.transcript, using: keys.initiatorConfirm))
        try await channel.send(encode(Finish.confirm(mac)))
        return Outcome(session: SecureSession(channel: channel, local: local, peer: peer,
                                              sendKey: keys.initiatorToResponder, receiveKey: keys.responderToInitiator),
                       exporter: keys.exporter)
    }

    /// `psk` returns the pre-shared key for the initiating device, or throws `unknownDevice`/`inviteExpired`/`authenticationFailed` to reject it.
    static func respond(over channel: any SyncChannel, purpose: Purpose, local: UUID,
                        psk: (UUID) throws(SyncError) -> SymmetricKey) async throws -> Outcome {
        let hello: Hello
        do { hello = try decode(Hello.self, from: await channel.receive()) } catch let error as SyncError {
            await sendBestEffort(Reply.reject(.protocolViolation), over: channel)
            throw error
        }
        guard hello.version == version else {
            await sendBestEffort(Reply.reject(.protocolViolation), over: channel)
            throw SyncError.unsupportedVersion(hello.version)
        }
        guard hello.device != local else {
            await sendBestEffort(Reply.reject(.unexpectedDevice), over: channel)
            throw SyncError.unexpectedDevice(hello.device)
        }
        let key: SymmetricKey
        do { key = try psk(hello.device) } catch {
            let reason: RejectReason = switch error {
            case .inviteExpired: .inviteExpired
            case .authenticationFailed: .authenticationFailed
            default: .unknownDevice
            }
            await sendBestEffort(Reply.reject(reason), over: channel)
            throw error
        }
        guard key.bitCount == 256 else {
            await sendBestEffort(Reply.reject(.authenticationFailed), over: channel)
            throw SyncError.authenticationFailed
        }
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let keys: Keys
        do {
            keys = try derive(purpose: purpose, psk: key, own: ephemeral, remote: hello.ephemeral,
                              initiator: hello.device, responder: local,
                              initiatorEphemeral: hello.ephemeral, responderEphemeral: ephemeral.publicKey.rawRepresentation)
        } catch {
            await sendBestEffort(Reply.reject(.protocolViolation), over: channel)
            throw error
        }
        let mac = Data(HMAC<SHA256>.authenticationCode(for: keys.transcript, using: keys.responderConfirm))
        try await channel.send(encode(Reply.accept(device: local, ephemeral: ephemeral.publicKey.rawRepresentation,
                                                   confirmation: mac)))
        switch try decode(Finish.self, from: await channel.receive()) {
        case let .reject(reason):
            throw SyncError.rejectedByPeer(reason)
        case let .confirm(confirmation):
            guard HMAC<SHA256>.isValidAuthenticationCode(confirmation, authenticating: keys.transcript,
                                                         using: keys.initiatorConfirm) else {
                throw SyncError.authenticationFailed
            }
        }
        return Outcome(session: SecureSession(channel: channel, local: local, peer: hello.device,
                                              sendKey: keys.responderToInitiator, receiveKey: keys.initiatorToResponder),
                       exporter: keys.exporter)
    }

    private static func sendBestEffort(_ value: some Encodable, over channel: any SyncChannel) async {
        if let data = try? encode(value) {
            try? await channel.send(data)
        }
    }

    private static func zeroize(_ bytes: inout [UInt8]) {
        guard !bytes.isEmpty else { return }
        bytes.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress else { return }
            #if canImport(Darwin)
            _ = memset_s(base, buf.count, 0, buf.count)
            #else
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            #endif
        }
    }

    private static func derive(purpose: Purpose, psk: SymmetricKey, own: Curve25519.KeyAgreement.PrivateKey,
                               remote: Data, initiator: UUID, responder: UUID,
                               initiatorEphemeral: Data, responderEphemeral: Data) throws -> Keys {
        let remoteKey: Curve25519.KeyAgreement.PublicKey
        let shared: SharedSecret
        do {
            remoteKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remote)
            shared = try own.sharedSecretFromKeyAgreement(with: remoteKey)
        } catch {
            throw SyncError.malformedMessage
        }
        var hash = SHA256()
        hash.update(data: Data(purpose.rawValue.utf8))
        hash.update(data: [0])
        withUnsafeBytes(of: initiator.uuid) { hash.update(bufferPointer: $0) }
        withUnsafeBytes(of: responder.uuid) { hash.update(bufferPointer: $0) }
        hash.update(data: initiatorEphemeral)
        hash.update(data: responderEphemeral)
        let transcript = Data(hash.finalize())
        var salt = psk.withUnsafeBytes { Array($0) }
        defer { zeroize(&salt) }
        let derived = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                                                     sharedInfo: transcript, outputByteCount: 5 * 32)
        var okm = derived.withUnsafeBytes { Array($0) }
        defer { zeroize(&okm) }
        func key(_ i: Int) -> SymmetricKey { SymmetricKey(data: okm[i * 32 ..< (i + 1) * 32]) }
        return Keys(initiatorToResponder: key(0), responderToInitiator: key(1), initiatorConfirm: key(2),
                    responderConfirm: key(3), exporter: key(4), transcript: transcript)
    }

    static func encode(_ value: some Encodable) throws -> Data { try JSONEncoder().encode(value) }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        guard data.count <= maxMessageSize else { throw SyncError.frameTooLarge }
        do { return try JSONDecoder().decode(type, from: data) } catch { throw SyncError.malformedMessage }
    }
}

extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    func readBigEndian<T: FixedWidthInteger>(_: T.Type, at offset: Int) -> T {
        var value: T = 0
        Swift.withUnsafeMutableBytes(of: &value) { dst in
            _ = copyBytes(to: dst, from: startIndex + offset ..< startIndex + offset + MemoryLayout<T>.size)
        }
        return T(bigEndian: value)
    }
}
