import CryptoKit
import Darwin
import Foundation

public enum RecoveryKitError: Error, Equatable, Sendable, LocalizedError {
    case invalidKeyLength
    case invalidFormat
    case unknownWord(String)
    case checksumMismatch
    case vaultMismatch
    case emptyPassword
    case verificationFailed

    public var errorDescription: String? {
        switch self {
        case .invalidKeyLength:
            "The vault key must be exactly 32 bytes."
        case .invalidFormat:
            "That does not look like a valid VaultKeep recovery code, 27-word phrase, or recovery QR payload."
        case .unknownWord(let word):
            "“\(word)” is not in the VaultKeep recovery word list."
        case .checksumMismatch:
            "The recovery key check failed. Double-check for typos or make sure this kit belongs to this vault."
        case .vaultMismatch:
            "This recovery kit belongs to a different vault."
        case .emptyPassword:
            "Enter a new master password before restoring the vault."
        case .verificationFailed:
            "This recovery key could not unlock the vault backup."
        }
    }
}

/// Offline recovery material derived from a vault's 256-bit key and bound to its `vaultID`.
public struct RecoveryKitMaterial: Equatable, Sendable {
    public let vaultID: UUID
    public let createdAt: Date
    /// Domain-separated 64-bit fingerprint formatted as `AAAA-BBBB-CCCC-DDDD`.
    public let keyFingerprint: String
    /// Strict RFC-4648 Base32 code: `VK1-` followed by 11 five-character groups (55 Base32 symbols).
    public let recoveryCode: String
    /// Fixed-length 27-word mnemonic over `PasswordGenerator.wordList` (base-1296).
    public let mnemonicWords: [String]
    /// Self-contained QR payload: `vaultkeep-recovery:v1:<vaultID>:<VK1-...>`.
    public let qrPayload: String

    public init(vaultID: UUID, createdAt: Date, keyFingerprint: String,
                recoveryCode: String, mnemonicWords: [String], qrPayload: String) {
        self.vaultID = vaultID
        self.createdAt = createdAt
        self.keyFingerprint = keyFingerprint
        self.recoveryCode = recoveryCode
        self.mnemonicWords = mnemonicWords
        self.qrPayload = qrPayload
    }

    /// Whitespace-separated 27-word recovery phrase.
    public var mnemonicText: String {
        mnemonicWords.joined(separator: " ")
    }
}

/// Pure offline recovery-kit encoding, decoding, dry-run verification, and vault recovery.
public enum RecoveryKit {
    public struct VerificationReport: Equatable, Sendable {
        public let vaultID: UUID
        public let keyFingerprint: String
        public let credentialCount: Int
        public let verifiedAt: Date

        public init(vaultID: UUID, keyFingerprint: String, credentialCount: Int, verifiedAt: Date) {
            self.vaultID = vaultID
            self.keyFingerprint = keyFingerprint
            self.credentialCount = credentialCount
            self.verifiedAt = verifiedAt
        }
    }

    public static let vaultKeyByteCount = 32
    public static let payloadByteCount = 34
    public static let wordCount = 27
    public static let base32SymbolCount = 55
    public static let codePrefix = "VK1-"
    public static let qrPrefix = "vaultkeep-recovery:v1:"

    private static let checksumDomain = Data("vaultkeep.recovery-kit.v1|".utf8)
    private static let fingerprintDomain = Data("vaultkeep.key-fingerprint.v1|".utf8)
    private static let base32Alphabet: [Character] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
    private static let base32DecodeTable: [UInt8: UInt8] = {
        var table: [UInt8: UInt8] = [:]
        for (index, char) in base32Alphabet.enumerated() {
            if let ascii = char.asciiValue {
                table[ascii] = UInt8(index)
            }
        }
        return table
    }()
    private static let wordToIndex: [String: Int] = {
        var map: [String: Int] = [:]
        map.reserveCapacity(PasswordGenerator.wordList.count)
        for (index, word) in PasswordGenerator.wordList.enumerated() {
            map[word] = index
        }
        return map
    }()

    // MARK: Material Generation

    public static func makeMaterial(vaultKey: Data, vaultID: UUID, createdAt: Date = Date()) throws -> RecoveryKitMaterial {
        guard vaultKey.count == vaultKeyByteCount else { throw RecoveryKitError.invalidKeyLength }
        let fingerprint = try keyFingerprint(vaultKey: vaultKey, vaultID: vaultID)
        let code = try encodeCode(vaultKey: vaultKey, vaultID: vaultID)
        let words = try encodeMnemonic(vaultKey: vaultKey, vaultID: vaultID)
        let qr = "\(qrPrefix)\(vaultID.uuidString):\(code)"
        return RecoveryKitMaterial(
            vaultID: vaultID,
            createdAt: createdAt,
            keyFingerprint: fingerprint,
            recoveryCode: code,
            mnemonicWords: words,
            qrPayload: qr
        )
    }

    public static func makeMaterial(for vault: UnlockedVault, createdAt: Date = Date()) throws -> RecoveryKitMaterial {
        var keyBytes = Array(vault.vaultKeyData)
        defer { zeroize(&keyBytes) }
        return try makeMaterial(vaultKey: Data(keyBytes), vaultID: vault.vaultID, createdAt: createdAt)
    }

    // MARK: Fingerprint

    public static func keyFingerprint(vaultKey: Data, vaultID: UUID) throws -> String {
        guard vaultKey.count == vaultKeyByteCount else { throw RecoveryKitError.invalidKeyLength }
        var keyBytes = Array(vaultKey)
        defer { zeroize(&keyBytes) }
        return computeFingerprint(vaultKeyBytes: keyBytes, vaultID: vaultID)
    }

    // MARK: Strict Base32 Recovery Code (VK1-...)

    public static func encodeCode(vaultKey: Data, vaultID: UUID) throws -> String {
        var payload = try makePayload34(vaultKey: vaultKey, vaultID: vaultID)
        defer { zeroize(&payload) }

        var chars: [Character] = []
        chars.reserveCapacity(base32SymbolCount)
        var buffer: UInt32 = 0
        var bits = 0
        for byte in payload {
            buffer = (buffer << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                let idx = Int((buffer >> bits) & 0x1F)
                chars.append(base32Alphabet[idx])
            }
        }
        if bits > 0 {
            let idx = Int((buffer << (5 - bits)) & 0x1F)
            chars.append(base32Alphabet[idx])
        }

        var groups: [String] = []
        groups.reserveCapacity(11)
        var offset = 0
        while offset < chars.count {
            let end = min(offset + 5, chars.count)
            groups.append(String(chars[offset..<end]))
            offset = end
        }
        return codePrefix + groups.joined(separator: "-")
    }

    public static func decodeCode(_ code: String, expectedVaultID: UUID) throws -> Data {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard trimmed.hasPrefix(codePrefix) else { throw RecoveryKitError.invalidFormat }
        let body = trimmed.dropFirst(codePrefix.count)

        var values: [UInt8] = []
        values.reserveCapacity(base32SymbolCount)
        defer { zeroize(&values) }

        for scalar in body.unicodeScalars {
            if scalar == "-" || CharacterSet.whitespacesAndNewlines.contains(scalar) {
                continue
            }
            guard scalar.isASCII, let mapped = base32DecodeTable[UInt8(scalar.value)] else {
                throw RecoveryKitError.invalidFormat
            }
            values.append(mapped)
        }

        guard values.count == base32SymbolCount else {
            throw RecoveryKitError.invalidFormat
        }
        // 55 * 5 = 275 bits = 272 payload bits + 3 trailing unused padding bits that MUST be zero.
        guard (values[base32SymbolCount - 1] & 0x07) == 0 else {
            throw RecoveryKitError.invalidFormat
        }

        var payload: [UInt8] = []
        payload.reserveCapacity(payloadByteCount)
        defer { zeroize(&payload) }

        var buffer: UInt32 = 0
        var bits = 0
        for value in values {
            buffer = (buffer << 5) | UInt32(value)
            bits += 5
            while bits >= 8 {
                bits -= 8
                payload.append(UInt8((buffer >> bits) & 0xFF))
            }
        }

        guard bits == 3, (buffer & 0x07) == 0, payload.count == payloadByteCount else {
            throw RecoveryKitError.invalidFormat
        }
        return try verifyAndExtractKey(from: payload, expectedVaultID: expectedVaultID)
    }

    // MARK: 27-Word Base-1296 Mnemonic

    public static func encodeMnemonic(vaultKey: Data, vaultID: UUID) throws -> [String] {
        var working = try makePayload34(vaultKey: vaultKey, vaultID: vaultID)
        defer { zeroize(&working) }

        let wordList = PasswordGenerator.wordList
        let radix = UInt32(wordList.count)
        precondition(radix == 1296, "Expected 1296-word list for base-1296 recovery mnemonic")

        var words = [String](repeating: "", count: wordCount)
        for slot in stride(from: wordCount - 1, through: 0, by: -1) {
            var remainder: UInt32 = 0
            for i in 0..<working.count {
                let acc = (remainder << 8) | UInt32(working[i])
                working[i] = UInt8(acc / radix)
                remainder = acc % radix
            }
            words[slot] = wordList[Int(remainder)]
        }
        return words
    }

    /// Decodes a 27-word mnemonic. Tokenizes strictly on whitespace, preserving internal hyphens
    /// so `"yo-yo"` and `"yoyo"` remain distinct words.
    public static func decodeMnemonic(_ input: String, expectedVaultID: UUID) throws -> Data {
        let tokens = tokenizeMnemonic(input)
        guard tokens.count == wordCount else {
            throw RecoveryKitError.invalidFormat
        }

        let radix = UInt32(PasswordGenerator.wordList.count)
        var payload = [UInt8](repeating: 0, count: payloadByteCount)
        defer { zeroize(&payload) }

        for word in tokens {
            guard let digit = wordToIndex[word] else {
                throw RecoveryKitError.unknownWord(word)
            }
            var carry = UInt32(digit)
            for i in stride(from: payload.count - 1, through: 0, by: -1) {
                let acc = UInt32(payload[i]) * radix + carry
                payload[i] = UInt8(acc & 0xFF)
                carry = acc >> 8
            }
            // Reject integers >= 2^272.
            if carry != 0 {
                throw RecoveryKitError.invalidFormat
            }
        }

        return try verifyAndExtractKey(from: payload, expectedVaultID: expectedVaultID)
    }

    // MARK: QR Payload & Unified Input

    public static func encodeQRPayload(vaultKey: Data, vaultID: UUID) throws -> String {
        let code = try encodeCode(vaultKey: vaultKey, vaultID: vaultID)
        return "\(qrPrefix)\(vaultID.uuidString):\(code)"
    }

    public static func decodeQRPayload(_ payload: String) throws -> (vaultID: UUID, vaultKey: Data) {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix(qrPrefix) else {
            throw RecoveryKitError.invalidFormat
        }
        let remainder = trimmed.dropFirst(qrPrefix.count)
        guard let colonIndex = remainder.firstIndex(of: ":") else {
            throw RecoveryKitError.invalidFormat
        }
        let uuidString = String(remainder[..<colonIndex])
        let codePart = String(remainder[remainder.index(after: colonIndex)...])
        guard let vaultID = UUID(uuidString: uuidString) else {
            throw RecoveryKitError.invalidFormat
        }
        let vaultKey = try decodeCode(codePart, expectedVaultID: vaultID)
        return (vaultID, vaultKey)
    }

    public static func decodeRecoveryInput(_ input: String, expectedVaultID: UUID) throws -> Data {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RecoveryKitError.invalidFormat }
        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("vaultkeep-recovery:") {
            let decoded = try decodeQRPayload(trimmed)
            guard decoded.vaultID == expectedVaultID else {
                throw RecoveryKitError.vaultMismatch
            }
            return decoded.vaultKey
        }
        if trimmed.uppercased().hasPrefix(codePrefix) {
            return try decodeCode(trimmed, expectedVaultID: expectedVaultID)
        }
        return try decodeMnemonic(trimmed, expectedVaultID: expectedVaultID)
    }

    // MARK: Dry-Run Verification & Vault Recovery

    public static func verify(input: String, vaultData: Data, expectedVaultID: UUID,
                              now: Date = Date()) throws -> VerificationReport {
        let fileVaultID: UUID
        do {
            fileVaultID = try UnlockedVault.vaultID(in: vaultData)
        } catch {
            throw RecoveryKitError.verificationFailed
        }
        guard fileVaultID == expectedVaultID else {
            throw RecoveryKitError.vaultMismatch
        }

        var keyBytes = Array(try decodeRecoveryInput(input, expectedVaultID: expectedVaultID))
        defer { zeroize(&keyBytes) }

        let vault: UnlockedVault
        do {
            vault = try UnlockedVault.open(vaultData, vaultKey: Data(keyBytes))
        } catch {
            throw RecoveryKitError.verificationFailed
        }

        return VerificationReport(
            vaultID: vault.vaultID,
            keyFingerprint: computeFingerprint(vaultKeyBytes: keyBytes, vaultID: vault.vaultID),
            credentialCount: vault.credentials.count,
            verifiedAt: now
        )
    }

    public static func recoverVault(from vaultData: Data, recoveryInput: String,
                                    newPassword: String, kdf: KDFParams = .standard()) throws -> UnlockedVault {
        guard !newPassword.isEmpty else {
            throw RecoveryKitError.emptyPassword
        }

        let vaultID: UUID
        do {
            vaultID = try UnlockedVault.vaultID(in: vaultData)
        } catch {
            throw RecoveryKitError.verificationFailed
        }

        var keyBytes = Array(try decodeRecoveryInput(recoveryInput, expectedVaultID: vaultID))
        defer { zeroize(&keyBytes) }

        let vault: UnlockedVault
        do {
            vault = try UnlockedVault.open(vaultData, vaultKey: Data(keyBytes))
        } catch {
            throw RecoveryKitError.verificationFailed
        }

        try vault.changePassword(to: newPassword, kdf: kdf)
        return vault
    }

    // MARK: Internal Helpers

    private static func makePayload34(vaultKey: Data, vaultID: UUID) throws -> [UInt8] {
        guard vaultKey.count == vaultKeyByteCount else { throw RecoveryKitError.invalidKeyLength }
        var keyBytes = Array(vaultKey)
        defer { zeroize(&keyBytes) }
        let (c0, c1) = computeChecksum(vaultKeyBytes: keyBytes, vaultID: vaultID)
        var payload = [UInt8]()
        payload.reserveCapacity(payloadByteCount)
        payload.append(contentsOf: keyBytes)
        payload.append(c0)
        payload.append(c1)
        return payload
    }

    private static func verifyAndExtractKey(from payload: [UInt8], expectedVaultID: UUID) throws -> Data {
        guard payload.count == payloadByteCount else { throw RecoveryKitError.invalidFormat }
        var keyBytes = Array(payload[0..<vaultKeyByteCount])
        defer { zeroize(&keyBytes) }
        let (expected0, expected1) = computeChecksum(vaultKeyBytes: keyBytes, vaultID: expectedVaultID)
        guard payload[vaultKeyByteCount] == expected0, payload[vaultKeyByteCount + 1] == expected1 else {
            throw RecoveryKitError.checksumMismatch
        }
        return Data(keyBytes)
    }

    private static func computeChecksum(vaultKeyBytes: [UInt8], vaultID: UUID) -> (UInt8, UInt8) {
        var hasher = SHA256()
        hasher.update(data: checksumDomain)
        hasher.update(data: Data(vaultID.uuidString.utf8))
        hasher.update(data: vaultKeyBytes)
        let digest = Array(hasher.finalize())
        return (digest[0], digest[1])
    }

    private static func computeFingerprint(vaultKeyBytes: [UInt8], vaultID: UUID) -> String {
        var hasher = SHA256()
        hasher.update(data: fingerprintDomain)
        hasher.update(data: Data(vaultID.uuidString.utf8))
        hasher.update(data: vaultKeyBytes)
        let digest = Array(hasher.finalize().prefix(8))
        var groups: [String] = []
        groups.reserveCapacity(4)
        for index in stride(from: 0, to: 8, by: 2) {
            groups.append(String(format: "%02X%02X", digest[index], digest[index + 1]))
        }
        return groups.joined(separator: "-")
    }

    /// Splits ONLY on whitespace, strips optional leading list markers (`1.`, `01)`, `2:`) and trailing
    /// commas/semicolons, and NEVER splits on or strips internal hyphens.
    private static func tokenizeMnemonic(_ input: String) -> [String] {
        var words: [String] = []
        for rawPiece in input.split(whereSeparator: \.isWhitespace) {
            var token = String(rawPiece)
            // Skip standalone index markers like "1.", "01)", "27:", "#1".
            if isStandaloneIndexMarker(token) {
                continue
            }
            // Strip attached leading index marker like "1.yo-yo", "02)yoyo", "12:acid".
            token = stripAttachedIndexPrefix(token)
            // Strip trailing list separators (comma/semicolon) without touching hyphens.
            while let last = token.last, last == "," || last == ";" {
                token.removeLast()
            }
            if !token.isEmpty {
                words.append(token.lowercased())
            }
        }
        return words
    }

    private static func isStandaloneIndexMarker(_ token: String) -> Bool {
        var slice = token[...]
        if slice.first == "#" {
            slice = slice.dropFirst()
        }
        guard let last = slice.last else { return false }
        if last == "." || last == ")" || last == ":" {
            let digits = slice.dropLast()
            return (1...2).contains(digits.count) && digits.allSatisfy(\.isASCII) && digits.allSatisfy(\.isNumber)
        }
        if token.first == "#" {
            return (1...2).contains(slice.count) && slice.allSatisfy(\.isASCII) && slice.allSatisfy(\.isNumber)
        }
        return false
    }

    private static func stripAttachedIndexPrefix(_ token: String) -> String {
        var slice = token[...]
        if slice.first == "#" {
            slice = slice.dropFirst()
        }
        var digitCount = 0
        var cursor = slice.startIndex
        while cursor < slice.endIndex, slice[cursor].isASCII, slice[cursor].isNumber, digitCount < 2 {
            digitCount += 1
            cursor = slice.index(after: cursor)
        }
        guard digitCount > 0, cursor < slice.endIndex else { return token }
        let sep = slice[cursor]
        guard sep == "." || sep == ")" || sep == ":" else { return token }
        let rest = slice[slice.index(after: cursor)...]
        return rest.isEmpty ? token : String(rest)
    }

    private static func zeroize(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress, buf.count > 0 else { return }
            _ = memset_s(base, buf.count, 0, buf.count)
        }
    }
}
