import Foundation

/// A link that sets up a one-time code, as a website's QR code or "set up" link gives it.
public struct CodeSetup: Equatable, Sendable {
    /// Why a text sets up no code. A later case says more about what the user has in front of them.
    public enum Refusal: Int, Error, Comparable, Sendable {
        case notACode
        /// A set-up link that lacks its key, or has a period that makes no sense.
        case unreadable
        /// An algorithm or a number of digits that cannot be computed.
        case unsupported
        case counterBased
        /// Google Authenticator's "transfer accounts" code.
        case transfer

        public static func < (a: Refusal, b: Refusal) -> Bool { a.rawValue < b.rawValue }
    }

    /// What goes into a login's one-time-code field.
    public let link: String
    public let issuer: String?
    public let account: String?

    public init(_ text: String) throws(Refusal) {
        let link = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercased = link.lowercased()
        if lowercased.hasPrefix("otpauth-migration://") { throw .transfer }
        guard TOTP.isOTPAuthLink(link) || lowercased.hasPrefix("steam://") else { throw .notACode }
        if TOTP.components(ofLink: link)?.host?.lowercased() == "hotp" { throw .counterBased }
        do {
            _ = try TOTP(reading: link)
        } catch {
            throw error == .unsupported ? .unsupported : .unreadable
        }
        self.link = link
        (issuer, account) = Self.names(ofLink: link)
    }

    /// The usable codes among the texts found in one image, each once. With none, throws what says most about why.
    public static func choices(in texts: [String]) throws(Refusal) -> [CodeSetup] {
        var codes: [CodeSetup] = []
        var refusal = Refusal.notACode
        for text in texts {
            do {
                let code = try CodeSetup(text)
                if !codes.contains(where: { $0.link.isSameCode(as: code.link) }) { codes.append(code) }
            } catch {
                refusal = max(refusal, error)
            }
        }
        guard !codes.isEmpty else { throw refusal }
        return codes
    }

    /// The service and the account an otpauth link names.
    static func names(ofLink link: String) -> (issuer: String?, account: String?) {
        guard TOTP.isOTPAuthLink(link), let comps = TOTP.components(ofLink: link) else { return (nil, nil) }
        // The names may have spaces around them ("GitHub:%20alice").
        func name(_ s: String?) -> String? {
            s.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        let parts = String(comps.path.dropFirst()).split(separator: ":", maxSplits: 1).map(String.init)
        let issuer = comps.queryItems?.first(where: { $0.name.lowercased() == "issuer" })?.value
            ?? (parts.count == 2 ? parts[0] : nil)
        return (name(issuer), name(parts.last))
    }
}
