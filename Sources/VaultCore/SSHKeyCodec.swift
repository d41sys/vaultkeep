import CryptoKit
import Foundation

/// Errors thrown when encoding, decoding, validating, or signing with SSH keys.
public enum SSHKeyError: Error, Equatable, Sendable {
    case invalidPEM
    case encryptedKeyUnsupported
    case unsupportedKeyType(String)
    case invalidFormat(String)
    case mismatchedPublicKey
    case invalidPadding
    case trailingData
    case invalidPublicKey
    case invalidPrivateKey
    case commentContainsNewline
}

// MARK: - SSH Binary Wire Helpers (RFC 4251)

/// Big-endian SSH wire encoder (`uint32`, `string`, raw bytes).
internal struct SSHWireWriter {
    private(set) var bytes: [UInt8] = []

    init(capacity: Int = 128) {
        bytes.reserveCapacity(capacity)
    }

    mutating func writeByte(_ value: UInt8) {
        bytes.append(value)
    }

    mutating func writeRaw(_ data: Data) {
        bytes.append(contentsOf: data)
    }

    mutating func writeRaw(_ slice: [UInt8]) {
        bytes.append(contentsOf: slice)
    }

    mutating func writeUInt32(_ value: UInt32) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { bytes.append(contentsOf: $0) }
    }

    mutating func writeString(_ data: Data) {
        writeUInt32(UInt32(data.count))
        bytes.append(contentsOf: data)
    }

    mutating func writeString(_ slice: [UInt8]) {
        writeUInt32(UInt32(slice.count))
        bytes.append(contentsOf: slice)
    }

    mutating func writeUTF8String(_ string: String) {
        let utf8 = Array(string.utf8)
        writeUInt32(UInt32(utf8.count))
        bytes.append(contentsOf: utf8)
    }

    var data: Data { Data(bytes) }

    mutating func zeroize() {
        sshZeroize(&bytes)
    }
}

/// Overflow-safe big-endian SSH wire decoder.
internal struct SSHWireReader {
    private let bytes: [UInt8]
    private(set) var offset: Int = 0

    init(_ data: Data) {
        self.bytes = Array(data)
    }

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var remaining: Int {
        bytes.count - offset
    }

    mutating func readByte() throws(SSHKeyError) -> UInt8 {
        guard remaining >= 1 else { throw .invalidFormat("unexpected end of buffer") }
        let value = bytes[offset]
        offset += 1
        return value
    }

    mutating func readUInt32() throws(SSHKeyError) -> UInt32 {
        guard remaining >= 4 else { throw .invalidFormat("truncated uint32") }
        let b0 = UInt32(bytes[offset]) << 24
        let b1 = UInt32(bytes[offset + 1]) << 16
        let b2 = UInt32(bytes[offset + 2]) << 8
        let b3 = UInt32(bytes[offset + 3])
        offset += 4
        return b0 | b1 | b2 | b3
    }

    mutating func readRawBytes(count: Int) throws(SSHKeyError) -> [UInt8] {
        guard count >= 0, count <= remaining else {
            throw .invalidFormat("length exceeds remaining bytes")
        }
        let slice = Array(bytes[offset..<(offset + count)])
        offset += count
        return slice
    }

    mutating func readStringBytes() throws(SSHKeyError) -> [UInt8] {
        let lengthU32 = try readUInt32()
        guard let count = Int(exactly: lengthU32), count <= remaining else {
            throw .invalidFormat("string length exceeds remaining bytes")
        }
        let slice = Array(bytes[offset..<(offset + count)])
        offset += count
        return slice
    }

    mutating func readStringData() throws(SSHKeyError) -> Data {
        Data(try readStringBytes())
    }

    mutating func readUTF8String() throws(SSHKeyError) -> String {
        let raw = try readStringBytes()
        guard let str = String(bytes: raw, encoding: .utf8) else {
            throw .invalidFormat("invalid UTF-8 string")
        }
        return str
    }

    func assertAtEnd() throws(SSHKeyError) {
        guard remaining == 0 else { throw .trailingData }
    }
}

/// Zeroizes an in-memory byte buffer using `memset_s` so the compiler cannot optimize it away.
@inline(never)
internal func sshZeroize(_ bytes: inout [UInt8]) {
    bytes.withUnsafeMutableBytes { buf in
        guard let base = buf.baseAddress, buf.count > 0 else { return }
        _ = memset_s(base, buf.count, 0, buf.count)
    }
}

// MARK: - Public Key

/// An `ssh-ed25519` public key with its OpenSSH wire blob, authorized_keys line, and SHA-256 fingerprint.
public struct SSHPublicKey: Equatable, Hashable, Sendable {
    public static let ed25519Algorithm = "ssh-ed25519"

    public let algorithm: String
    /// Raw 32-byte Ed25519 public key.
    public let rawPublicKey: Data
    /// OpenSSH public key wire blob: `string "ssh-ed25519" || string pub32` (51 bytes).
    public let wireBlob: Data
    public let comment: String

    public init(rawPublicKey: Data, comment: String = "") throws(SSHKeyError) {
        guard rawPublicKey.count == 32 else { throw .invalidPublicKey }
        guard !comment.contains("\n"), !comment.contains("\r") else { throw .commentContainsNewline }
        // Validate the 32-byte key is accepted by CryptoKit as an Ed25519 public key.
        do {
            _ = try Curve25519.Signing.PublicKey(rawRepresentation: rawPublicKey)
        } catch {
            throw .invalidPublicKey
        }
        self.algorithm = Self.ed25519Algorithm
        self.rawPublicKey = rawPublicKey
        self.wireBlob = SSHKeyCodec.encodePublicKeyBlob(rawPublicKey: rawPublicKey)
        self.comment = comment
    }

    /// Standard OpenSSH fingerprint: `SHA256:<base64-without-padding>`.
    public var fingerprintSHA256: String {
        let digest = Data(SHA256.hash(data: wireBlob))
        let b64 = digest.base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:\(b64)"
    }

    /// Standard `authorized_keys` line (`ssh-ed25519 <base64>` or `ssh-ed25519 <base64> <comment>`).
    public var authorizedKeysLine: String {
        let b64 = wireBlob.base64EncodedString()
        let trimmedComment = comment.trimmingCharacters(in: .whitespaces)
        return trimmedComment.isEmpty ? "\(algorithm) \(b64)" : "\(algorithm) \(b64) \(trimmedComment)"
    }
}

// MARK: - Key Pair (Redacted Description)

/// An Ed25519 SSH key pair. `description` and `debugDescription` redact all private key material.
public struct SSHKeyPair: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let publicKey: SSHPublicKey
    /// 32-byte Ed25519 private key seed. Kept private; redacted in all string descriptions.
    private let seed32: Data

    internal init(publicKey: SSHPublicKey, seed32: Data) {
        self.publicKey = publicKey
        self.seed32 = seed32
    }

    public var description: String {
        "SSHKeyPair(algorithm: \(publicKey.algorithm), fingerprint: \(publicKey.fingerprintSHA256), privateKey: <redacted>)"
    }

    public var debugDescription: String {
        "SSHKeyPair(algorithm: \(publicKey.algorithm), fingerprint: \(publicKey.fingerprintSHA256), comment: \"\(publicKey.comment)\", privateKey: <redacted>)"
    }

    /// Encodes this key pair in unencrypted `openssh-key-v1` PEM format.
    public func encodePrivateKeyPEM() -> String {
        SSHKeyCodec.encodePrivateKeyPEM(seed32: seed32, publicKey: publicKey)
    }

    /// Signs `data` with Ed25519 and returns the OpenSSH signature wire blob (`string "ssh-ed25519" || string sig64`).
    public func signSSH(_ data: Data) throws(SSHKeyError) -> Data {
        var seedBytes = Array(seed32)
        defer { sshZeroize(&seedBytes) }
        let signingKey: Curve25519.Signing.PrivateKey
        do {
            signingKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seedBytes)
        } catch {
            throw .invalidPrivateKey
        }
        let rawSignature: Data
        do {
            rawSignature = try signingKey.signature(for: data)
        } catch {
            throw .invalidPrivateKey
        }
        return SSHKeyCodec.encodeSignatureBlob(rawSignature: rawSignature)
    }
}

// MARK: - Codec & Credential Mapping

/// Pure-Swift Ed25519 SSH key generation, OpenSSH `openssh-key-v1` PEM codec, and vault `Credential` mapping.
public enum SSHKeyCodec {
    public static let algorithmEd25519 = "ssh-ed25519"
    public static let pemHeader = "-----BEGIN OPENSSH PRIVATE KEY-----"
    public static let pemFooter = "-----END OPENSSH PRIVATE KEY-----"
    public static let maxPEMBytes = 64 * 1024

    // Vault Credential metadata constants (no Model.swift schema change required).
    public static let credentialTag = "ssh-key"
    public static let keyTypeFieldName = "SSH Key Type"
    public static let fingerprintFieldName = "SSH Fingerprint"
    public static let publicKeyFieldName = "SSH Public Key"
    public static let privateKeyFieldName = "SSH Private Key"

    private static let authMagic = Array("openssh-key-v1\0".utf8)
    private static let cipherBlockSize = 8

    // MARK: Key Generation

    /// Generates a fresh Ed25519 SSH key pair.
    public static func generateEd25519KeyPair(comment: String = "") throws(SSHKeyError) -> SSHKeyPair {
        guard !comment.contains("\n"), !comment.contains("\r") else { throw .commentContainsNewline }
        let key = Curve25519.Signing.PrivateKey()
        let pub = try SSHPublicKey(rawPublicKey: key.publicKey.rawRepresentation, comment: comment)
        return SSHKeyPair(publicKey: pub, seed32: key.rawRepresentation)
    }

    // MARK: Wire Encoders / Decoders

    /// Encodes `string "ssh-ed25519" || string pub32` (51 bytes).
    public static func encodePublicKeyBlob(rawPublicKey: Data) -> Data {
        var writer = SSHWireWriter(capacity: 51)
        writer.writeUTF8String(algorithmEd25519)
        writer.writeString(rawPublicKey)
        return writer.data
    }

    /// Parses an `ssh-ed25519` public key wire blob with strict length and trailing-byte checks.
    public static func parsePublicKeyBlob(_ blob: Data, comment: String = "") throws(SSHKeyError) -> SSHPublicKey {
        var reader = SSHWireReader(blob)
        let keyType = try reader.readUTF8String()
        guard keyType == algorithmEd25519 else { throw .unsupportedKeyType(keyType) }
        let pubBytes = try reader.readStringData()
        try reader.assertAtEnd()
        return try SSHPublicKey(rawPublicKey: pubBytes, comment: comment)
    }

    /// Encodes an OpenSSH Ed25519 signature blob: `string "ssh-ed25519" || string sig64`.
    public static func encodeSignatureBlob(rawSignature: Data) -> Data {
        var writer = SSHWireWriter(capacity: 4 + algorithmEd25519.utf8.count + 4 + rawSignature.count)
        writer.writeUTF8String(algorithmEd25519)
        writer.writeString(rawSignature)
        return writer.data
    }

    /// Parses an `authorized_keys` line (`ssh-ed25519 <base64> [comment]`).
    public static func parseAuthorizedKeysLine(_ line: String) throws(SSHKeyError) -> SSHPublicKey {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\n"), !trimmed.contains("\r") else {
            throw .invalidPublicKey
        }
        let parts = trimmed.split(maxSplits: 2, omittingEmptySubsequences: true) { $0 == " " || $0 == "\t" }
        guard parts.count >= 2 else { throw .invalidPublicKey }
        let keyType = String(parts[0])
        guard keyType == algorithmEd25519 else { throw .unsupportedKeyType(keyType) }
        guard let blob = Data(base64Encoded: String(parts[1])) else { throw .invalidPublicKey }
        let comment = parts.count >= 3 ? String(parts[2]) : ""
        return try parsePublicKeyBlob(blob, comment: comment)
    }

    // MARK: OpenSSH Private Key PEM (`openssh-key-v1`)

    /// Encodes an Ed25519 private key in unencrypted `openssh-key-v1` PEM format.
    internal static func encodePrivateKeyPEM(seed32: Data, publicKey: SSHPublicKey) -> String {
        var seedBytes = Array(seed32)
        var priv64 = [UInt8]()
        var privateBlock = SSHWireWriter(capacity: 160)
        var outer = SSHWireWriter(capacity: 280)
        defer {
            sshZeroize(&seedBytes)
            sshZeroize(&priv64)
            privateBlock.zeroize()
            outer.zeroize()
        }

        // Random 32-bit checkint written twice at the start of the private section.
        let checkint = UInt32.random(in: UInt32.min...UInt32.max)
        privateBlock.writeUInt32(checkint)
        privateBlock.writeUInt32(checkint)
        privateBlock.writeUTF8String(algorithmEd25519)
        privateBlock.writeString(publicKey.rawPublicKey)

        priv64.reserveCapacity(64)
        priv64.append(contentsOf: seedBytes)
        priv64.append(contentsOf: publicKey.rawPublicKey)
        privateBlock.writeString(priv64)
        privateBlock.writeUTF8String(publicKey.comment)

        // Canonical OpenSSH block padding: padLen = (8 - (len % 8)) % 8 with bytes 1...padLen.
        let padLen = (cipherBlockSize - (privateBlock.bytes.count % cipherBlockSize)) % cipherBlockSize
        if padLen > 0 {
            for i in 1...padLen {
                privateBlock.writeByte(UInt8(i))
            }
        }

        outer.writeRaw(authMagic)
        outer.writeUTF8String("none") // ciphername
        outer.writeUTF8String("none") // kdfname
        outer.writeString(Data())     // kdfoptions
        outer.writeUInt32(1)          // number of keys
        outer.writeString(publicKey.wireBlob)
        outer.writeString(privateBlock.bytes)

        let base64 = Data(outer.bytes).base64EncodedString()
        var lines: [String] = [pemHeader]
        var index = base64.startIndex
        while index < base64.endIndex {
            let next = base64.index(index, offsetBy: 70, limitedBy: base64.endIndex) ?? base64.endIndex
            lines.append(String(base64[index..<next]))
            index = next
        }
        lines.append(pemFooter)
        return lines.joined(separator: "\n") + "\n"
    }

    /// Strictly parses and validates an unencrypted `openssh-key-v1` Ed25519 private key PEM.
    ///
    /// Enforces:
    /// - Exact PEM header/footer framing and strict Base64 decoding (<= 64 KiB)
    /// - `openssh-key-v1\0` magic, `ciphername == "none"`, `kdfname == "none"`, empty `kdfoptions`, `nkeys == 1`
    /// - Canonical padding `padLen = (8 - (len % 8)) % 8` with bytes `1...padLen` and zero trailing bytes
    /// - Derived Ed25519 public key from `seed32` matches inner `pub32`, `priv64[32..<64]`, AND outer `publicKeyBlob`
    /// - Zeroization of transient private buffers via `memset_s` in `defer`
    public static func parsePrivateKeyPEM(_ pem: String) throws(SSHKeyError) -> SSHKeyPair {
        try withParsedPrivateKeyPEM(pem) { publicKey, seedBytes in
            SSHKeyPair(publicKey: publicKey, seed32: Data(seedBytes))
        }
    }

    /// Parses `privateKeyPEM`, verifies its public key matches `expectedPublicKeyBlob`, signs `data`,
    /// zeroizes all transient private material via `memset_s`, and returns the OpenSSH signature wire blob.
    public static func sign(data: Data, expectedPublicKeyBlob: Data, privateKeyPEM: String) throws(SSHKeyError) -> Data {
        try withParsedPrivateKeyPEM(privateKeyPEM) { (publicKey, seedBytes) throws(SSHKeyError) -> Data in
            guard publicKey.wireBlob == expectedPublicKeyBlob else {
                throw .mismatchedPublicKey
            }
            let signingKey: Curve25519.Signing.PrivateKey
            do {
                signingKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seedBytes)
            } catch {
                throw .invalidPrivateKey
            }
            let rawSignature: Data
            do {
                rawSignature = try signingKey.signature(for: data)
            } catch {
                throw .invalidPrivateKey
            }
            return encodeSignatureBlob(rawSignature: rawSignature)
        }
    }

    private static func withParsedPrivateKeyPEM<R>(
        _ pem: String,
        _ body: (SSHPublicKey, [UInt8]) throws(SSHKeyError) -> R
    ) throws(SSHKeyError) -> R {
        guard pem.utf8.count <= maxPEMBytes else { throw .invalidPEM }

        let trimmed = pem.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawLines = trimmed.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        guard rawLines.count >= 3,
              rawLines.first == pemHeader,
              rawLines.last == pemFooter else {
            throw .invalidPEM
        }

        let bodyLines = rawLines.dropFirst().dropLast()
        let base64Body = bodyLines.joined()
        guard !base64Body.isEmpty,
              base64Body.utf8.allSatisfy({ byte in
                  (byte >= 0x41 && byte <= 0x5A) // A-Z
                      || (byte >= 0x61 && byte <= 0x7A) // a-z
                      || (byte >= 0x30 && byte <= 0x39) // 0-9
                      || byte == 0x2B || byte == 0x2F || byte == 0x3D // + / =
              }),
              let decodedData = Data(base64Encoded: base64Body) else {
            throw .invalidPEM
        }

        var decodedBytes = Array(decodedData)
        var privateBlockBytes: [UInt8] = []
        var priv64Bytes: [UInt8] = []
        var seed32Bytes: [UInt8] = []
        defer {
            sshZeroize(&decodedBytes)
            sshZeroize(&privateBlockBytes)
            sshZeroize(&priv64Bytes)
            sshZeroize(&seed32Bytes)
        }

        var outerReader = SSHWireReader(decodedBytes)
        let magic = try outerReader.readRawBytes(count: authMagic.count)
        guard magic == authMagic else { throw .invalidFormat("missing openssh-key-v1 magic") }

        let cipherName = try outerReader.readUTF8String()
        let kdfName = try outerReader.readUTF8String()
        let kdfOptions = try outerReader.readStringBytes()
        guard cipherName == "none", kdfName == "none" else {
            throw .encryptedKeyUnsupported
        }
        guard kdfOptions.isEmpty else {
            throw .invalidFormat("non-empty kdfoptions for unencrypted key")
        }

        let numberOfKeys = try outerReader.readUInt32()
        guard numberOfKeys == 1 else {
            throw .invalidFormat("expected exactly 1 key, got \(numberOfKeys)")
        }

        let outerPubKeyBlob = try outerReader.readStringData()
        _ = try parsePublicKeyBlob(outerPubKeyBlob)

        privateBlockBytes = try outerReader.readStringBytes()
        try outerReader.assertAtEnd()

        var privReader = SSHWireReader(privateBlockBytes)
        let checkint1 = try privReader.readUInt32()
        let checkint2 = try privReader.readUInt32()
        guard checkint1 == checkint2 else {
            throw .invalidFormat("checkint mismatch")
        }

        let innerKeyType = try privReader.readUTF8String()
        guard innerKeyType == algorithmEd25519 else {
            throw .unsupportedKeyType(innerKeyType)
        }

        let innerPub32 = try privReader.readStringData()
        guard innerPub32.count == 32 else { throw .invalidPublicKey }

        priv64Bytes = try privReader.readStringBytes()
        guard priv64Bytes.count == 64 else { throw .invalidPrivateKey }

        let comment = try privReader.readUTF8String()
        guard !comment.contains("\n"), !comment.contains("\r") else {
            throw .commentContainsNewline
        }

        // Strict canonical padding: padLen = (8 - (len % 8)) % 8 with bytes 1...padLen and zero trailing bytes.
        let expectedPadLen = (cipherBlockSize - (privReader.offset % cipherBlockSize)) % cipherBlockSize
        if privReader.remaining > expectedPadLen {
            throw .trailingData
        }
        guard privReader.remaining == expectedPadLen else {
            throw .invalidPadding
        }
        let padBytes = try privReader.readRawBytes(count: expectedPadLen)
        for index in 0..<expectedPadLen {
            guard padBytes[index] == UInt8(index + 1) else {
                throw .invalidPadding
            }
        }
        try privReader.assertAtEnd()

        // Derive public key from seed32 and verify byte-equality against inner pub32, priv64[32..<64], AND outer blob.
        seed32Bytes = Array(priv64Bytes[0..<32])
        let privPub32 = Data(priv64Bytes[32..<64])
        let signingKey: Curve25519.Signing.PrivateKey
        do {
            signingKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed32Bytes)
        } catch {
            throw .invalidPrivateKey
        }
        let derivedPub32 = signingKey.publicKey.rawRepresentation
        let expectedOuterBlob = encodePublicKeyBlob(rawPublicKey: derivedPub32)
        guard derivedPub32 == innerPub32,
              derivedPub32 == privPub32,
              outerPubKeyBlob == expectedOuterBlob else {
            throw .mismatchedPublicKey
        }

        let publicKey = try SSHPublicKey(rawPublicKey: derivedPub32, comment: comment)
        return try body(publicKey, seed32Bytes)
    }

    // MARK: Vault Credential Mapping (Zero Model.swift Changes)

    /// Builds a `CredentialDraft` storing an SSH key pair using the `"ssh-key"` tag and secret private key custom field.
    public static func makeCredentialDraft(
        title: String,
        keyPair: SSHKeyPair,
        notes: String = "",
        extraTags: [String] = []
    ) -> CredentialDraft {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTitle = trimmedTitle.isEmpty
            ? (keyPair.publicKey.comment.isEmpty ? "SSH Key" : keyPair.publicKey.comment)
            : trimmedTitle

        var tags: [String] = [credentialTag]
        for tag in extraTags {
            let clean = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !tags.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) {
                tags.append(clean)
            }
        }

        let fields: [CustomField] = [
            CustomField(name: keyTypeFieldName, value: keyPair.publicKey.algorithm, isSecret: false),
            CustomField(name: fingerprintFieldName, value: keyPair.publicKey.fingerprintSHA256, isSecret: false),
            CustomField(name: publicKeyFieldName, value: keyPair.publicKey.authorizedKeysLine, isSecret: false),
            CustomField(name: privateKeyFieldName, value: keyPair.encodePrivateKeyPEM(), isSecret: true),
        ]

        return CredentialDraft(
            title: effectiveTitle,
            username: keyPair.publicKey.comment,
            password: "",
            notes: notes,
            customFields: fields,
            tags: tags
        )
    }

    /// Whether `credential` is tagged `"ssh-key"` and carries an OpenSSH private key custom field.
    public static func isSSHKeyCredential(_ credential: Credential) -> Bool {
        let hasTag = credential.tags.value.contains {
            $0.caseInsensitiveCompare(credentialTag) == .orderedSame
        }
        guard hasTag else { return false }
        return extractPrivateKeyPEM(from: credential) != nil
    }

    /// Extracts the OpenSSH private key PEM stored in `credential`'s custom fields, if present.
    public static func extractPrivateKeyPEM(from credential: Credential) -> String? {
        if let named = credential.customFields.value.first(where: {
            $0.name.caseInsensitiveCompare(privateKeyFieldName) == .orderedSame && !$0.value.isEmpty
        }) {
            return named.value
        }
        return credential.customFields.value.first(where: {
            $0.value.contains(pemHeader)
        })?.value
    }

    /// Extracts the `SSHPublicKey` metadata for an SSH key credential without needing to keep private bytes resident.
    /// Falls back to parsing the PEM if the public key custom field is missing.
    public static func extractPublicKey(from credential: Credential) -> SSHPublicKey? {
        guard isSSHKeyCredential(credential) else { return nil }
        if let pubField = credential.customFields.value.first(where: {
            $0.name.caseInsensitiveCompare(publicKeyFieldName) == .orderedSame
        }), let parsed = try? parseAuthorizedKeysLine(pubField.value) {
            return parsed
        }
        guard let pem = extractPrivateKeyPEM(from: credential),
              let pair = try? parsePrivateKeyPEM(pem) else {
            return nil
        }
        return pair.publicKey
    }

    /// Parses and validates the full `SSHKeyPair` from a vault credential.
    public static func extractKeyPair(from credential: Credential) throws(SSHKeyError) -> SSHKeyPair {
        guard let pem = extractPrivateKeyPEM(from: credential) else {
            throw .invalidPEM
        }
        return try parsePrivateKeyPEM(pem)
    }
}
