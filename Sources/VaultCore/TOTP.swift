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

    /// Accepts a base32 secret (spaces and lowercase allowed) or an otpauth://totp URI.
    public init?(_ string: String) {
        let s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("otpauth://") || s.lowercased().hasPrefix("steam://") {
            guard let comps = URLComponents(string: s) else { return nil }
            if comps.scheme?.lowercased() == "steam" {
                guard let key = Base32.decode(comps.host ?? ""), !key.isEmpty else { return nil }
                self.init(secret: key, digits: 5, isSteam: true)
                return
            }
            guard comps.host?.lowercased() == "totp" else { return nil }
            let q = Dictionary((comps.queryItems ?? []).map { ($0.name.lowercased(), $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            guard let key = q["secret"].flatMap(Base32.decode), !key.isEmpty else { return nil }
            let algorithm = Algorithm(rawValue: (q["algorithm"] ?? "SHA1").uppercased()) ?? .sha1
            let digits = Int(q["digits"] ?? "") ?? 6
            let period = Int(q["period"] ?? "") ?? 30
            let steam = q["encoder"]?.lowercased() == "steam" || comps.path.lowercased().hasPrefix("/steam:")
            guard (6...10).contains(digits) || steam, period > 0 else { return nil }
            self.init(secret: key, algorithm: algorithm, digits: steam ? 5 : digits, period: period, isSteam: steam)
        } else {
            guard let key = Base32.decode(s), !key.isEmpty else { return nil }
            self.init(secret: key)
        }
    }

    private static func clampedSeconds(for date: Date) -> Double {
        let raw = date.timeIntervalSince1970
        return raw.isFinite ? min(max(0.0, raw), Double(Int64.max / 2)) : (raw == .infinity ? Double(Int64.max / 2) : 0.0)
    }

    public func code(at date: Date = Date()) -> String {
        let safePeriod = max(1, period)
        let clampedSec = Self.clampedSeconds(for: date)
        let counter = UInt64(clampedSec / Double(safePeriod))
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
        let safeDigits = min(max(digits, 1), 10)
        var modulus: UInt64 = 1
        for _ in 0..<safeDigits { modulus *= 10 }
        let code = String(UInt64(value) % modulus)
        return String(repeating: "0", count: max(0, safeDigits - code.count)) + code
    }

    /// Seconds until the current code expires.
    public func remaining(at date: Date = Date()) -> Int {
        let safePeriod = max(1, period)
        let clampedSec = Self.clampedSeconds(for: date)
        return safePeriod - Int(Int64(floor(clampedSec)) % Int64(safePeriod))
    }
}

public enum Base32 {
    /// RFC 4648 alphabet; ignores spaces, dashes and padding; case-insensitive.
    public static func decode(_ string: String) -> Data? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
        var lookup = [UInt8: UInt8]()
        for (i, c) in alphabet.enumerated() { lookup[c] = UInt8(i) }
        var bits: UInt32 = 0, count = 0
        var out = Data()
        for c in string.uppercased().utf8 where c != UInt8(ascii: " ") && c != UInt8(ascii: "-") && c != UInt8(ascii: "=") {
            guard let v = lookup[c] else { return nil }
            bits = ((bits << 5) | UInt32(v)) & 0xffff // at most 12 pending bits, so 16 is enough
            count += 5
            if count >= 8 {
                count -= 8
                out.append(UInt8((bits >> UInt32(count)) & 0xff))
            }
        }
        return out
    }
}
