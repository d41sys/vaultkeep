import CArgon2
import CryptoKit
import Foundation

public enum VaultError: Error, Equatable {
    case kdfFailed(code: Int32)
    /// The file asks for more or less memory, passes, threads or salt than any VaultKeep version writes; it is damaged
    /// or forged.
    case unsupportedKDF
    /// The password, or the key given, does not open the vault key. A damaged file can look the same.
    case wrongPasswordOrCorrupted
    /// The file cannot be read as a vault, or the right key shows that its contents are not what was written.
    case damaged
    /// The file belongs to a different vault than the one that is open.
    case otherVault
    /// The master password was changed, elsewhere, since the one this change was to replace.
    case passwordChanged
    case unsupportedFormat(Int)
    case unknownRecord(UUID)

    /// What is said of a file the user named or picked that cannot be read as a vault.
    public static let notAVaultFile = "This file is damaged, or is not a vault file."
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
              salt.count <= Self.maxSaltBytes,
              // What Argon2 itself needs at least.
              iterations >= 1, parallelism >= 1, memoryKiB >= 8 * parallelism, salt.count >= 8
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
        let sealed = try AES.GCM.seal(vaultKey.rawData, using: kek, authenticating: aad).combined!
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
            return SymmetricKey(data: try AES.GCM.open(box, using: kek, authenticating: Self.aad))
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
        } catch VaultError.unsupportedFormat(let format) {
            throw VaultError.unsupportedFormat(format)
        } catch {
            throw VaultError.wrongPasswordOrCorrupted
        }
    }
}

/// The list of generated passwords as one box.
enum GeneratedBox {
    static func aad(_ vaultID: UUID) -> Data { Data("vaultkeep.generated.v1|\(vaultID.uuidString)".utf8) }

    static func seal(_ entries: [GeneratedPassword], vaultID: UUID, key: SymmetricKey) throws -> Data {
        try AES.GCM.seal(JSONEncoder.canonical.encode(entries), using: key, authenticating: aad(vaultID)).combined!
    }

    static func open(_ box: Data, vaultID: UUID, key: SymmetricKey) throws -> [GeneratedPassword] {
        do {
            let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: box), using: key, authenticating: aad(vaultID))
            return try JSONDecoder().decode([GeneratedPassword].self, from: plain)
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
