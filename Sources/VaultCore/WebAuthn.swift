import CryptoKit
import Foundation

/// A WebAuthn ES256 (P-256) passkey stored inside an encrypted vault record.
public struct PasskeyCredential: Codable, Equatable, Hashable, Sendable,
                                 CustomStringConvertible, CustomDebugStringConvertible {
    public var credentialID: Data
    public var relyingPartyID: String
    public var userHandle: Data
    public var userName: String
    public var userDisplayName: String
    /// Raw 32-byte P-256 private scalar (`P256.Signing.PrivateKey.rawRepresentation`).
    public var privateKeyRaw: Data
    public var signCount: UInt32
    public var createdAt: Date

    public init(credentialID: Data, relyingPartyID: String, userHandle: Data, userName: String,
                userDisplayName: String, privateKeyRaw: Data, signCount: UInt32 = 0,
                createdAt: Date = Date()) {
        self.credentialID = credentialID
        self.relyingPartyID = relyingPartyID
        self.userHandle = userHandle
        self.userName = userName
        self.userDisplayName = userDisplayName
        self.privateKeyRaw = privateKeyRaw
        self.signCount = signCount
        self.createdAt = createdAt
    }

    public var description: String {
        "PasskeyCredential(rpID: \(relyingPartyID), userName: \(userName), credentialIDBytes: \(credentialID.count), signCount: \(signCount), privateKeyRaw: <redacted>)"
    }

    public var debugDescription: String {
        "PasskeyCredential(rpID: \(relyingPartyID), userName: \(userName), userDisplayName: \(userDisplayName), userHandleBytes: \(userHandle.count), credentialIDBytes: \(credentialID.count), signCount: \(signCount), createdAt: \(createdAt), privateKeyRaw: <redacted>)"
    }
}

public enum WebAuthnError: Error, Equatable, Sendable {
    case invalidRelyingPartyID
    case invalidPrivateKey
    case invalidPublicKey
    case signingFailed
}

/// Pure-Swift WebAuthn L2/L3 ES256 (P-256) passkey registration and assertion primitives.
public enum WebAuthn {
    /// Authenticator data flags (WebAuthn §6.1).
    public static let flagUserPresent: UInt8 = 0x01
    public static let flagUserVerified: UInt8 = 0x04
    public static let flagBackupEligible: UInt8 = 0x08
    public static let flagBackupState: UInt8 = 0x10
    public static let flagAttestedCredentialData: UInt8 = 0x40

    /// `UP | UV | BE | BS | AT` (`0x5D`) for synced passkey registration.
    public static let registrationFlags: UInt8 =
        flagUserPresent | flagUserVerified | flagBackupEligible | flagBackupState | flagAttestedCredentialData

    /// `UP | UV | BE | BS` (`0x1D`) for synced passkey assertion.
    public static let assertionFlags: UInt8 =
        flagUserPresent | flagUserVerified | flagBackupEligible | flagBackupState

    public struct RegistrationOutput: Equatable, Sendable {
        public var credentialID: Data
        public var authenticatorData: Data
        public var attestationObject: Data
        public var cosePublicKey: Data
        public var clientDataHash: Data
    }

    public struct AssertionOutput: Equatable, Sendable {
        public var credentialID: Data
        public var userHandle: Data
        public var authenticatorData: Data
        /// ECDSA P-256 signature in ASN.1 DER format.
        public var signature: Data
        public var clientDataHash: Data
    }

    /// Generates a new ES256 passkey and returns the credential to store plus the WebAuthn registration response.
    public static func createPasskey(relyingPartyID: String, userHandle: Data, userName: String,
                                     userDisplayName: String, clientDataHash: Data,
                                     createdAt: Date = Date()) throws -> (credential: PasskeyCredential, output: RegistrationOutput) {
        guard !relyingPartyID.isEmpty else { throw WebAuthnError.invalidRelyingPartyID }

        let privateKey = P256.Signing.PrivateKey()
        var keyBytes = Array(privateKey.rawRepresentation)
        defer { zeroize(&keyBytes) }

        let credentialID = randomBytes(32)
        let coseKey = try cosePublicKey(for: privateKey.publicKey)

        var authData = Data()
        authData.append(contentsOf: SHA256.hash(data: Data(relyingPartyID.utf8)))
        authData.append(registrationFlags)
        appendBigEndian(UInt32(0), to: &authData)
        // 16 zero-byte AAGUID for "none" attestation.
        authData.append(Data(count: 16))
        appendBigEndian(UInt16(credentialID.count), to: &authData)
        authData.append(credentialID)
        authData.append(coseKey)

        let attestationObject = CBOR.map([
            .text("fmt"): .text("none"),
            .text("attStmt"): .map([:]),
            .text("authData"): .bytes(authData),
        ]).encoded()

        let credential = PasskeyCredential(
            credentialID: credentialID,
            relyingPartyID: relyingPartyID,
            userHandle: userHandle,
            userName: userName,
            userDisplayName: userDisplayName,
            privateKeyRaw: Data(keyBytes),
            signCount: 0,
            createdAt: createdAt
        )
        let output = RegistrationOutput(
            credentialID: credentialID,
            authenticatorData: authData,
            attestationObject: attestationObject,
            cosePublicKey: coseKey,
            clientDataHash: clientDataHash
        )
        return (credential, output)
    }

    /// Signs a WebAuthn assertion challenge (`authenticatorData || clientDataHash`) with the passkey's P-256 key.
    public static func signAssertion(passkey: PasskeyCredential, clientDataHash: Data) throws -> AssertionOutput {
        guard !passkey.relyingPartyID.isEmpty else { throw WebAuthnError.invalidRelyingPartyID }
        guard passkey.privateKeyRaw.count == 32 else { throw WebAuthnError.invalidPrivateKey }

        var authData = Data()
        authData.append(contentsOf: SHA256.hash(data: Data(passkey.relyingPartyID.utf8)))
        authData.append(assertionFlags)
        appendBigEndian(passkey.signCount, to: &authData)

        var payload = authData
        payload.append(clientDataHash)

        var keyBytes = Array(passkey.privateKeyRaw)
        defer { zeroize(&keyBytes) }

        let privateKey: P256.Signing.PrivateKey
        do {
            privateKey = try P256.Signing.PrivateKey(rawRepresentation: keyBytes)
        } catch {
            throw WebAuthnError.invalidPrivateKey
        }

        let signature: P256.Signing.ECDSASignature
        do {
            signature = try privateKey.signature(for: payload)
        } catch {
            throw WebAuthnError.signingFailed
        }

        return AssertionOutput(
            credentialID: passkey.credentialID,
            userHandle: passkey.userHandle,
            authenticatorData: authData,
            signature: signature.derRepresentation,
            clientDataHash: clientDataHash
        )
    }

    /// Derives the P-256 public key for a stored passkey credential.
    public static func publicKey(for passkey: PasskeyCredential) throws -> P256.Signing.PublicKey {
        guard passkey.privateKeyRaw.count == 32 else { throw WebAuthnError.invalidPrivateKey }
        var keyBytes = Array(passkey.privateKeyRaw)
        defer { zeroize(&keyBytes) }
        do {
            return try P256.Signing.PrivateKey(rawRepresentation: keyBytes).publicKey
        } catch {
            throw WebAuthnError.invalidPrivateKey
        }
    }

    /// Encodes a P-256 public key as a CTAP2 canonical CBOR COSE_Key map (`{1: 2, 3: -7, -1: 1, -2: x, -3: y}`).
    public static func cosePublicKey(for publicKey: P256.Signing.PublicKey) throws -> Data {
        let raw = publicKey.rawRepresentation
        guard raw.count == 64 else { throw WebAuthnError.invalidPublicKey }
        let x = Data(raw.prefix(32))
        let y = Data(raw.suffix(32))
        return CBOR.map([
            .int(1): .int(2),    // kty: EC2
            .int(3): .int(-7),   // alg: ES256
            .int(-1): .int(1),   // crv: P-256
            .int(-2): .bytes(x), // x coordinate
            .int(-3): .bytes(y), // y coordinate
        ]).encoded()
    }

    private static func appendBigEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func zeroize(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress, buf.count > 0 else { return }
            _ = memset_s(base, buf.count, 0, buf.count)
        }
    }
}
