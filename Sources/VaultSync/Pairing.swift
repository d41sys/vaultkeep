import CryptoKit
import Foundation
import VaultCore

/// Shown as a QR code by the device that already holds the vault. The secret is the only thing that
/// authenticates the new device, so the invite must travel out of band (camera), never over the sync transport.
public struct PairingInvite: Codable, Equatable, Sendable {
    public static let lifetime: TimeInterval = 5 * 60
    public static let scheme = "vaultkeep-pair:"

    public var deviceID: UUID
    public var deviceName: String
    /// 32 random bytes; pairs exactly one device.
    public var secret: Data
    public var expires: Date

    enum CodingKeys: String, CodingKey {
        case deviceID = "i", deviceName = "n", secret = "s", expires = "e"
    }

    /// A fresh invite. Discard it once a `Pairing.host` call returned a device. A failed call proves nothing about
    /// the peer (anyone nearby can fail the handshake or send a refusal), so the invite stays valid until it
    /// expires: a stranger cannot use it up.
    public init(inviter: DeviceInfo, now: Date = Date()) {
        deviceID = inviter.id
        deviceName = inviter.name
        secret = SymmetricKey(size: .bits256).rawData
        expires = now.addingTimeInterval(Self.lifetime)
    }

    /// Parses the text of a scanned QR code.
    public init(scanned text: String) throws {
        guard text.hasPrefix(Self.scheme), let json = Data(base64URL: String(text.dropFirst(Self.scheme.count))) else {
            throw SyncError.invalidInvite
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let invite = try? decoder.decode(PairingInvite.self, from: json), invite.secret.count == 32 else {
            throw SyncError.invalidInvite
        }
        self = invite
    }

    /// `vaultkeep-pair:` followed by base64url JSON; the payload for the QR code.
    public var encoded: String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = .sortedKeys
        return Self.scheme + (try! encoder.encode(self)).base64URLEncodedString()
    }

    public func isExpired(at now: Date = Date()) -> Bool { now >= expires }
}

/// A device this one has paired with. `pairingKey` authenticates every later sync session; store it in the Keychain.
public struct PairedDevice: Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var pairingKey: Data
    public var pairedAt: Date

    public init(id: UUID, name: String, pairingKey: Data, pairedAt: Date) {
        self.id = id; self.name = name; self.pairingKey = pairingKey; self.pairedAt = pairedAt
    }
}

/// What the joining device gets: the inviter as a paired device, and the vault identity for `UnlockedVault.join`.
public struct PairingResult: Sendable {
    public var device: PairedDevice
    public var identity: VaultIdentity
}

/// QR pairing: the joiner scans a `PairingInvite`, both run the PSK handshake keyed by the invite secret,
/// and only inside that authenticated channel does the inviter reveal its `VaultIdentity` (which holds the vault key).
/// A joiner that already holds a different vault is refused before the identity is sent, and a joiner that holds a vault
/// pairs only with an inviter that shows the same vault key.
public enum Pairing {
    enum Message: Codable {
        case request(name: String, vaultID: UUID?)
        case welcome(name: String, identity: VaultIdentity)
        case refuse(RejectReason)
        case done
    }

    /// Runs on the device that shows the invite and owns `identity` (`vault.identity`).
    ///
    /// `claim` is asked once the peer has proved it knows the invite secret, right before the vault identity is
    /// sent. Return true for the first device and false afterwards: a second device that scanned the same code
    /// is then refused with `inviteExpired` and never receives the vault key.
    public static func host(_ invite: PairingInvite, identity: VaultIdentity, over channel: any SyncChannel,
                            claim: @Sendable () async -> Bool = { true }) async throws -> PairedDevice {
        let secret = SymmetricKey(data: invite.secret)
        let outcome = try await Handshake.respond(over: channel, purpose: .pairing, local: invite.deviceID) { _ throws(SyncError) in
            if invite.isExpired() { throw .inviteExpired }
            return secret
        }
        let session = outcome.session
        guard case let .request(name, vaultID) = try await receive(from: session) else {
            try await session.send(encode(.refuse(.protocolViolation)))
            throw SyncError.malformedMessage
        }
        // Which side starts a sync goes by the ids, so neither would.
        guard session.peerDeviceID != invite.deviceID else {
            try await session.send(encode(.refuse(.unexpectedDevice)))
            throw SyncError.sameDevice
        }
        if let vaultID, vaultID != identity.vaultID {
            try await session.send(encode(.refuse(.vaultMismatch)))
            throw SyncError.vaultMismatch
        }
        guard await claim() else {
            try await session.send(encode(.refuse(.inviteExpired)))
            throw SyncError.inviteExpired
        }
        try await session.send(encode(.welcome(name: invite.deviceName, identity: identity)))
        switch try await receive(from: session) {
        case .done:
            return PairedDevice(id: session.peerDeviceID, name: name, pairingKey: pairingKey(outcome.exporter),
                                pairedAt: Date())
        case let .refuse(reason): throw SyncError.rejectedByPeer(reason)
        default: throw SyncError.malformedMessage
        }
    }

    /// Runs on the device that scanned the invite. Pass the identity of the vault it already holds, which pairing then
    /// requires of the inviter too, or nil for a new device, which then calls `UnlockedVault.join(result.identity)` and syncs to receive the records.
    public static func join(_ invite: PairingInvite, as device: DeviceInfo, current: VaultIdentity?,
                            over channel: any SyncChannel, now: Date = Date()) async throws -> PairingResult {
        guard !invite.isExpired(at: now) else { throw SyncError.inviteExpired }
        let outcome = try await Handshake.initiate(over: channel, purpose: .pairing, local: device.id,
                                                   peer: invite.deviceID, psk: SymmetricKey(data: invite.secret))
        let session = outcome.session
        try await session.send(encode(.request(name: device.name, vaultID: current?.vaultID)))
        switch try await receive(from: session) {
        case let .welcome(name, identity):
            // The id was just sent to the inviter, and syncs compare nothing else: only the key shows that it has
            // the vault. `SymmetricKey` compares in constant time.
            if let current, current.vaultID != identity.vaultID
                || SymmetricKey(data: current.vaultKey) != SymmetricKey(data: identity.vaultKey) {
                try await session.send(encode(.refuse(.vaultMismatch)))
                throw SyncError.vaultMismatch
            }
            try await session.send(encode(.done))
            let paired = PairedDevice(id: invite.deviceID, name: name, pairingKey: pairingKey(outcome.exporter),
                                      pairedAt: Date())
            return PairingResult(device: paired, identity: identity)
        case let .refuse(reason): throw SyncError.rejectedByPeer(reason)
        default: throw SyncError.malformedMessage
        }
    }

    private static func pairingKey(_ exporter: SymmetricKey) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: exporter, info: Data("vaultkeep.pairing-key.v1".utf8),
                               outputByteCount: 32).rawData
    }

    private static func encode(_ message: Message) throws -> Data { try JSONEncoder().encode(message) }

    private static func receive(from session: SecureSession) async throws -> Message {
        let data = try await session.receive()
        do { return try JSONDecoder().decode(Message.self, from: data) } catch { throw SyncError.malformedMessage }
    }
}

extension Data {
    init?(base64URL text: String) {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64.append(String(repeating: "=", count: (4 - base64.count % 4) % 4))
        self.init(base64Encoded: base64)
    }

    func base64URLEncodedString() -> String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
