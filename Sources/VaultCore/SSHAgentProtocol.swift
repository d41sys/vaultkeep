import CryptoKit
import Foundation

/// Message type opcodes from `draft-miller-ssh-agent`.
public enum SSHAgentMessageType: UInt8, Equatable, Sendable {
    case failure = 5
    case success = 6
    case requestIdentities = 11
    case identitiesAnswer = 12
    case signRequest = 13
    case signResponse = 14
    case addIdentity = 17
    case removeIdentity = 18
    case removeAllIdentities = 19
    case addSmartcardKey = 20
    case removeSmartcardKey = 21
    case lock = 22
    case unlock = 23
    case addIDConstrained = 25
    case addSmartcardKeyConstrained = 26
    case extensionRequest = 27
}

/// Errors encountered while framing or unframing SSH agent packets.
public enum SSHAgentFramingError: Error, Equatable, Sendable {
    case emptyFrame
    case frameTooLarge(Int)
    case truncated
    case io(Int32)
}

/// A parsed `SSHSIG` signing preamble (`PROTOCOL.sshsig`).
public struct SSHSIGInfo: Equatable, Sendable {
    public let namespace: String
    public let hashAlgorithm: String
    public let messageHash: Data
}

/// Classified intent of an SSH agent sign request, shown in the approval prompt.
public enum SSHSigningPurpose: Equatable, Sendable {
    /// Confirmed `SSHSIG` payload with `namespace == "git"`.
    case gitCommitSigning(hashAlgorithm: String, messageHash: Data)
    /// Confirmed `SSHSIG` payload with a non-`"git"` namespace (e.g. `"file"`).
    case sshsig(namespace: String, hashAlgorithm: String, messageHash: Data)
    /// Standard SSH authentication or any non-`SSHSIG` payload.
    case sshAuthentication

    public var displayTitle: String {
        switch self {
        case .gitCommitSigning:
            return "Git commit signing"
        case .sshsig(let namespace, _, _):
            return "SSHSIG signing (\(namespace))"
        case .sshAuthentication:
            return "SSH authentication"
        }
    }

    public var symbolName: String {
        switch self {
        case .gitCommitSigning:
            return "checkmark.seal.fill"
        case .sshsig:
            return "signature"
        case .sshAuthentication:
            return "terminal.fill"
        }
    }
}

/// Public identity entry returned in `SSH_AGENT_IDENTITIES_ANSWER`.
public struct SSHAgentIdentity: Equatable, Sendable {
    public let keyBlob: Data
    public let comment: String
    public let fingerprintSHA256: String

    public init(keyBlob: Data, comment: String, fingerprintSHA256: String) {
        self.keyBlob = keyBlob
        self.comment = comment
        self.fingerprintSHA256 = fingerprintSHA256
    }

    public init(publicKey: SSHPublicKey) {
        self.keyBlob = publicKey.wireBlob
        self.comment = publicKey.comment
        self.fingerprintSHA256 = publicKey.fingerprintSHA256
    }
}

/// Verified Unix-domain peer identity for an incoming SSH agent connection.
public struct SSHAgentPeerInfo: Equatable, Sendable {
    public let pid: Int32
    public let uid: UInt32
    /// Full path from `proc_pidpath`, or `nil` if unavailable (e.g. under App Sandbox).
    public let executablePath: String?

    public init(pid: Int32, uid: UInt32, executablePath: String? = nil) {
        self.pid = pid
        self.uid = uid
        self.executablePath = executablePath
    }

    public var processName: String {
        if let executablePath, !executablePath.isEmpty {
            return (executablePath as NSString).lastPathComponent
        }
        return "PID \(pid)"
    }
}

/// A validated `SSH_AGENTC_SIGN_REQUEST` passed to the approval and signing callback.
public struct SSHAgentSignRequest: Equatable, Sendable {
    public let keyBlob: Data
    public let data: Data
    public let flags: UInt32
    public let purpose: SSHSigningPurpose
    public let peer: SSHAgentPeerInfo

    public init(keyBlob: Data, data: Data, flags: UInt32, purpose: SSHSigningPurpose, peer: SSHAgentPeerInfo) {
        self.keyBlob = keyBlob
        self.data = data
        self.flags = flags
        self.purpose = purpose
        self.peer = peer
    }
}

/// Pure `draft-miller-ssh-agent` protocol engine with big-endian `UInt32` framing (<= 256 KiB).
public enum SSHAgentProtocol {
    public static let maxMessageLength = 256 * 1024
    public static let maxSSHSIGNamespaceBytes = 64
    public static let failureResponse = Data([SSHAgentMessageType.failure.rawValue])

    private static let sshsigMagic = Array("SSHSIG".utf8)

    // MARK: Big-Endian Framing

    /// Encodes a message payload with its 4-byte big-endian length prefix.
    public static func encodeFrame(_ payload: Data, maxLength: Int = maxMessageLength) throws(SSHAgentFramingError) -> Data {
        guard !payload.isEmpty else { throw .emptyFrame }
        guard payload.count <= maxLength else { throw .frameTooLarge(payload.count) }
        var bigLength = UInt32(payload.count).bigEndian
        var frame = Data(bytes: &bigLength, count: 4)
        frame.append(payload)
        return frame
    }

    /// Reads and validates a 4-byte big-endian frame length header (`1...maxLength`).
    public static func decodeFrameLength(_ header: Data, maxLength: Int = maxMessageLength) throws(SSHAgentFramingError) -> Int {
        guard header.count == 4 else { throw .truncated }
        let lengthU32 = header.withUnsafeBytes { raw -> UInt32 in
            let b0 = UInt32(raw[0]) << 24
            let b1 = UInt32(raw[1]) << 16
            let b2 = UInt32(raw[2]) << 8
            let b3 = UInt32(raw[3])
            return b0 | b1 | b2 | b3
        }
        guard lengthU32 > 0 else { throw .emptyFrame }
        guard let length = Int(exactly: lengthU32), length <= maxLength else {
            throw .frameTooLarge(Int(clamping: lengthU32))
        }
        return length
    }

    // MARK: SSHSIG Inspection

    /// Parses an `SSHSIG` `TO_BE_SIGNED` buffer per OpenSSH `PROTOCOL.sshsig`.
    ///
    /// Strict validation:
    /// - Exact 6-byte `"SSHSIG"` magic
    /// - Non-empty printable ASCII `namespace` (`<= 64` bytes, not all whitespace)
    /// - Empty `reserved` field (`reserved.isEmpty`)
    /// - `hash_algorithm` is `"sha256"` (exact 32-byte hash) or `"sha512"` (exact 64-byte hash)
    /// - Exact end-of-buffer (zero trailing bytes)
    public static func parseSSHSIG(_ data: Data) -> SSHSIGInfo? {
        var reader = SSHWireReader(data)
        guard let magic = try? reader.readRawBytes(count: sshsigMagic.count),
              magic == sshsigMagic else {
            return nil
        }
        guard let namespaceBytes = try? reader.readStringBytes(),
              !namespaceBytes.isEmpty,
              namespaceBytes.count <= maxSSHSIGNamespaceBytes,
              namespaceBytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }),
              let namespace = String(bytes: namespaceBytes, encoding: .ascii),
              !namespace.trimmingCharacters(in: .whitespaces).isEmpty else {
            return nil
        }
        guard let reserved = try? reader.readStringBytes(), reserved.isEmpty else {
            return nil
        }
        guard let hashAlgorithm = try? reader.readUTF8String() else {
            return nil
        }
        let expectedHashLength: Int
        switch hashAlgorithm {
        case "sha256": expectedHashLength = 32
        case "sha512": expectedHashLength = 64
        default: return nil
        }
        guard let hashData = try? reader.readStringData(),
              hashData.count == expectedHashLength else {
            return nil
        }
        guard (try? reader.assertAtEnd()) != nil else {
            return nil
        }
        return SSHSIGInfo(namespace: namespace, hashAlgorithm: hashAlgorithm, messageHash: hashData)
    }

    /// Classifies signing payload into `"Git commit signing"` (ONLY when `SSHSIG` `namespace == "git"`),
    /// generic `SSHSIG` signing, or `"SSH authentication"`.
    public static func classifySigningPurpose(_ data: Data) -> SSHSigningPurpose {
        guard let info = parseSSHSIG(data) else {
            return .sshAuthentication
        }
        if info.namespace == "git" {
            return .gitCommitSigning(hashAlgorithm: info.hashAlgorithm, messageHash: info.messageHash)
        }
        return .sshsig(namespace: info.namespace, hashAlgorithm: info.hashAlgorithm, messageHash: info.messageHash)
    }

    // MARK: Request Dispatch

    /// Handles a single unframed SSH agent request message and returns the unframed response payload.
    ///
    /// Only read-only `REQUEST_IDENTITIES (11)` and `SIGN_REQUEST (13)` are supported.
    /// All mutating, locking, smartcard, extension, malformed, or non-zero-flag requests return `SSH_AGENT_FAILURE (5)`.
    public static func handle(
        message: Data,
        peer: SSHAgentPeerInfo,
        listIdentities: @Sendable () async -> [SSHAgentIdentity],
        sign: @Sendable (SSHAgentSignRequest) async -> Data?
    ) async -> Data {
        guard !message.isEmpty, message.count <= maxMessageLength else {
            return failureResponse
        }

        var reader = SSHWireReader(message)
        guard let opcode = try? reader.readByte() else {
            return failureResponse
        }

        switch opcode {
        case SSHAgentMessageType.requestIdentities.rawValue:
            // Exact end-of-frame check: REQUEST_IDENTITIES carries no payload bytes.
            guard (try? reader.assertAtEnd()) != nil else {
                return failureResponse
            }
            let identities = await listIdentities()
            return encodeIdentitiesAnswer(identities)

        case SSHAgentMessageType.signRequest.rawValue:
            guard let keyBlob = try? reader.readStringData(),
                  let dataToSign = try? reader.readStringData(),
                  let flags = try? reader.readUInt32(),
                  (try? reader.assertAtEnd()) != nil else {
                return failureResponse
            }
            // Ed25519 has no RSA SHA-2 flags; reject any non-zero flags.
            guard flags == 0 else {
                return failureResponse
            }
            let purpose = classifySigningPurpose(dataToSign)
            let request = SSHAgentSignRequest(
                keyBlob: keyBlob,
                data: dataToSign,
                flags: flags,
                purpose: purpose,
                peer: peer
            )
            guard let signatureBlob = await sign(request) else {
                return failureResponse
            }
            return encodeSignResponse(signatureBlob)

        default:
            // Reject all mutating, locking, smartcard, extension, and unknown opcodes.
            return failureResponse
        }
    }

    // MARK: Wire Message Builders (for responses & tests)

    public static func encodeIdentitiesAnswer(_ identities: [SSHAgentIdentity]) -> Data {
        var writer = SSHWireWriter(capacity: 5 + identities.count * 80)
        writer.writeByte(SSHAgentMessageType.identitiesAnswer.rawValue)
        writer.writeUInt32(UInt32(identities.count))
        for identity in identities {
            writer.writeString(identity.keyBlob)
            writer.writeUTF8String(identity.comment)
        }
        return writer.data
    }

    public static func encodeSignResponse(_ signatureBlob: Data) -> Data {
        var writer = SSHWireWriter(capacity: 5 + signatureBlob.count)
        writer.writeByte(SSHAgentMessageType.signResponse.rawValue)
        writer.writeString(signatureBlob)
        return writer.data
    }

    public static func encodeSignRequest(keyBlob: Data, data: Data, flags: UInt32 = 0) -> Data {
        var writer = SSHWireWriter(capacity: 13 + keyBlob.count + data.count)
        writer.writeByte(SSHAgentMessageType.signRequest.rawValue)
        writer.writeString(keyBlob)
        writer.writeString(data)
        writer.writeUInt32(flags)
        return writer.data
    }
}
