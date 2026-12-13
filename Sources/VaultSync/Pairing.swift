import CryptoKit
import Foundation
import VaultCore

/// Shown as a QR code by the device that already holds the vault. The secret is the only thing that
/// authenticates the new device, so the invite must travel out of band (camera), never over the sync transport.
public struct PairingInvite: Codable, Equatable, Sendable {
    public static let lifetime: TimeInterval = 5 * 60
    public static let scheme = "vaultkeep-pair:"
    public static let maxQRPayloadBytes = 4096
    public static let maxDeviceNameLength = 100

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
        guard text.utf8.count <= Self.maxQRPayloadBytes,
              text.hasPrefix(Self.scheme),
              let json = Data(base64URL: String(text.dropFirst(Self.scheme.count))) else {
            throw SyncError.invalidInvite
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let invite = try? decoder.decode(PairingInvite.self, from: json),
              invite.secret.count == 32,
              Self.isValidDeviceName(invite.deviceName) else {
            throw SyncError.invalidInvite
        }
        self = invite
    }

    /// Validates a human-readable device name received from a QR code or peer.
    public static func isValidDeviceName(_ name: String) -> Bool {
        guard !name.isEmpty,
              name.count <= maxDeviceNameLength,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        for scalar in name.unicodeScalars {
            let value = scalar.value
            if value < 0x20 || value == 0x7F || (0x80 ... 0x9F).contains(value) {
                return false
            }
            if (0x202A ... 0x202E).contains(value) || (0x2066 ... 0x2069).contains(value)
                || value == 0x200E || value == 0x200F || value == 0x061C {
                return false
            }
        }
        return true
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
/// A joiner that already holds a different vault is refused before the identity is sent.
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
                            now: Date = Date(),
                            claim: @Sendable () async -> Bool = { true }) async throws -> PairedDevice {
        guard invite.secret.count == 32 else { throw SyncError.invalidInvite }
        guard identity.vaultKey.count == 32 else { throw SyncError.malformedMessage }
        let secret = SymmetricKey(data: invite.secret)
        let outcome = try await Handshake.respond(over: channel, purpose: .pairing, local: invite.deviceID) { _ throws(SyncError) in
            if invite.isExpired(at: now) { throw .inviteExpired }
            return secret
        }
        let session = outcome.session
        guard case let .request(name, vaultID) = try await receive(from: session) else {
            await refuse(session, .protocolViolation)
            throw SyncError.malformedMessage
        }
        guard PairingInvite.isValidDeviceName(name) else {
            await refuse(session, .protocolViolation)
            throw SyncError.malformedMessage
        }
        if let vaultID, vaultID != identity.vaultID {
            await refuse(session, .vaultMismatch)
            throw SyncError.vaultMismatch
        }
        guard await claim() else {
            await refuse(session, .inviteExpired)
            throw SyncError.inviteExpired
        }
        try await session.send(encode(.welcome(name: invite.deviceName, identity: identity)))
        switch try await receive(from: session) {
        case .done:
            return PairedDevice(id: session.peerDeviceID, name: name, pairingKey: pairingKey(outcome.exporter),
                                pairedAt: now)
        case let .refuse(reason): throw SyncError.rejectedByPeer(reason)
        default: throw SyncError.malformedMessage
        }
    }

    /// Runs on the device that scanned the invite. Pass the id of the vault it already holds, or nil for a new device,
    /// which then calls `UnlockedVault.join(result.identity)` and syncs to receive the records.
    public static func join(_ invite: PairingInvite, as device: DeviceInfo, currentVaultID: UUID?,
                            over channel: any SyncChannel, now: Date = Date()) async throws -> PairingResult {
        guard invite.secret.count == 32 else { throw SyncError.invalidInvite }
        guard device.id != invite.deviceID else { throw SyncError.unexpectedDevice(invite.deviceID) }
        guard !invite.isExpired(at: now) else { throw SyncError.inviteExpired }
        let outcome = try await Handshake.initiate(over: channel, purpose: .pairing, local: device.id,
                                                   peer: invite.deviceID, psk: SymmetricKey(data: invite.secret))
        let session = outcome.session
        try await session.send(encode(.request(name: device.name, vaultID: currentVaultID)))
        switch try await receive(from: session) {
        case let .welcome(name, identity):
            guard PairingInvite.isValidDeviceName(name), identity.vaultKey.count == 32 else {
                await refuse(session, .protocolViolation)
                throw SyncError.malformedMessage
            }
            if let currentVaultID, currentVaultID != identity.vaultID {
                await refuse(session, .vaultMismatch)
                throw SyncError.vaultMismatch
            }
            try await session.send(encode(.done))
            let paired = PairedDevice(id: invite.deviceID, name: name, pairingKey: pairingKey(outcome.exporter),
                                      pairedAt: now)
            return PairingResult(device: paired, identity: identity)
        case let .refuse(reason): throw SyncError.rejectedByPeer(reason)
        default: throw SyncError.malformedMessage
        }
    }

    private static func refuse(_ session: SecureSession, _ reason: RejectReason) async {
        if let data = try? encode(.refuse(reason)) {
            try? await session.send(data)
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
        let utf8 = text.utf8
        guard !utf8.isEmpty, utf8.count % 4 != 1 else { return nil }
        var base64 = String()
        base64.reserveCapacity(utf8.count + (4 - utf8.count % 4) % 4)
        for byte in utf8 {
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"):
                base64.append(Character(UnicodeScalar(byte)))
            case UInt8(ascii: "-"):
                base64.append("+")
            case UInt8(ascii: "_"):
                base64.append("/")
            default:
                return nil
            }
        }
        base64.append(String(repeating: "=", count: (4 - utf8.count % 4) % 4))
        self.init(base64Encoded: base64)
    }

    func base64URLEncodedString() -> String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
