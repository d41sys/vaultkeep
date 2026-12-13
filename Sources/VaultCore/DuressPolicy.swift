import CryptoKit
import Foundation

/// Failures configuring or validating a duress passcode policy.
public enum DuressError: Error, Equatable, Sendable {
    case emptyPasscode
    case matchesMasterPassword
    case unsupportedKDF
    case tooManyDecoyItems(limit: Int)
}

/// Action executed when the configured duress passcode is entered at unlock.
public enum DuressAction: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    /// Opens an ephemeral RAM-only decoy vault populated with configured decoy items.
    case decoyVault
    /// Fails identically to an incorrect master password.
    case fakeError
    /// Permanently deletes the local vault, backups, biometric key, and duress config on this device.
    case wipeLocal
}

/// Codable, size-bounded decoy credential template stored inside `DuressConfig`.
///
/// Kept separate from `CredentialDraft` so `Model.swift` stays unchanged while enforcing strict
/// field-length and collection-size limits for Keychain storage.
public struct DecoyItem: Codable, Equatable, Hashable, Identifiable, Sendable,
                         CustomStringConvertible, CustomDebugStringConvertible {
    public static let maxFieldLength = 512
    public static let maxNotesLength = 2048
    public static let maxURLs = 8
    public static let maxTags = 16

    public var id: UUID
    public var title: String
    public var urls: [String]
    public var username: String
    public var password: String
    public var notes: String
    public var tags: [String]
    public var favorite: Bool

    public init(id: UUID = UUID(),
                title: String = "",
                urls: [String] = [],
                username: String = "",
                password: String = "",
                notes: String = "",
                tags: [String] = [],
                favorite: Bool = false) {
        self.id = id
        self.title = Self.clamp(title.trimmingCharacters(in: .whitespacesAndNewlines), max: Self.maxFieldLength)
        self.urls = Self.sanitizeList(urls, maxCount: Self.maxURLs, maxLength: Self.maxFieldLength, deduplicateCaseInsensitively: false)
        self.username = Self.clamp(username.trimmingCharacters(in: .whitespacesAndNewlines), max: Self.maxFieldLength)
        self.password = Self.clamp(password, max: Self.maxFieldLength)
        self.notes = Self.clamp(notes, max: Self.maxNotesLength)
        self.tags = Self.sanitizeList(tags, maxCount: Self.maxTags, maxLength: Self.maxFieldLength, deduplicateCaseInsensitively: true)
        self.favorite = favorite
    }

    public init(draft: CredentialDraft, id: UUID = UUID()) {
        self.init(id: id,
                  title: draft.title,
                  urls: draft.urls,
                  username: draft.username,
                  password: draft.password,
                  notes: draft.notes,
                  tags: draft.tags,
                  favorite: draft.favorite)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        let urls = try container.decodeIfPresent([String].self, forKey: .urls) ?? []
        let username = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
        let password = try container.decodeIfPresent(String.self, forKey: .password) ?? ""
        let notes = try container.decodeIfPresent(String.self, forKey: .notes) ?? ""
        let tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        let favorite = try container.decodeIfPresent(Bool.self, forKey: .favorite) ?? false
        self.init(id: id, title: title, urls: urls, username: username, password: password,
                  notes: notes, tags: tags, favorite: favorite)
    }

    public var credentialDraft: CredentialDraft {
        CredentialDraft(title: title,
                        urls: urls,
                        username: username,
                        password: password,
                        notes: notes,
                        tags: tags,
                        favorite: favorite)
    }

    public var description: String {
        "DecoyItem(id: \(id), title: \(title), username: \(username), password: [REDACTED])"
    }

    public var debugDescription: String { description }

    private static func clamp(_ value: String, max limit: Int) -> String {
        value.count > limit ? String(value.prefix(limit)) : value
    }

    private static func sanitizeList(_ values: [String], maxCount: Int, maxLength: Int,
                                     deduplicateCaseInsensitively: Bool) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in values {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let bounded = clamp(trimmed, max: maxLength)
            let key = deduplicateCaseInsensitively ? bounded.lowercased() : bounded
            if seen.insert(key).inserted {
                result.append(bounded)
                if result.count >= maxCount { break }
            }
        }
        return result
    }
}

/// Keychain-only configuration for a vault's optional duress passcode.
public struct DuressConfig: Codable, Equatable, Sendable,
                            CustomStringConvertible, CustomDebugStringConvertible {
    public static let currentFormat = 1
    public static let maxDecoyItems = 16
    public static let verifierLength = 32

    public var format: Int
    public var vaultID: UUID
    public var action: DuressAction
    public var kdf: KDFParams
    public var passcodeVerifier: Data
    public var decoyItems: [DecoyItem]

    public init(format: Int = DuressConfig.currentFormat,
                vaultID: UUID,
                action: DuressAction,
                kdf: KDFParams,
                passcodeVerifier: Data,
                decoyItems: [DecoyItem] = []) {
        self.format = format
        self.vaultID = vaultID
        self.action = action
        self.kdf = kdf
        self.passcodeVerifier = passcodeVerifier
        self.decoyItems = Array(decoyItems.prefix(Self.maxDecoyItems))
    }

    public var description: String {
        "DuressConfig(format: \(format), vaultID: \(vaultID), action: \(action.rawValue), decoyItems: \(decoyItems.count), passcodeVerifier: [REDACTED])"
    }

    public var debugDescription: String { description }
}

/// Pure cryptographic configuration, verification, and RAM-only decoy vault creation for duress passcodes.
public enum DuressPolicy {
    public static let minMemoryKiB: UInt32 = 8 * 1024
    public static let maxMemoryKiB: UInt32 = 64 * 1024
    public static let minIterations: UInt32 = 1
    public static let maxIterations: UInt32 = 16
    public static let minParallelism: UInt32 = 1
    public static let maxParallelism: UInt32 = 8
    public static let minSaltBytes = 16
    public static let maxSaltBytes = 64
    public static let saltBytes = 16

    /// Validates both lower and upper Argon2id bounds so duress verification is neither trivially weak
    /// nor capable of exhausting memory or CPU.
    public static func validateKDF(_ kdf: KDFParams) throws {
        guard (minMemoryKiB...maxMemoryKiB).contains(kdf.memoryKiB),
              (minIterations...maxIterations).contains(kdf.iterations),
              (minParallelism...maxParallelism).contains(kdf.parallelism),
              (minSaltBytes...maxSaltBytes).contains(kdf.salt.count) else {
            throw DuressError.unsupportedKDF
        }
    }

    /// Creates a `DuressConfig` with a fresh random 16-byte salt and domain-separated Argon2id verifier.
    public static func configure(passcode: String,
                                 action: DuressAction,
                                 decoyItems: [DecoyItem] = [],
                                 vaultID: UUID,
                                 kdf: KDFParams = .standard()) throws -> DuressConfig {
        guard !passcode.isEmpty else { throw DuressError.emptyPasscode }
        guard decoyItems.count <= DuressConfig.maxDecoyItems else {
            throw DuressError.tooManyDecoyItems(limit: DuressConfig.maxDecoyItems)
        }
        var freshKDF = kdf
        freshKDF.salt = randomBytes(saltBytes)
        try validateKDF(freshKDF)

        let verifier = try computeVerifier(passcode: passcode, vaultID: vaultID, kdf: freshKDF)
        let storedDecoys = action == .decoyVault ? decoyItems : []
        return DuressConfig(format: DuressConfig.currentFormat,
                            vaultID: vaultID,
                            action: action,
                            kdf: freshKDF,
                            passcodeVerifier: verifier,
                            decoyItems: storedDecoys)
    }

    /// Verifies `passcode` against `config` using validated Argon2id bounds and constant-time comparison.
    public static func verify(passcode: String, against config: DuressConfig) -> Bool {
        guard config.format == DuressConfig.currentFormat,
              !passcode.isEmpty,
              config.passcodeVerifier.count == DuressConfig.verifierLength,
              (try? validateKDF(config.kdf)) != nil,
              var candidate = try? computeVerifier(passcode: passcode, vaultID: config.vaultID, kdf: config.kdf) else {
            return false
        }
        defer { zeroize(&candidate) }
        return constantTimeEqual(candidate, config.passcodeVerifier)
    }

    /// Creates an ephemeral RAM-only decoy `UnlockedVault` with a fresh random 16-byte salt.
    /// Never writes any file to disk.
    public static func makeDecoyVault(passcode: String,
                                      items: [DecoyItem],
                                      kdf: KDFParams = .standard()) throws -> UnlockedVault {
        guard !passcode.isEmpty else { throw DuressError.emptyPasscode }
        guard items.count <= DuressConfig.maxDecoyItems else {
            throw DuressError.tooManyDecoyItems(limit: DuressConfig.maxDecoyItems)
        }
        var freshKDF = kdf
        freshKDF.salt = randomBytes(saltBytes)
        try validateKDF(freshKDF)

        let vault = try UnlockedVault.create(password: passcode, kdf: freshKDF)
        for item in items {
            vault.add(item.credentialDraft)
        }
        return vault
    }

    /// Constant-time comparison for equal-length, non-empty byte buffers.
    public static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return false }
        var diff: UInt8 = 0
        lhs.withUnsafeBytes { (a: UnsafeRawBufferPointer) in
            rhs.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                for index in 0..<a.count {
                    diff |= a[index] ^ b[index]
                }
            }
        }
        return diff == 0
    }

    private static func computeVerifier(passcode: String, vaultID: UUID, kdf: KDFParams) throws -> Data {
        let derived = try kdf.deriveKey(password: passcode)
        var rawKey = [UInt8](derived.rawData)
        defer {
            rawKey.withUnsafeMutableBytes { buf in
                if let base = buf.baseAddress { _ = memset_s(base, buf.count, 0, buf.count) }
            }
        }
        let message = Data("vaultkeep.duress-verifier.v1|\(vaultID.uuidString)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: rawKey))
        return Data(mac)
    }

    private static func zeroize(_ data: inout Data) {
        data.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) in
            if let base = buf.baseAddress {
                _ = memset_s(base, buf.count, 0, buf.count)
            }
        }
    }
}
