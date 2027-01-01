import CryptoKit
import Foundation

/// RFC 6238 time-based one-time passwords, plus Steam Guard's 5-character variant.
public struct TOTP: Hashable, Sendable {
    public enum Algorithm: String, Sendable { case sha1 = "SHA1", sha256 = "SHA256", sha512 = "SHA512" }

    public var secret: Data
    public var algorithm: Algorithm = .sha1
    public var digits: Int = 6
    public var period: Int = 30
    public var isSteam = false

    public init(secret: Data, algorithm: Algorithm = .sha1, digits: Int = 6, period: Int = 30, isSteam: Bool = false) {
        self.secret = secret; self.algorithm = algorithm; self.digits = digits; self.period = period; self.isSteam = isSteam
    }

    /// Accepts a base32 secret (spaces and lowercase allowed) or an otpauth://totp URI. A URI naming an algorithm,
    /// digit count or period that cannot be computed is refused; only absent parameters take the defaults.
    public init?(_ string: String) {
        do { try self.init(reading: string) } catch { return nil }
    }

    enum Unreadable: Error {
        /// No usable key or period.
        case damaged
        /// An algorithm or a number of digits that cannot be computed.
        case unsupported
    }

    init(reading string: String) throws(Unreadable) {
        let s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        // An empty key would still give a normal-looking code.
        func key(_ base32: String?) -> Data? { base32.flatMap(Base32.decode).flatMap { $0.isEmpty ? nil : $0 } }
        if Self.isOTPAuthLink(s) || s.lowercased().hasPrefix("steam://") {
            guard let comps = Self.components(ofLink: s) else { throw .damaged }
            if comps.scheme?.lowercased() == "steam" {
                guard let key = key(comps.host) else { throw .damaged }
                self.init(secret: key, digits: 5, isSteam: true)
                return
            }
            guard comps.host?.lowercased() == "totp" else { throw .damaged }
            let q = Dictionary((comps.queryItems ?? []).map { ($0.name.lowercased(), $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            guard let key = key(q["secret"]) else { throw .damaged }
            let steam = q["encoder"]?.lowercased() == "steam" || comps.path.lowercased().hasPrefix("/steam:")
            // "SHA-256" is a common spelling of "SHA256". Steam codes are always 5 characters, whatever `digits` says.
            guard let algorithm = Algorithm(rawValue: (q["algorithm"] ?? "SHA1").uppercased()
                      .replacingOccurrences(of: "SHA-", with: "SHA")),
                  let digits = steam ? 5 : q["digits"].map({ Int($0) }) ?? 6, steam || (6...10).contains(digits)
            else { throw .unsupported }
            guard let period = q["period"].map({ Int($0) }) ?? 30, period > 0 else { throw .damaged }
            self.init(secret: key, algorithm: algorithm, digits: digits, period: period, isSteam: steam)
        } else {
            guard let key = key(s) else { throw .damaged }
            self.init(secret: key)
        }
    }

    /// In a link copied from the source of a web page "&" is "&amp;". Left so, its algorithm and digits would be ignored.
    static func components(ofLink link: String) -> URLComponents? {
        URLComponents(string: link.replacingOccurrences(of: "&amp;", with: "&"))
    }

    /// Whether the text is meant as an otpauth link, usable or not.
    public static func isOTPAuthLink(_ string: String) -> Bool { string.lowercased().hasPrefix("otpauth://") }

    public func code(at date: Date = Date()) -> String {
        let counter = UInt64(max(0, date.timeIntervalSince1970) / Double(period))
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
        var modulus: UInt64 = 1
        for _ in 0..<digits { modulus *= 10 }
        let code = String(UInt64(value) % modulus)
        return String(repeating: "0", count: digits - code.count) + code
    }

    /// Seconds until the current code expires.
    public func remaining(at date: Date = Date()) -> Int {
        period - Int(date.timeIntervalSince1970) % period
    }
}

public enum Base32 {
    /// Without padding.
    static func encode(_ data: Data) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
        var bits: UInt32 = 0, count: UInt32 = 0, out: [UInt8] = []
        for byte in data {
            bits = (bits << 8 | UInt32(byte)) & 0xffff
            count += 8
            while count >= 5 {
                count -= 5
                out.append(alphabet[Int(bits >> count & 31)])
            }
        }
        if count > 0 { out.append(alphabet[Int(bits << (5 - count) & 31)]) }
        return String(decoding: out, as: UTF8.self)
    }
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
