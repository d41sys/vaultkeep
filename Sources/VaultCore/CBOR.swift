import Foundation

/// Deterministic CTAP2 canonical CBOR encoder (RFC 7049 §3.9, as specified by WebAuthn L2/L3 §6.5.1).
///
/// Integers and lengths always use their shortest representation, and map keys are sorted by encoded
/// CBOR byte length first and then unsigned bytewise lexicographic order.
public enum CBOR: Equatable, Hashable, Sendable {
    /// CBOR major type 0 (unsigned integer).
    case unsigned(UInt64)
    /// CBOR major type 1 (negative integer representing `-1 - magnitude`). Use `CBOR.int(_:)` for `Int64`.
    case negative(UInt64)
    /// CBOR major type 2 (byte string).
    case bytes(Data)
    /// CBOR major type 3 (UTF-8 text string).
    case text(String)
    /// CBOR major type 4 (definite-length array).
    case array([CBOR])
    /// CBOR major type 5 (definite-length map with unique keys).
    case map([CBOR: CBOR])

    /// Creates a CBOR integer from any signed 64-bit integer without overflow.
    public static func int(_ value: Int64) -> CBOR {
        if value >= 0 {
            return .unsigned(UInt64(value))
        }
        // In two's complement, ~value == -1 - value for every negative Int64, including Int64.min.
        return .negative(UInt64(bitPattern: ~value))
    }

    public static func encode(_ value: CBOR) -> Data {
        value.encoded()
    }

    public func encoded() -> Data {
        var out = Data()
        encode(into: &out)
        return out
    }

    private func encode(into out: inout Data) {
        switch self {
        case .unsigned(let n):
            Self.appendHeader(major: 0, value: n, into: &out)
        case .negative(let magnitude):
            Self.appendHeader(major: 1, value: magnitude, into: &out)
        case .bytes(let data):
            Self.appendHeader(major: 2, value: UInt64(data.count), into: &out)
            out.append(data)
        case .text(let string):
            let utf8 = Data(string.utf8)
            Self.appendHeader(major: 3, value: UInt64(utf8.count), into: &out)
            out.append(utf8)
        case .array(let items):
            Self.appendHeader(major: 4, value: UInt64(items.count), into: &out)
            for item in items {
                item.encode(into: &out)
            }
        case .map(let entries):
            Self.appendHeader(major: 5, value: UInt64(entries.count), into: &out)
            // CTAP2 / RFC 7049 §3.9 canonical map key ordering:
            // shorter encoded CBOR key first, then unsigned bytewise lexicographic order.
            let sorted = entries
                .map { (keyBytes: $0.key.encoded(), value: $0.value) }
                .sorted { lhs, rhs in
                    if lhs.keyBytes.count != rhs.keyBytes.count {
                        return lhs.keyBytes.count < rhs.keyBytes.count
                    }
                    return lhs.keyBytes.lexicographicallyPrecedes(rhs.keyBytes)
                }
            for entry in sorted {
                out.append(entry.keyBytes)
                entry.value.encode(into: &out)
            }
        }
    }

    private static func appendHeader(major: UInt8, value: UInt64, into out: inout Data) {
        let prefix = major << 5
        if value < 24 {
            out.append(prefix | UInt8(value))
        } else if value <= UInt64(UInt8.max) {
            out.append(prefix | 24)
            out.append(UInt8(value))
        } else if value <= UInt64(UInt16.max) {
            out.append(prefix | 25)
            var be = UInt16(value).bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        } else if value <= UInt64(UInt32.max) {
            out.append(prefix | 26)
            var be = UInt32(value).bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        } else {
            out.append(prefix | 27)
            var be = value.bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
    }
}
