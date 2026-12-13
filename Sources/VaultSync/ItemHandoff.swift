import CryptoKit
import Foundation
import Synchronization
import VaultCore

/// Mode of an encrypted single-item handoff envelope.
public enum HandoffMode: String, Codable, Equatable, Sendable {
    /// Authenticated with an existing 32-byte `PairedDevice.pairingKey`.
    case pairedDevice = "paired-device"
    /// Receiver-initiated ephemeral X25519 key agreement with a 6-digit SAS confirmation code.
    case ephemeralX25519 = "ephemeral-x25519"
}

/// Errors thrown while encoding, sealing, decoding, or opening an encrypted item handoff.
public enum ItemHandoffError: Error, Equatable, LocalizedError, Sendable {
    case payloadTooLarge
    case offerTooLarge
    case invalidFormat
    case unsupportedVersion(Int)
    case modeMismatch
    case invalidKey
    case invalidNonce
    case selfRecipientNotAllowed
    case unknownSender
    case recipientMismatch
    case expired
    case sessionConsumed
    case replayDetected
    case authenticationFailed

    public var errorDescription: String? {
        switch self {
        case .payloadTooLarge:
            "The encrypted handoff payload exceeds the 64 KiB size limit."
        case .offerTooLarge:
            "The receive code exceeds the 2 KiB size limit."
        case .invalidFormat:
            "That is not a valid VaultKeep encrypted handoff payload."
        case .unsupportedVersion(let version):
            "This encrypted handoff uses an unsupported version (\(version)). Update VaultKeep."
        case .modeMismatch:
            "This handoff payload does not match the selected receive mode."
        case .invalidKey:
            "The handoff contains an invalid cryptographic key."
        case .invalidNonce:
            "The handoff contains an invalid nonce."
        case .selfRecipientNotAllowed:
            "A device cannot create a paired-device handoff addressed to itself."
        case .unknownSender:
            "This handoff was sent by a device that is not paired with this device."
        case .recipientMismatch:
            "This handoff was encrypted for a different device or receive session."
        case .expired:
            "This handoff has expired. Ask the sender to generate a fresh one."
        case .sessionConsumed:
            "This receive session has already been used or cancelled. Start a new receive code."
        case .replayDetected:
            "This handoff has already been received and cannot be replayed."
        case .authenticationFailed:
            "The handoff could not be decrypted or verified. Check that you used the right device or code."
        }
    }
}

/// Single-credential handoff payload. Explicitly omits `passwordHistory` and internal sync metadata.
public struct HandoffDraft: Codable, Equatable, Sendable {
    public var title: String
    public var username: String
    public var password: String
    public var urls: [String]
    public var totpSecret: String
    public var notes: String
    public var customFields: [CustomField]
    public var tags: [String]

    public init(
        title: String = "",
        username: String = "",
        password: String = "",
        urls: [String] = [],
        totpSecret: String = "",
        notes: String = "",
        customFields: [CustomField] = [],
        tags: [String] = []
    ) {
        self.title = title
        self.username = username
        self.password = password
        self.urls = urls
        self.totpSecret = totpSecret
        self.notes = notes
        self.customFields = customFields
        self.tags = tags
    }

    /// Creates a handoff payload from a stored `Credential`, omitting `passwordHistory`.
    public init(_ credential: Credential) {
        self.init(
            title: credential.title.value,
            username: credential.username.value,
            password: credential.password.value,
            urls: credential.urls.value,
            totpSecret: credential.totpSecret.value,
            notes: credential.notes.value,
            customFields: credential.customFields.value,
            tags: credential.tags.value
        )
    }

    public init(_ draft: CredentialDraft) {
        self.init(
            title: draft.title,
            username: draft.username,
            password: draft.password,
            urls: draft.urls,
            totpSecret: draft.totpSecret,
            notes: draft.notes,
            customFields: draft.customFields,
            tags: draft.tags
        )
    }

    /// Converts back to a `CredentialDraft` ready for validation and insertion into the vault.
    public var credentialDraft: CredentialDraft {
        CredentialDraft(
            title: title,
            urls: urls,
            username: username,
            password: password,
            notes: notes,
            totpSecret: totpSecret,
            customFields: customFields,
            tags: tags,
            favorite: false
        )
    }
}

/// Receiver-published ephemeral public key offer (`vaultkeep-rx:<base64url>`).
public struct HandoffReceiverOffer: Codable, Equatable, Sendable {
    public var version: Int
    public var recipientName: String
    public var recipientPublicKey: Data
    public var receiverNonce: Data
    public var expiresAt: Int64

    enum CodingKeys: String, CodingKey {
        case version = "v"
        case recipientName = "n"
        case recipientPublicKey = "pk"
        case receiverNonce = "rn"
        case expiresAt = "exp"
    }

    public init(
        version: Int = ItemHandoff.version,
        recipientName: String,
        recipientPublicKey: Data,
        receiverNonce: Data,
        expiresAt: Int64
    ) {
        self.version = version
        self.recipientName = recipientName
        self.recipientPublicKey = recipientPublicKey
        self.receiverNonce = receiverNonce
        self.expiresAt = expiresAt
    }

    public var expirationDate: Date {
        Date(timeIntervalSince1970: TimeInterval(expiresAt))
    }

    public func isExpired(at now: Date = Date()) -> Bool {
        expiresAt <= 0 || now >= expirationDate
    }

    /// Encodes as `vaultkeep-rx:<base64url>` JSON, enforcing `ItemHandoff.maxOfferBytes`.
    public func encodedString() throws -> String {
        let json = try ItemHandoff.canonicalEncoder.encode(self)
        let encoded = ItemHandoff.offerScheme + json.base64URLEncodedString()
        guard encoded.utf8.count <= ItemHandoff.maxOfferBytes else {
            throw ItemHandoffError.offerTooLarge
        }
        return encoded
    }

    /// Parses and validates a `vaultkeep-rx:<base64url>` offer before any key agreement.
    public static func decode(from text: String, now: Date = Date()) throws -> HandoffReceiverOffer {
        guard text.utf8.count <= ItemHandoff.maxOfferBytes else {
            throw ItemHandoffError.offerTooLarge
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= ItemHandoff.maxOfferBytes else {
            throw ItemHandoffError.offerTooLarge
        }
        guard trimmed.hasPrefix(ItemHandoff.offerScheme) else {
            throw ItemHandoffError.invalidFormat
        }
        let body = String(trimmed.dropFirst(ItemHandoff.offerScheme.count))
        guard !body.isEmpty, let json = Data(base64URL: body), json.count <= ItemHandoff.maxOfferBytes else {
            throw ItemHandoffError.invalidFormat
        }
        let offer: HandoffReceiverOffer
        do {
            offer = try JSONDecoder().decode(HandoffReceiverOffer.self, from: json)
        } catch {
            throw ItemHandoffError.invalidFormat
        }
        try offer.validate(at: now)
        return offer
    }

    func validate(at now: Date) throws {
        guard version == ItemHandoff.version else {
            throw ItemHandoffError.unsupportedVersion(version)
        }
        guard recipientPublicKey.count == 32 else {
            throw ItemHandoffError.invalidKey
        }
        guard receiverNonce.count == 16 else {
            throw ItemHandoffError.invalidNonce
        }
        try ItemHandoff.validateX25519PublicKey(recipientPublicKey)
        guard !isExpired(at: now) else {
            throw ItemHandoffError.expired
        }
    }
}

/// Ephemeral RAM-only receiver session for X25519 item handoff.
///
/// The private key is never persisted, zeroized with `memset_s` on consumption, invalidation, and `deinit`,
/// and consumed ONLY AFTER AEAD verification succeeds so tampered attempts cannot burn a live session.
public final class HandoffReceiverSession: Sendable {
    private struct State {
        var privateKeyBytes: [UInt8]
        var consumed: Bool
        var invalidated: Bool
    }

    public let offer: HandoffReceiverOffer
    private let state: Mutex<State>

    public init(recipientName: String, ttl: TimeInterval = ItemHandoff.defaultTTL, now: Date = Date()) {
        let clampedTTL = ItemHandoff.clampTTL(ttl)
        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = privateKey.publicKey.rawRepresentation
        let nonce = ItemHandoff.randomBytes(16)
        let expiresAt = ItemHandoff.expirationTimestamp(from: now, ttl: clampedTTL)
        let sanitizedName = String(recipientName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        self.offer = HandoffReceiverOffer(
            version: ItemHandoff.version,
            recipientName: sanitizedName.isEmpty ? "VaultKeep Device" : sanitizedName,
            recipientPublicKey: publicKey,
            receiverNonce: nonce,
            expiresAt: expiresAt
        )
        self.state = Mutex(State(
            privateKeyBytes: Array(privateKey.rawRepresentation),
            consumed: false,
            invalidated: false
        ))
    }

    deinit {
        invalidate()
    }

    public var isConsumed: Bool {
        state.withLock { $0.consumed }
    }

    public var isActive: Bool {
        state.withLock { !$0.consumed && !$0.invalidated && $0.privateKeyBytes.count == 32 }
    }

    public func isExpired(at now: Date = Date()) -> Bool {
        offer.isExpired(at: now)
    }

    /// Invalidates the session immediately and zeroizes its ephemeral private key.
    public func invalidate() {
        state.withLock { s in
            s.invalidated = true
            ItemHandoff.zeroize(&s.privateKeyBytes)
            s.privateKeyBytes.removeAll(keepingCapacity: false)
        }
    }

    /// Runs `body` while holding the session lock. Marks the session consumed and zeroizes its private key
    /// ONLY if `body` completes without throwing.
    fileprivate func openAndConsumeIfValid<T>(
        at now: Date,
        _ body: ([UInt8]) throws -> T
    ) throws -> T {
        try state.withLock { s in
            guard !s.consumed && !s.invalidated && s.privateKeyBytes.count == 32 else {
                throw ItemHandoffError.sessionConsumed
            }
            guard !offer.isExpired(at: now) else {
                throw ItemHandoffError.expired
            }
            let result = try body(s.privateKeyBytes)
            s.consumed = true
            ItemHandoff.zeroize(&s.privateKeyBytes)
            s.privateKeyBytes.removeAll(keepingCapacity: false)
            return result
        }
    }
}

/// Encrypted single-item envelope serialized as `.vkhandoff` JSON or `vaultkeep-item:<base64url>`.
public struct HandoffEnvelope: Codable, Equatable, Sendable {
    public var version: Int
    public var mode: HandoffMode
    public var senderID: UUID?
    public var recipientID: UUID?
    public var senderPublicKey: Data?
    public var recipientPublicKey: Data?
    public var receiverNonce: Data?
    public var nonce: Data
    public var expiresAt: Int64
    public var sealed: Data

    enum CodingKeys: String, CodingKey {
        case version = "v"
        case mode = "m"
        case senderID = "sid"
        case recipientID = "rid"
        case senderPublicKey = "spk"
        case recipientPublicKey = "rpk"
        case receiverNonce = "rn"
        case nonce = "n"
        case expiresAt = "exp"
        case sealed = "ct"
    }

    public init(
        version: Int = ItemHandoff.version,
        mode: HandoffMode,
        senderID: UUID? = nil,
        recipientID: UUID? = nil,
        senderPublicKey: Data? = nil,
        recipientPublicKey: Data? = nil,
        receiverNonce: Data? = nil,
        nonce: Data,
        expiresAt: Int64,
        sealed: Data
    ) {
        self.version = version
        self.mode = mode
        self.senderID = senderID
        self.recipientID = recipientID
        self.senderPublicKey = senderPublicKey
        self.recipientPublicKey = recipientPublicKey
        self.receiverNonce = receiverNonce
        self.nonce = nonce
        self.expiresAt = expiresAt
        self.sealed = sealed
    }

    public var expirationDate: Date {
        Date(timeIntervalSince1970: TimeInterval(expiresAt))
    }

    public func isExpired(at now: Date = Date()) -> Bool {
        expiresAt <= 0 || now >= expirationDate
    }

    /// Serializes as canonical `.vkhandoff` JSON bytes, enforcing `ItemHandoff.maxPayloadBytes`.
    public func encodedJSONData() throws -> Data {
        let data = try ItemHandoff.canonicalEncoder.encode(self)
        guard data.count <= ItemHandoff.maxPayloadBytes else {
            throw ItemHandoffError.payloadTooLarge
        }
        return data
    }

    /// Serializes as `vaultkeep-item:<base64url>`, enforcing `ItemHandoff.maxPayloadBytes`.
    public func encodedString() throws -> String {
        let data = try encodedJSONData()
        let encoded = ItemHandoff.itemScheme + data.base64URLEncodedString()
        guard encoded.utf8.count <= ItemHandoff.maxPayloadBytes else {
            throw ItemHandoffError.payloadTooLarge
        }
        return encoded
    }

    /// Decodes a `.vkhandoff` JSON payload or UTF-8 `vaultkeep-item:` text, enforcing `maxPayloadBytes` first.
    public static func decode(from data: Data) throws -> HandoffEnvelope {
        guard data.count <= ItemHandoff.maxPayloadBytes else {
            throw ItemHandoffError.payloadTooLarge
        }
        if let text = String(data: data, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix(ItemHandoff.itemScheme) {
                return try decode(from: trimmed)
            }
        }
        let envelope: HandoffEnvelope
        do {
            envelope = try JSONDecoder().decode(HandoffEnvelope.self, from: data)
        } catch {
            throw ItemHandoffError.invalidFormat
        }
        try envelope.validateHeaderStructure()
        return envelope
    }

    /// Decodes a `vaultkeep-item:<base64url>` string or raw `.vkhandoff` JSON text, enforcing `maxPayloadBytes` first.
    public static func decode(from text: String) throws -> HandoffEnvelope {
        guard text.utf8.count <= ItemHandoff.maxPayloadBytes else {
            throw ItemHandoffError.payloadTooLarge
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= ItemHandoff.maxPayloadBytes else {
            throw ItemHandoffError.payloadTooLarge
        }
        let jsonData: Data
        if trimmed.hasPrefix(ItemHandoff.itemScheme) {
            let body = String(trimmed.dropFirst(ItemHandoff.itemScheme.count))
            guard !body.isEmpty, let decoded = Data(base64URL: body), decoded.count <= ItemHandoff.maxPayloadBytes else {
                throw ItemHandoffError.invalidFormat
            }
            jsonData = decoded
        } else if trimmed.hasPrefix("{") {
            jsonData = Data(trimmed.utf8)
        } else {
            throw ItemHandoffError.invalidFormat
        }
        let envelope: HandoffEnvelope
        do {
            envelope = try JSONDecoder().decode(HandoffEnvelope.self, from: jsonData)
        } catch {
            throw ItemHandoffError.invalidFormat
        }
        try envelope.validateHeaderStructure()
        return envelope
    }

    func validateHeaderStructure() throws {
        guard version == ItemHandoff.version else {
            throw ItemHandoffError.unsupportedVersion(version)
        }
        guard nonce.count == 16 else {
            throw ItemHandoffError.invalidNonce
        }
        guard sealed.count >= 28 else {
            throw ItemHandoffError.invalidFormat
        }
        switch mode {
        case .pairedDevice:
            guard senderID != nil, recipientID != nil,
                  senderPublicKey == nil, recipientPublicKey == nil, receiverNonce == nil else {
                throw ItemHandoffError.invalidFormat
            }
        case .ephemeralX25519:
            guard senderID == nil, recipientID == nil,
                  let spk = senderPublicKey, let rpk = recipientPublicKey, let rn = receiverNonce else {
                throw ItemHandoffError.invalidFormat
            }
            guard spk.count == 32, rpk.count == 32 else {
                throw ItemHandoffError.invalidKey
            }
            guard rn.count == 16 else {
                throw ItemHandoffError.invalidNonce
            }
        }
    }
}

/// Output of sealing an item for an ephemeral receiver offer, including the 6-digit SAS verification code.
public struct SealedOfferHandoff: Equatable, Sendable {
    public var envelope: HandoffEnvelope
    /// 6-digit decimal verification code to compare visually between sender and receiver.
    public var verificationCode: String

    public init(envelope: HandoffEnvelope, verificationCode: String) {
        self.envelope = envelope
        self.verificationCode = verificationCode
    }
}

/// Verified and decrypted item handoff ready for user review before saving.
public struct OpenedHandoff: Equatable, Sendable {
    public var draft: HandoffDraft
    public var mode: HandoffMode
    public var senderName: String?
    public var senderID: UUID?
    /// 6-digit decimal SAS code in `.ephemeralX25519` mode; `nil` in `.pairedDevice` mode.
    public var verificationCode: String?
    public var expiresAt: Date

    public init(
        draft: HandoffDraft,
        mode: HandoffMode,
        senderName: String? = nil,
        senderID: UUID? = nil,
        verificationCode: String? = nil,
        expiresAt: Date
    ) {
        self.draft = draft
        self.mode = mode
        self.senderName = senderName
        self.senderID = senderID
        self.verificationCode = verificationCode
        self.expiresAt = expiresAt
    }
}

/// Thread-safe, bounded, TTL-pruned replay cache populated ONLY AFTER AEAD verification succeeds.
public final class HandoffReplayCache: Sendable {
    public static let maxEntries = 512

    private struct Entry {
        var expiresAt: Date
        var insertedOrder: UInt64
    }

    private struct State {
        var entries: [Data: Entry] = [:]
        var nextOrder: UInt64 = 0
    }

    private let maxEntries: Int
    private let state = Mutex(State())

    public init(maxEntries: Int = HandoffReplayCache.maxEntries) {
        self.maxEntries = max(1, maxEntries)
    }

    public var count: Int {
        state.withLock { $0.entries.count }
    }

    public func pruneExpired(at now: Date = Date()) {
        state.withLock { s in
            s.entries = s.entries.filter { $0.value.expiresAt > now }
        }
    }

    public func clear() {
        state.withLock { s in
            s.entries.removeAll()
        }
    }

    /// Atomically prunes expired entries, checks whether `digest` was already seen, and records it if new.
    /// Must only be called AFTER AEAD authentication has succeeded.
    func recordIfNew(_ digest: Data, expiresAt: Date, at now: Date) throws {
        try state.withLock { s in
            s.entries = s.entries.filter { $0.value.expiresAt > now }
            if s.entries[digest] != nil {
                throw ItemHandoffError.replayDetected
            }
            if s.entries.count >= maxEntries,
               let victim = s.entries.min(by: { lhs, rhs in
                   if lhs.value.expiresAt != rhs.value.expiresAt {
                       return lhs.value.expiresAt < rhs.value.expiresAt
                   }
                   return lhs.value.insertedOrder < rhs.value.insertedOrder
               })?.key {
                s.entries.removeValue(forKey: victim)
            }
            s.nextOrder &+= 1
            s.entries[digest] = Entry(expiresAt: expiresAt, insertedOrder: s.nextOrder)
        }
    }
}

/// Dual-mode encrypted single-item handoff engine.
public enum ItemHandoff {
    public static let version = 1
    public static let maxPayloadBytes = 64 * 1024
    public static let maxOfferBytes = 2048
    public static let defaultTTL: TimeInterval = 300
    public static let minTTL: TimeInterval = 1
    public static let maxTTL: TimeInterval = 900
    public static let itemScheme = "vaultkeep-item:"
    public static let offerScheme = "vaultkeep-rx:"
    public static let fileExtension = "vkhandoff"

    private static let pairedHKDFInfo = Data("vaultkeep-handoff-paired-v1".utf8)
    private static let x25519HKDFInfo = Data("vaultkeep-handoff-x25519-v1".utf8)
    private static let sasHKDFInfo = Data("vaultkeep-handoff-sas-v1".utf8)

    private static let pairedAADDomain = Data("vaultkeep-handoff-aad-paired-v1".utf8)
    private static let x25519AADDomain = Data("vaultkeep-handoff-aad-x25519-v1".utf8)

    /// Canonical low-order Curve25519 u-coordinates (RFC 7748, after clearing bit 255).
    private static let lowOrderX25519Points: Set<[UInt8]> = [
        // 0
        [UInt8](repeating: 0x00, count: 32),
        // 1
        [0x01] + [UInt8](repeating: 0x00, count: 31),
        // 325606250916557431795983626356110631294008115727848805560023387167927233504
        [
            0xe0, 0xeb, 0x7a, 0x7c, 0x3b, 0x41, 0xb8, 0xae,
            0x16, 0x56, 0xe3, 0xfa, 0xf1, 0x9f, 0xc4, 0x6a,
            0xda, 0x09, 0x8d, 0xeb, 0x9c, 0x32, 0xb1, 0xfd,
            0x86, 0x62, 0x05, 0x16, 0x5f, 0x49, 0xb8, 0x00,
        ],
        // 39382357235489614581723060781553021112529911719440698176882885853963445705823
        [
            0x5f, 0x9c, 0x95, 0xbc, 0xa3, 0x50, 0x8c, 0x24,
            0xb1, 0xd0, 0xb1, 0x55, 0x9c, 0x83, 0xef, 0x5b,
            0x04, 0x44, 0x5c, 0xc4, 0x58, 0x1c, 0x8e, 0x86,
            0xd8, 0x22, 0x4e, 0xdd, 0xd0, 0x9f, 0x11, 0x57,
        ],
        // p - 1
        [0xec] + [UInt8](repeating: 0xff, count: 30) + [0x7f],
        // p
        [0xed] + [UInt8](repeating: 0xff, count: 30) + [0x7f],
        // p + 1
        [0xee] + [UInt8](repeating: 0xff, count: 30) + [0x7f],
    ]

    static var canonicalEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    // MARK: - Mode 1: Paired-Device Key

    /// Seals a single item for an already-paired device using its 32-byte `pairingKey`.
    public static func sealForPairedDevice(
        _ draft: HandoffDraft,
        from senderID: UUID,
        to recipient: PairedDevice,
        ttl: TimeInterval = defaultTTL,
        now: Date = Date()
    ) throws -> HandoffEnvelope {
        guard senderID != recipient.id else {
            throw ItemHandoffError.selfRecipientNotAllowed
        }
        guard recipient.pairingKey.count == 32 else {
            throw ItemHandoffError.invalidKey
        }
        let clampedTTL = clampTTL(ttl)
        let expiresAt = expirationTimestamp(from: now, ttl: clampedTTL)
        let nonce = randomBytes(16)
        let aad = pairedAAD(
            version: version,
            mode: .pairedDevice,
            senderID: senderID,
            recipientID: recipient.id,
            expiresAt: expiresAt,
            nonce: nonce
        )

        var keyBytes = Array(recipient.pairingKey)
        defer { zeroize(&keyBytes) }
        let derivedKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: keyBytes),
            salt: nonce,
            info: pairedHKDFInfo,
            outputByteCount: 32
        )

        var plaintext = try canonicalEncoder.encode(draft)
        defer { zeroize(&plaintext) }
        guard plaintext.count <= maxPayloadBytes else {
            throw ItemHandoffError.payloadTooLarge
        }

        guard let combined = try AES.GCM.seal(plaintext, using: derivedKey, authenticating: aad).combined else {
            throw ItemHandoffError.authenticationFailed
        }

        let envelope = HandoffEnvelope(
            version: version,
            mode: .pairedDevice,
            senderID: senderID,
            recipientID: recipient.id,
            nonce: nonce,
            expiresAt: expiresAt,
            sealed: combined
        )
        _ = try envelope.encodedJSONData()
        return envelope
    }

    /// Opens and verifies a `.pairedDevice` envelope. Updates `replayCache` ONLY AFTER AEAD succeeds.
    public static func openPairedDevice(
        _ envelope: HandoffEnvelope,
        localDeviceID: UUID,
        pairedDevices: [PairedDevice],
        replayCache: HandoffReplayCache? = nil,
        now: Date = Date()
    ) throws -> OpenedHandoff {
        try envelope.validateHeaderStructure()
        guard envelope.mode == .pairedDevice else {
            throw ItemHandoffError.modeMismatch
        }
        guard let senderID = envelope.senderID, let recipientID = envelope.recipientID else {
            throw ItemHandoffError.invalidFormat
        }
        guard senderID != recipientID else {
            throw ItemHandoffError.selfRecipientNotAllowed
        }
        guard recipientID == localDeviceID else {
            throw ItemHandoffError.recipientMismatch
        }
        guard !envelope.isExpired(at: now) else {
            throw ItemHandoffError.expired
        }
        guard let sender = pairedDevices.first(where: { $0.id == senderID }) else {
            throw ItemHandoffError.unknownSender
        }
        guard sender.pairingKey.count == 32 else {
            throw ItemHandoffError.invalidKey
        }

        let aad = pairedAAD(
            version: envelope.version,
            mode: envelope.mode,
            senderID: senderID,
            recipientID: recipientID,
            expiresAt: envelope.expiresAt,
            nonce: envelope.nonce
        )

        var keyBytes = Array(sender.pairingKey)
        defer { zeroize(&keyBytes) }
        let derivedKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: keyBytes),
            salt: envelope.nonce,
            info: pairedHKDFInfo,
            outputByteCount: 32
        )

        var plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(combined: envelope.sealed)
            plaintext = try AES.GCM.open(box, using: derivedKey, authenticating: aad)
        } catch {
            throw ItemHandoffError.authenticationFailed
        }
        defer { zeroize(&plaintext) }

        let draft: HandoffDraft
        do {
            draft = try JSONDecoder().decode(HandoffDraft.self, from: plaintext)
        } catch {
            throw ItemHandoffError.invalidFormat
        }

        // Populate replay cache ONLY AFTER AEAD verification and payload decode succeed.
        if let replayCache {
            let digest = replayDigest(forAAD: aad)
            try replayCache.recordIfNew(digest, expiresAt: envelope.expirationDate, at: now)
        }

        return OpenedHandoff(
            draft: draft,
            mode: .pairedDevice,
            senderName: sender.name,
            senderID: sender.id,
            verificationCode: nil,
            expiresAt: envelope.expirationDate
        )
    }

    // MARK: - Mode 2: Receiver-Initiated Ephemeral X25519 + 6-Digit SAS

    /// Seals a single item for a receiver's ephemeral X25519 offer and returns the envelope + 6-digit SAS code.
    public static func sealForOffer(
        _ draft: HandoffDraft,
        offer: HandoffReceiverOffer,
        ttl: TimeInterval = defaultTTL,
        now: Date = Date()
    ) throws -> SealedOfferHandoff {
        try offer.validate(at: now)
        let clampedTTL = clampTTL(ttl)
        let requestedExpiry = expirationTimestamp(from: now, ttl: clampedTTL)
        let expiresAt = min(offer.expiresAt, requestedExpiry)
        guard Date(timeIntervalSince1970: TimeInterval(expiresAt)) > now else {
            throw ItemHandoffError.expired
        }

        let receiverPublicKey = try validateX25519PublicKey(offer.recipientPublicKey)
        let senderPrivateKey = Curve25519.KeyAgreement.PrivateKey()
        let senderPublicKeyData = senderPrivateKey.publicKey.rawRepresentation
        let senderNonce = randomBytes(16)

        let sharedSecret: SharedSecret
        do {
            sharedSecret = try senderPrivateKey.sharedSecretFromKeyAgreement(with: receiverPublicKey)
        } catch {
            throw ItemHandoffError.invalidKey
        }

        var salt = x25519Salt(
            receiverNonce: offer.receiverNonce,
            senderNonce: senderNonce,
            senderPublicKey: senderPublicKeyData,
            recipientPublicKey: offer.recipientPublicKey
        )
        defer { zeroize(&salt) }

        let aeadKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: x25519HKDFInfo,
            outputByteCount: 32
        )
        let verificationCode = deriveSixDigitSAS(sharedSecret: sharedSecret, salt: salt)

        let aad = x25519AAD(
            version: version,
            mode: .ephemeralX25519,
            senderPublicKey: senderPublicKeyData,
            recipientPublicKey: offer.recipientPublicKey,
            receiverNonce: offer.receiverNonce,
            senderNonce: senderNonce,
            expiresAt: expiresAt
        )

        var plaintext = try canonicalEncoder.encode(draft)
        defer { zeroize(&plaintext) }
        guard plaintext.count <= maxPayloadBytes else {
            throw ItemHandoffError.payloadTooLarge
        }

        guard let combined = try AES.GCM.seal(plaintext, using: aeadKey, authenticating: aad).combined else {
            throw ItemHandoffError.authenticationFailed
        }

        let envelope = HandoffEnvelope(
            version: version,
            mode: .ephemeralX25519,
            senderPublicKey: senderPublicKeyData,
            recipientPublicKey: offer.recipientPublicKey,
            receiverNonce: offer.receiverNonce,
            nonce: senderNonce,
            expiresAt: expiresAt,
            sealed: combined
        )
        _ = try envelope.encodedJSONData()
        return SealedOfferHandoff(envelope: envelope, verificationCode: verificationCode)
    }

    /// Opens and verifies an `.ephemeralX25519` envelope using the live `HandoffReceiverSession`.
    /// Consumes the session and populates `replayCache` ONLY AFTER AEAD verification succeeds.
    public static func openWithSession(
        _ envelope: HandoffEnvelope,
        session: HandoffReceiverSession,
        replayCache: HandoffReplayCache? = nil,
        now: Date = Date()
    ) throws -> OpenedHandoff {
        try envelope.validateHeaderStructure()
        guard envelope.mode == .ephemeralX25519 else {
            throw ItemHandoffError.modeMismatch
        }
        guard let senderPublicKeyData = envelope.senderPublicKey,
              let recipientPublicKeyData = envelope.recipientPublicKey,
              let receiverNonce = envelope.receiverNonce else {
            throw ItemHandoffError.invalidFormat
        }
        guard recipientPublicKeyData == session.offer.recipientPublicKey,
              receiverNonce == session.offer.receiverNonce else {
            throw ItemHandoffError.recipientMismatch
        }
        guard !envelope.isExpired(at: now) else {
            throw ItemHandoffError.expired
        }
        let senderPublicKey = try validateX25519PublicKey(senderPublicKeyData)

        let aad = x25519AAD(
            version: envelope.version,
            mode: envelope.mode,
            senderPublicKey: senderPublicKeyData,
            recipientPublicKey: recipientPublicKeyData,
            receiverNonce: receiverNonce,
            senderNonce: envelope.nonce,
            expiresAt: envelope.expiresAt
        )

        return try session.openAndConsumeIfValid(at: now) { privateKeyBytes in
            let receiverPrivateKey: Curve25519.KeyAgreement.PrivateKey
            let sharedSecret: SharedSecret
            do {
                receiverPrivateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKeyBytes)
                sharedSecret = try receiverPrivateKey.sharedSecretFromKeyAgreement(with: senderPublicKey)
            } catch {
                throw ItemHandoffError.invalidKey
            }

            var salt = x25519Salt(
                receiverNonce: receiverNonce,
                senderNonce: envelope.nonce,
                senderPublicKey: senderPublicKeyData,
                recipientPublicKey: recipientPublicKeyData
            )
            defer { zeroize(&salt) }

            let aeadKey = sharedSecret.hkdfDerivedSymmetricKey(
                using: SHA256.self,
                salt: salt,
                sharedInfo: x25519HKDFInfo,
                outputByteCount: 32
            )

            var plaintext: Data
            do {
                let box = try AES.GCM.SealedBox(combined: envelope.sealed)
                plaintext = try AES.GCM.open(box, using: aeadKey, authenticating: aad)
            } catch {
                throw ItemHandoffError.authenticationFailed
            }
            defer { zeroize(&plaintext) }

            let draft: HandoffDraft
            do {
                draft = try JSONDecoder().decode(HandoffDraft.self, from: plaintext)
            } catch {
                throw ItemHandoffError.invalidFormat
            }

            // Populate replay cache ONLY AFTER AEAD verification and payload decode succeed.
            if let replayCache {
                let digest = replayDigest(forAAD: aad)
                try replayCache.recordIfNew(digest, expiresAt: envelope.expirationDate, at: now)
            }

            let verificationCode = deriveSixDigitSAS(sharedSecret: sharedSecret, salt: salt)
            return OpenedHandoff(
                draft: draft,
                mode: .ephemeralX25519,
                senderName: nil,
                senderID: nil,
                verificationCode: verificationCode,
                expiresAt: envelope.expirationDate
            )
        }
    }

    // MARK: - Helpers

    static func clampTTL(_ ttl: TimeInterval) -> TimeInterval {
        guard ttl.isFinite else { return defaultTTL }
        return min(max(ttl, minTTL), maxTTL)
    }

    static func expirationTimestamp(from now: Date, ttl: TimeInterval) -> Int64 {
        let base = Int64(now.timeIntervalSince1970.rounded(.down))
        let delta = max(Int64(minTTL), Int64(ttl.rounded()))
        return base + delta
    }

    static func randomBytes(_ count: Int) -> Data {
        SymmetricKey(size: SymmetricKeySize(bitCount: count * 8)).rawData
    }

    @discardableResult
    static func validateX25519PublicKey(_ raw: Data) throws -> Curve25519.KeyAgreement.PublicKey {
        guard raw.count == 32 else {
            throw ItemHandoffError.invalidKey
        }
        var masked = Array(raw)
        masked[31] &= 0x7F
        guard !lowOrderX25519Points.contains(masked) else {
            throw ItemHandoffError.invalidKey
        }
        do {
            return try Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw)
        } catch {
            throw ItemHandoffError.invalidKey
        }
    }

    private static func pairedAAD(
        version: Int,
        mode: HandoffMode,
        senderID: UUID,
        recipientID: UUID,
        expiresAt: Int64,
        nonce: Data
    ) -> Data {
        var aad = Data()
        aad.append(pairedAADDomain)
        aad.append(0x00)
        aad.appendBigEndian(UInt32(version))
        appendLengthPrefixedUTF8(mode.rawValue, to: &aad)
        withUnsafeBytes(of: senderID.uuid) { aad.append(contentsOf: $0) }
        withUnsafeBytes(of: recipientID.uuid) { aad.append(contentsOf: $0) }
        aad.appendBigEndian(expiresAt)
        aad.append(nonce)
        return aad
    }

    private static func x25519AAD(
        version: Int,
        mode: HandoffMode,
        senderPublicKey: Data,
        recipientPublicKey: Data,
        receiverNonce: Data,
        senderNonce: Data,
        expiresAt: Int64
    ) -> Data {
        var aad = Data()
        aad.append(x25519AADDomain)
        aad.append(0x00)
        aad.appendBigEndian(UInt32(version))
        appendLengthPrefixedUTF8(mode.rawValue, to: &aad)
        aad.append(senderPublicKey)
        aad.append(recipientPublicKey)
        aad.append(receiverNonce)
        aad.append(senderNonce)
        aad.appendBigEndian(expiresAt)
        return aad
    }

    private static func x25519Salt(
        receiverNonce: Data,
        senderNonce: Data,
        senderPublicKey: Data,
        recipientPublicKey: Data
    ) -> Data {
        var salt = Data(capacity: 96)
        salt.append(receiverNonce)
        salt.append(senderNonce)
        salt.append(senderPublicKey)
        salt.append(recipientPublicKey)
        return salt
    }

    private static func deriveSixDigitSAS(sharedSecret: SharedSecret, salt: Data) -> String {
        let sasKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: sasHKDFInfo,
            outputByteCount: 8
        )
        var sasBytes = sasKey.withUnsafeBytes { Array($0) }
        defer { zeroize(&sasBytes) }
        var value: UInt64 = 0
        for byte in sasBytes {
            value = (value << 8) | UInt64(byte)
        }
        let code = value % 1_000_000
        return String(format: "%06llu", code)
    }

    private static func replayDigest(forAAD aad: Data) -> Data {
        Data(SHA256.hash(data: aad))
    }

    private static func appendLengthPrefixedUTF8(_ string: String, to data: inout Data) {
        let bytes = Data(string.utf8)
        data.appendBigEndian(UInt32(bytes.count))
        data.append(bytes)
    }

    static func zeroize(_ bytes: inout [UInt8]) {
        guard !bytes.isEmpty else { return }
        bytes.withUnsafeMutableBytes { buf in
            if let base = buf.baseAddress {
                _ = memset_s(base, buf.count, 0, buf.count)
            }
        }
    }

    static func zeroize(_ data: inout Data) {
        guard !data.isEmpty else { return }
        data.withUnsafeMutableBytes { buf in
            if let base = buf.baseAddress {
                _ = memset_s(base, buf.count, 0, buf.count)
            }
        }
    }
}
