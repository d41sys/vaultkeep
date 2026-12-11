import CArgon2
import CryptoKit
import Foundation

public enum VaultError: Error, Equatable {
    case kdfFailed(code: Int32)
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

    public func deriveKey(password: String) throws -> SymmetricKey {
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

    static let aad = Data("vaultkeep.vault-key.v1".utf8)

    public static func wrap(_ vaultKey: SymmetricKey, password: String, kdf: KDFParams = .standard()) throws -> Self {
        let kek = try kdf.deriveKey(password: password)
        let box = try AES.GCM.seal(vaultKey.rawData, using: kek, authenticating: aad)
        return PasswordWrappedKey(kdf: kdf, sealed: box.combined!)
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
