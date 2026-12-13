import CArgon2
import CryptoKit
import Foundation

/// Helpers for clearing sensitive byte buffers in place using C11 `memset_s`.
public enum SecureMemory {
    public static func zeroize(_ data: inout Data) {
        guard !data.isEmpty else { return }
        data.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress, buf.count > 0 else { return }
            _ = memset_s(base, buf.count, 0, buf.count)
        }
    }

    public static func zeroize(_ bytes: inout [UInt8]) {
        guard !bytes.isEmpty else { return }
        bytes.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress, buf.count > 0 else { return }
            _ = memset_s(base, buf.count, 0, buf.count)
        }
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

    /// Bounds for parameters read from a file. The KDF runs before anything in the file can be verified,
    /// so a forged header must not be able to make unlocking exhaust memory, run for hours, or weaken KDF costs.
    static let maxMemoryKiB: UInt32 = 1024 * 1024
    static let maxIterations: UInt32 = 64
    static let maxParallelism: UInt32 = 16
    static let minIterations: UInt32 = 1
    static let minParallelism: UInt32 = 1
    static let minSaltBytes = 8
    static let maxSaltBytes = 64

    public func validate() throws {
        guard parallelism >= Self.minParallelism, parallelism <= Self.maxParallelism,
              iterations >= Self.minIterations, iterations <= Self.maxIterations,
              memoryKiB >= 8 * parallelism, memoryKiB <= Self.maxMemoryKiB,
              salt.count >= Self.minSaltBytes, salt.count <= Self.maxSaltBytes else {
            throw VaultError.unsupportedKDF
        }
    }

    public func deriveKey(password: String) throws -> SymmetricKey {
        try validate()
        var out = [UInt8](repeating: 0, count: 32)
        defer { SecureMemory.zeroize(&out) }
        // NFC first: Mac and iPhone keyboards may emit composed or decomposed forms of the same
        // accented text (e.g. Vietnamese), which would otherwise derive different keys.
        var pwd = Array(password.precomposedStringWithCanonicalMapping.utf8)
        defer { SecureMemory.zeroize(&pwd) }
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
        var rawVaultKey = vaultKey.rawData
        defer { SecureMemory.zeroize(&rawVaultKey) }
        let sealed = try AES.GCM.seal(rawVaultKey, using: kek, authenticating: aad).combined!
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
            var plainKey = try AES.GCM.open(box, using: kek, authenticating: Self.aad)
            defer { SecureMemory.zeroize(&plainKey) }
            guard plainKey.count == 32 else { throw VaultError.wrongPasswordOrCorrupted }
            return SymmetricKey(data: plainKey)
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

    static func aad(vaultID: UUID, recordID: UUID) -> Data {
        Data("vaultkeep.record.v1|\(vaultID.uuidString)|\(recordID.uuidString)".utf8)
    }

    static func seal(_ credential: Credential, sequence: UInt64, vaultID: UUID, key: SymmetricKey) throws -> SealedRecord {
        var plain = try JSONEncoder.canonical.encode(credential)
        defer { SecureMemory.zeroize(&plain) }
        let box = try AES.GCM.seal(plain, using: key, authenticating: aad(vaultID: vaultID, recordID: credential.id))
        return SealedRecord(id: credential.id, sequence: sequence, box: box.combined!)
    }

    func open(vaultID: UUID, key: SymmetricKey) throws -> Credential {
        do {
            var plain = try AES.GCM.open(AES.GCM.SealedBox(combined: box), using: key,
                                         authenticating: Self.aad(vaultID: vaultID, recordID: id))
            defer { SecureMemory.zeroize(&plain) }
            let credential = try JSONDecoder().decode(Credential.self, from: plain)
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
