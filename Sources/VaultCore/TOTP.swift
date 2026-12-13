import CryptoKit
import Foundation

/// RFC 6238 time-based one-time passwords, plus Steam Guard's 5-character variant.
public struct TOTP: Equatable, Sendable {
    public enum Algorithm: String, Sendable { case sha1 = "SHA1", sha256 = "SHA256", sha512 = "SHA512" }

    public var secret: Data
    public var algorithm: Algorithm = .sha1
    public var digits: Int = 6
    public var period: Int = 30
    public var isSteam = false

    public init(secret: Data, algorithm: Algorithm = .sha1, digits: Int = 6, period: Int = 30, isSteam: Bool = false) {
        self.secret = secret; self.algorithm = algorithm; self.digits = digits; self.period = period; self.isSteam = isSteam
    }

    /// Accepts a base32 secret (ASCII spaces/dashes and lowercase allowed) or an otpauth://totp URI.
    public init?(_ string: String) {
        let s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = Self.asciiLowercased(s)
        if lower.hasPrefix("otpauth://") || lower.hasPrefix("steam://") {
            guard let comps = URLComponents(string: s),
                  let scheme = comps.scheme.map(Self.asciiLowercased) else { return nil }
            if scheme == "steam" {
                guard let key = Base32.decode(comps.host ?? ""), !key.isEmpty else { return nil }
                self.init(secret: key, digits: 5, isSteam: true)
                return
            }
            guard scheme == "otpauth", comps.host.map(Self.asciiLowercased) == "totp" else { return nil }

            let securityKeys: Set<String> = ["secret", "algorithm", "digits", "period", "encoder"]
            var query: [String: String] = [:]
            for item in comps.queryItems ?? [] {
                let key = Self.asciiLowercased(item.name)
                if securityKeys.contains(key) {
                    guard query[key] == nil else { return nil }
                    query[key] = item.value ?? ""
                } else if query[key] == nil {
                    query[key] = item.value ?? ""
                }
            }

            guard let rawSecret = query["secret"], let key = Base32.decode(rawSecret), !key.isEmpty else { return nil }

            let algorithm: Algorithm
            if let rawAlgorithm = query["algorithm"] {
                guard let parsed = Self.parseAlgorithm(rawAlgorithm) else { return nil }
                algorithm = parsed
            } else {
                algorithm = .sha1
            }

            let steam = query["encoder"].map(Self.asciiLowercased) == "steam"
                || Self.asciiLowercased(comps.path).hasPrefix("/steam:")

            let digits: Int
            if let rawDigits = query["digits"] {
                guard let parsed = Self.parseStrictASCIIInt(rawDigits) else { return nil }
                if steam {
                    guard parsed == 5 else { return nil }
                    digits = 5
                } else {
                    guard (6...8).contains(parsed) else { return nil }
                    digits = parsed
                }
            } else {
                digits = steam ? 5 : 6
            }

            let period: Int
            if let rawPeriod = query["period"] {
                guard let parsed = Self.parseStrictASCIIInt(rawPeriod),
                      (1...86_400).contains(parsed) else { return nil }
                period = parsed
            } else {
                period = 30
            }

            self.init(secret: key, algorithm: algorithm, digits: digits, period: period, isSteam: steam)
        } else {
            guard let key = Base32.decode(s), !key.isEmpty else { return nil }
            self.init(secret: key)
        }
    }

    public func code(at date: Date = Date()) -> String {
        let counter: UInt64
        let timestamp = date.timeIntervalSince1970
        if period > 0, timestamp.isFinite, timestamp > 0 {
            let steps = floor(timestamp / Double(period))
            counter = steps < 0x1p64 ? UInt64(steps) : .max
        } else {
            counter = 0
        }
        var big = counter.bigEndian
        let message = Data(bytes: &big, count: 8)
        let key = SymmetricKey(data: secret)
        let mac: [UInt8] = switch algorithm {
        case .sha1: Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: key))
        case .sha256: Array(HMAC<SHA256>.authenticationCode(for: message, using: key))
        case .sha512: Array(HMAC<SHA512>.authenticationCode(for: message, using: key))
        }
        let offset = Int(mac[mac.count - 1] & 0x0f)
        var value = (UInt32(mac[offset] & 0x7f) << 24) | (UInt32(mac[offset + 1]) << 16)
            | (UInt32(mac[offset + 2]) << 8) | UInt32(mac[offset + 3])
        if isSteam {
            let alphabet = Array("23456789BCDFGHJKMNPQRTVWXY")
            var out = ""
            for _ in 0..<5 {
                out.append(alphabet[Int(value % UInt32(alphabet.count))])
                value /= UInt32(alphabet.count)
            }
            return out
        }
        let effectiveDigits = min(max(digits, 6), 8)
        var modulus: UInt64 = 1
        for _ in 0..<effectiveDigits { modulus *= 10 }
        let code = String(UInt64(value) % modulus)
        return String(repeating: "0", count: max(0, effectiveDigits - code.count)) + code
    }

    /// Seconds until the current code expires.
    public func remaining(at date: Date = Date()) -> Int {
        guard period > 0 else { return 0 }
        let timestamp = date.timeIntervalSince1970
        guard timestamp.isFinite, timestamp > 0 else { return period }
        let remainder = timestamp.truncatingRemainder(dividingBy: Double(period))
        let floored = floor(remainder)
        let elapsed: Int
        if floored >= 0, floored < Double(period), floored < Double(Int.max) {
            elapsed = Int(floored)
        } else {
            elapsed = 0
        }
        return period - min(max(elapsed, 0), period - 1)
    }

    private static func asciiLowercased(_ string: String) -> String {
        String(decoding: string.utf8.map { byte in
            (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z")) ? (byte + 32) : byte
        }, as: UTF8.self)
    }

    private static func parseAlgorithm(_ raw: String) -> Algorithm? {
        switch asciiLowercased(raw) {
        case "sha1", "sha-1": .sha1
        case "sha256", "sha-256": .sha256
        case "sha512", "sha-512": .sha512
        default: nil
        }
    }

    private static func parseStrictASCIIInt(_ string: String) -> Int? {
        guard !string.isEmpty,
              string.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") })
        else { return nil }
        return Int(string)
    }
}

public enum Base32 {
    private static let invalidByte: UInt8 = 0xFF
    private static let decodeTable: [UInt8] = {
        var table = [UInt8](repeating: invalidByte, count: 128)
        for i in 0..<26 {
            table[Int(UInt8(ascii: "A")) + i] = UInt8(i)
            table[Int(UInt8(ascii: "a")) + i] = UInt8(i)
        }
        for i in 0..<6 {
            table[Int(UInt8(ascii: "2")) + i] = UInt8(26 + i)
        }
        return table
    }()

    /// Strict RFC 4648 alphabet; ignores ASCII whitespace and dashes before padding; ASCII case-insensitive.
    public static func decode(_ string: String) -> Data? {
        var bits: UInt32 = 0
        var bitCount = 0
        var symbolCount = 0
        var padCount = 0
        var out = Data()
        out.reserveCapacity((string.utf8.count * 5) / 8)

        for byte in string.utf8 {
            if byte == UInt8(ascii: "=") {
                padCount += 1
                guard padCount <= 6 else { return nil }
                continue
            }
            if byte == UInt8(ascii: " ") || byte == UInt8(ascii: "-")
                || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\r") || byte == UInt8(ascii: "\n") {
                guard padCount == 0 else { return nil }
                continue
            }
            guard padCount == 0, byte < 128 else { return nil }
            let value = decodeTable[Int(byte)]
            guard value != invalidByte else { return nil }

            bits = ((bits << 5) | UInt32(value)) & 0xffff // at most 12 pending bits, so 16 is enough
            bitCount += 5
            symbolCount += 1
            if bitCount >= 8 {
                bitCount -= 8
                out.append(UInt8((bits >> UInt32(bitCount)) & 0xff))
            }
        }

        let remainder = symbolCount % 8
        guard remainder != 1, remainder != 3, remainder != 6 else { return nil }
        if padCount > 0 {
            guard (symbolCount + padCount) % 8 == 0 else { return nil }
        }
        if bitCount > 0 {
            let trailingMask: UInt32 = (1 << UInt32(bitCount)) - 1
            guard (bits & trailingMask) == 0 else { return nil }
        }
        return out
    }
}
