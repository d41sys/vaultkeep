import CArgon2
import CryptoKit
import Foundation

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
    /// so a forged header must not be able to make unlocking exhaust memory, run for hours, or weaken Argon2.
    static let minIterations: UInt32 = 1
    static let minParallelism: UInt32 = 1
    static let minSaltBytes = 8
    static let maxMemoryKiB: UInt32 = 1024 * 1024
    static let maxIterations: UInt32 = 64
    static let maxParallelism: UInt32 = 16
    static let maxSaltBytes = 64

    public func deriveKey(password: String) throws -> SymmetricKey {
        guard parallelism >= Self.minParallelism, parallelism <= Self.maxParallelism,
              iterations >= Self.minIterations, iterations <= Self.maxIterations,
              memoryKiB >= 8 * parallelism, memoryKiB <= Self.maxMemoryKiB,
              salt.count >= Self.minSaltBytes, salt.count <= Self.maxSaltBytes
        else { throw VaultError.unsupportedKDF }
        var out = [UInt8](repeating: 0, count: 32)
        // NFC first: Mac and iPhone keyboards may emit composed or decomposed forms of the same
        // accented text (e.g. Vietnamese), which would otherwise derive different keys.
        var pwd = Array(password.precomposedStringWithCanonicalMapping.utf8)
        defer { pwd.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        let code = salt.withUnsafeBytes { saltBuf in
            argon2id_hash_raw(iterations, memoryKiB, parallelism,
                              pwd, pwd.count,
                              saltBuf.baseAddress, saltBuf.count,
                              &out, out.count)
        }
        guard code == ARGON2_OK.rawValue else { throw VaultError.kdfFailed(code: code) }
        defer { out.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        return SymmetricKey(data: out)
    }
}

/// The vault key sealed under a key derived from the master password.
public struct PasswordWrappedKey: Codable, Equatable, Sendable {
    public var kdf: KDFParams
    public var sealed: Data
    /// HMAC under a key derived from the vault key, over the vault id, `kdf`, `sealed`, the stamp this wrapping
    /// is versioned with, and (when set) `keyFileRequired`. A device adopts a wrapping from a file or a peer only
    /// if it verifies. So someone who can write the vault file but does not hold the vault key cannot replace the
    /// master password, strip the key-file requirement, bring an old wrapping back as "newer", or plant KDF
    /// parameters, on this device or (through sync) on the paired ones.
    public var tag: Data
    /// `true` when unlocking also requires a local key file; `nil` for password-only vaults (omitted from
    /// canonical JSON so v1 password-only files keep bit-for-bit identical encoding and HMAC).
    public var keyFileRequired: Bool?

    public var requiresKeyFile: Bool { keyFileRequired == true }

    static let aad = Data("vaultkeep.vault-key.v1".utf8)
    static let keyFileAAD = Data("vaultkeep.vault-key.kf.v1".utf8)
    private static let compositeKEKInfo = Data("vaultkeep.composite-kek.v1".utf8)

    private struct Authenticated: Codable {
        var vaultID: UUID
        var kdf: KDFParams
        var sealed: Data
        var stamp: Stamp
        var keyFileRequired: Bool?
    }

    private static func deriveKEK(password: String, keyFile: KeyFileSecret?, kdf: KDFParams) throws -> SymmetricKey {
        let pwdKey = try kdf.deriveKey(password: password)
        guard let keyFile else { return pwdKey }
        var ikm = [UInt8](repeating: 0, count: 64)
        defer { zeroize(&ikm) }
        pwdKey.withUnsafeBytes { pwdBuf in
            keyFile.withUnsafeBytes { kfBuf in
                precondition(pwdBuf.count == 32 && kfBuf.count == 32)
                for i in 0..<32 { ikm[i] = pwdBuf[i] }
                for i in 0..<32 { ikm[32 + i] = kfBuf[i] }
            }
        }
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: kdf.salt,
            info: compositeKEKInfo,
            outputByteCount: 32
        )
    }

    static func wrap(_ vaultKey: SymmetricKey, password: String, keyFile: KeyFileSecret? = nil,
                     kdf: KDFParams, vaultID: UUID, stamp: Stamp) throws -> Self {
        let kek = try deriveKEK(password: password, keyFile: keyFile, kdf: kdf)
        let aad = keyFile == nil ? Self.aad : Self.keyFileAAD
        let keyFileRequired: Bool? = keyFile == nil ? nil : true
        var rawVaultKey = vaultKey.rawData
        defer { zeroize(&rawVaultKey) }
        let sealed = try AES.GCM.seal(rawVaultKey, using: kek, authenticating: aad).combined!
        let message = try JSONEncoder.canonical.encode(
            Authenticated(vaultID: vaultID, kdf: kdf, sealed: sealed, stamp: stamp, keyFileRequired: keyFileRequired)
        )
        let tag = HMAC<SHA256>.authenticationCode(for: message, using: authenticationKey(vaultKey))
        return PasswordWrappedKey(kdf: kdf, sealed: sealed, tag: Data(tag), keyFileRequired: keyFileRequired)
    }

    /// Whether the holder of `vaultKey` made this wrapping for this vault and this stamp.
    func isAuthentic(vaultKey: SymmetricKey, vaultID: UUID, stamp: Stamp) -> Bool {
        if keyFileRequired == false { return false }
        guard let message = try? JSONEncoder.canonical.encode(
            Authenticated(vaultID: vaultID, kdf: kdf, sealed: sealed, stamp: stamp, keyFileRequired: keyFileRequired)
        ) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: message, using: Self.authenticationKey(vaultKey))
    }

    private static func authenticationKey(_ vaultKey: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: vaultKey, info: Data("vaultkeep.password-key-auth.v1".utf8),
                               outputByteCount: 32)
    }

    public func unwrap(password: String, keyFile: KeyFileSecret? = nil) throws -> SymmetricKey {
        if keyFileRequired == false {
            throw VaultError.wrongPasswordOrCorrupted
        }
        let requiresKeyFile = keyFileRequired == true
        if requiresKeyFile && keyFile == nil {
            throw KeyFileError.keyFileRequired
        }
        if !requiresKeyFile && keyFile != nil {
            throw VaultError.wrongPasswordOrCorrupted
        }
        let kek = try Self.deriveKEK(password: password, keyFile: keyFile, kdf: kdf)
        let aad = requiresKeyFile ? Self.keyFileAAD : Self.aad
        do {
            let box = try AES.GCM.SealedBox(combined: sealed)
            var plain = try AES.GCM.open(box, using: kek, authenticating: aad)
            defer { zeroize(&plain) }
            return SymmetricKey(data: plain)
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
        let plain = try JSONEncoder.canonical.encode(credential)
        let box = try AES.GCM.seal(plain, using: key, authenticating: aad(vaultID: vaultID, recordID: credential.id))
        return SealedRecord(id: credential.id, sequence: sequence, box: box.combined!)
    }

    func open(vaultID: UUID, key: SymmetricKey) throws -> Credential {
        do {
            let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: box), using: key,
                                         authenticating: Self.aad(vaultID: vaultID, recordID: id))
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

func zeroize(_ bytes: inout [UInt8]) {
    bytes.withUnsafeMutableBytes { buf in
        guard let base = buf.baseAddress, buf.count > 0 else { return }
        _ = memset_s(base, buf.count, 0, buf.count)
    }
}

func zeroize(_ data: inout Data) {
    data.withUnsafeMutableBytes { buf in
        guard let base = buf.baseAddress, buf.count > 0 else { return }
        _ = memset_s(base, buf.count, 0, buf.count)
    }
}

func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    var diff: UInt8 = 0
    a.withUnsafeBytes { (aBuf: UnsafeRawBufferPointer) in
        b.withUnsafeBytes { (bBuf: UnsafeRawBufferPointer) in
            for i in 0..<aBuf.count {
                diff |= aBuf[i] ^ bBuf[i]
            }
        }
    }
    return diff == 0
}
