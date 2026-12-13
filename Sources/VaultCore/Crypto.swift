import CArgon2
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif
import Foundation

/// Best-effort memory zeroing for sensitive key and plaintext buffers before release.
public enum SecureMemory {
    public static func wipe(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress, buf.count > 0 else { return }
            zero(base, count: buf.count)
        }
    }

    public static func wipe(_ data: inout Data) {
        data.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress, buf.count > 0 else { return }
            zero(base, count: buf.count)
        }
    }

    private static func zero(_ base: UnsafeMutableRawPointer, count: Int) {
        #if canImport(Darwin)
        _ = memset_s(base, count, 0, count)
        #else
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        for i in 0..<count {
            ptr[i] = 0
        }
        #endif
    }
}

public enum VaultError: Error, Equatable {
    case kdfFailed(code: Int32)
    /// The file asks for more memory, passes or threads than any VaultKeep version writes; it is damaged or forged.
    case unsupportedKDF
    case wrongPasswordOrCorrupted
    case unsupportedFormat(Int)
    case unknownRecord(UUID)
}

/// Argon2id parameters, stored next to every password-wrapped key so they can be raised later
/// without breaking existing vaults.
public struct KDFParams: Codable, Equatable, Sendable {
    public var memoryKiB: UInt32
    public var iterations: UInt32
    public var parallelism: UInt32
    public var salt: Data

    /// Argon2id at 32 MiB / 4 passes (OWASP baseline is 19 MiB / 2). Kept well under the ~80 MB that iOS
    /// allows an AutoFill extension, so typing the master password inside AutoFill does not get it killed.
    public static func standard() -> KDFParams {
        KDFParams(memoryKiB: 32 * 1024, iterations: 4, parallelism: 4, salt: randomBytes(16))
    }

    /// Upper limits for parameters read from a file. The KDF runs before anything in the file can be verified,
    /// so a forged header must not be able to make unlocking exhaust memory or run for hours.
    static let maxMemoryKiB: UInt32 = 1024 * 1024
    static let maxIterations: UInt32 = 64
    static let maxParallelism: UInt32 = 16
    static let maxSaltBytes = 64

    public func deriveKey(password: String) throws -> SymmetricKey {
        guard memoryKiB <= Self.maxMemoryKiB, iterations <= Self.maxIterations, parallelism <= Self.maxParallelism,
              salt.count <= Self.maxSaltBytes else { throw VaultError.unsupportedKDF }
        var out = [UInt8](repeating: 0, count: 32)
        defer { SecureMemory.wipe(&out) }
        // NFC first: Mac and iPhone keyboards may emit composed or decomposed forms of the same
        // accented text (e.g. Vietnamese), which would otherwise derive different keys.
        var pwd = Array(password.precomposedStringWithCanonicalMapping.utf8)
        defer { SecureMemory.wipe(&pwd) }
        let code = salt.withUnsafeBytes { saltBuf in
            argon2id_hash_raw(iterations, memoryKiB, parallelism,
                              pwd, pwd.count,
                              saltBuf.baseAddress, saltBuf.count,
                              &out, out.count)
        }
        guard code == ARGON2_OK.rawValue else { throw VaultError.kdfFailed(code: code) }
        return SymmetricKey(data: out)
    }
}

/// The vault key sealed under a key derived from the master password.
public struct PasswordWrappedKey: Codable, Equatable, Sendable {
    public var kdf: KDFParams
    public var sealed: Data
    /// HMAC under a key derived from the vault key, over the vault id, `kdf`, `sealed` and the stamp this wrapping
    /// is versioned with. A device adopts a wrapping from a file or a peer only if it verifies. So someone who can
    /// write the vault file but does not hold the vault key cannot replace the master password, bring an old one
    /// back as "newer", or plant KDF parameters, on this device or (through sync) on the paired ones.
    public var tag: Data

    static let aad = Data("vaultkeep.vault-key.v1".utf8)

    private struct Authenticated: Codable {
        var vaultID: UUID
        var kdf: KDFParams
        var sealed: Data
        var stamp: Stamp
    }

    static func wrap(_ vaultKey: SymmetricKey, password: String, kdf: KDFParams, vaultID: UUID, stamp: Stamp) throws -> Self {
        let kek = try kdf.deriveKey(password: password)
        let sealed = try vaultKey.withUnsafeBytes {
            try AES.GCM.seal($0, using: kek, authenticating: aad).combined!
        }
        let message = try JSONEncoder.canonical.encode(Authenticated(vaultID: vaultID, kdf: kdf, sealed: sealed, stamp: stamp))
        let tag = HMAC<SHA256>.authenticationCode(for: message, using: authenticationKey(vaultKey))
        return PasswordWrappedKey(kdf: kdf, sealed: sealed, tag: Data(tag))
    }

    /// Whether the holder of `vaultKey` made this wrapping for this vault and this stamp.
    func isAuthentic(vaultKey: SymmetricKey, vaultID: UUID, stamp: Stamp) -> Bool {
        guard let message = try? JSONEncoder.canonical.encode(
            Authenticated(vaultID: vaultID, kdf: kdf, sealed: sealed, stamp: stamp)) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: message, using: Self.authenticationKey(vaultKey))
    }

    private static func authenticationKey(_ vaultKey: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: vaultKey, info: Data("vaultkeep.password-key-auth.v1".utf8),
                               outputByteCount: 32)
    }

    public func unwrap(password: String) throws -> SymmetricKey {
        let kek = try kdf.deriveKey(password: password)
        do {
            let box = try AES.GCM.SealedBox(combined: sealed)
            var raw = try AES.GCM.open(box, using: kek, authenticating: Self.aad)
            defer { SecureMemory.wipe(&raw) }
            return SymmetricKey(data: raw)
        } catch {
            throw VaultError.wrongPasswordOrCorrupted
        }
    }
}

/// One encrypted record. The AAD binds the ciphertext to its vault and record id,
/// so a record cannot be swapped into another slot or another vault undetected.
public struct SealedRecord: Codable, Equatable, Sendable {
    public var id: UUID
    /// Local change counter at the last write; drives incremental sync. Not secret.
    public var sequence: UInt64
    public var box: Data

    static func aadPrefix(vaultID: UUID) -> Data {
        Data("vaultkeep.record.v1|\(vaultID.uuidString)|".utf8)
    }

    static func aad(prefix: Data, recordID: UUID) -> Data {
        var data = Data(capacity: prefix.count + 36)
        data.append(prefix)
        withUnsafeBytes(of: recordID.uuid) { bytes in
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 36) { out in
                let hex: StaticString = "0123456789ABCDEF"
                hex.withUTF8Buffer { digits in
                    var j = 0
                    for i in 0..<16 {
                        if i == 4 || i == 6 || i == 8 || i == 10 {
                            out[j] = 0x2D
                            j += 1
                        }
                        let b = Int(bytes[i])
                        out[j] = digits[b >> 4]
                        out[j + 1] = digits[b & 0x0F]
                        j += 2
                    }
                }
                data.append(out.baseAddress!, count: 36)
            }
        }
        return data
    }

    static func aad(vaultID: UUID, recordID: UUID) -> Data {
        aad(prefix: aadPrefix(vaultID: vaultID), recordID: recordID)
    }

    static func seal(_ credential: Credential, sequence: UInt64, vaultID: UUID, key: SymmetricKey) throws -> SealedRecord {
        try seal(credential, sequence: sequence, aadPrefix: aadPrefix(vaultID: vaultID), key: key, encoder: .canonical)
    }

    static func seal(_ credential: Credential, sequence: UInt64, aadPrefix: Data, key: SymmetricKey,
                     encoder: JSONEncoder) throws -> SealedRecord {
        var plain = try encoder.encode(credential)
        defer { SecureMemory.wipe(&plain) }
        let box = try AES.GCM.seal(plain, using: key, authenticating: aad(prefix: aadPrefix, recordID: credential.id))
        return SealedRecord(id: credential.id, sequence: sequence, box: box.combined!)
    }

    func open(vaultID: UUID, key: SymmetricKey) throws -> Credential {
        try open(aadPrefix: Self.aadPrefix(vaultID: vaultID), key: key, decoder: JSONDecoder())
    }

    func open(aadPrefix: Data, key: SymmetricKey, decoder: JSONDecoder) throws -> Credential {
        do {
            var plain = try AES.GCM.open(AES.GCM.SealedBox(combined: box), using: key,
                                         authenticating: Self.aad(prefix: aadPrefix, recordID: id))
            defer { SecureMemory.wipe(&plain) }
            let credential = try decoder.decode(Credential.self, from: plain)
            guard credential.id == id else { throw VaultError.wrongPasswordOrCorrupted }
            return credential
        } catch {
            throw VaultError.wrongPasswordOrCorrupted
        }
    }
}

/// Proves a raw vault key (e.g. from the Keychain) belongs to this vault, even when it has no records yet.
enum KeyCheck {
    static func aad(_ vaultID: UUID) -> Data { Data("vaultkeep.key-check.v1|\(vaultID.uuidString)".utf8) }

    static func make(vaultID: UUID, key: SymmetricKey) throws -> Data {
        try AES.GCM.seal(Data(), using: key, authenticating: aad(vaultID)).combined!
    }

    static func verify(_ check: Data, vaultID: UUID, key: SymmetricKey) throws {
        do { _ = try AES.GCM.open(AES.GCM.SealedBox(combined: check), using: key, authenticating: aad(vaultID)) } catch {
            throw VaultError.wrongPasswordOrCorrupted
        }
    }
}

extension SymmetricKey {
    public var rawData: Data { withUnsafeBytes { Data($0) } }
}

extension JSONEncoder {
    static var canonical: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }
}

func randomBytes(_ count: Int) -> Data {
    SymmetricKey(size: SymmetricKeySize(bitCount: count * 8)).rawData
}
