import AuthenticationServices
import Foundation
import VaultCore

/// Validates untrusted URLs and TOTP parameters coming from Credential Exchange exports or on-device extraction.
public enum CredentialExchangeSanitizer {
    static func isControlScalar(_ scalar: UnicodeScalar) -> Bool {
        scalar.value < 0x20 || scalar.value == 0x7F || (scalar.value >= 0x80 && scalar.value <= 0x9F)
    }

    static func sanitizeWebURL(_ raw: String) -> (url: String, site: URLMatcher.Site)? {
        guard !raw.unicodeScalars.contains(where: isControlScalar) else { return nil }
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { $0.properties.isWhitespace }),
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.user == nil,
              components.password == nil,
              let encodedHost = components.percentEncodedHost,
              !encodedHost.isEmpty,
              !encodedHost.contains("%"),
              let host = components.host,
              !host.isEmpty,
              !host.contains(where: { $0 == "/" || $0 == "@" || $0 == "?" || $0 == "#" || $0 == "\\" }),
              let site = URLMatcher.site(trimmed),
              !site.host.isEmpty
        else { return nil }
        return (trimmed, site)
    }

    /// Keeps only strictly valid http(s) URLs with no control chars, internal whitespace, userinfo, or encoded host
    /// tricks, deduplicated in order.
    public static func sanitizeURLs(_ rawURLs: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in rawURLs {
            guard let (sanitized, _) = sanitizeWebURL(raw) else { continue }
            if seen.insert(sanitized).inserted {
                result.append(sanitized)
            }
        }
        return result
    }

    /// Builds a validated `otpauth://totp/<issuer>:<label>?secret=...` URI carrying every parameter, or nil if invalid.
    public static func otpauthURI(
        secret: Data,
        algorithm: String,
        digits: Int,
        period: Int,
        issuer: String?,
        userName: String?,
        fallbackLabel: String
    ) -> String? {
        guard !secret.isEmpty, period > 0, (6...10).contains(digits) else { return nil }
        let normalizedAlgorithm = algorithm.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard normalizedAlgorithm == "SHA1" || normalizedAlgorithm == "SHA256" || normalizedAlgorithm == "SHA512" else {
            return nil
        }

        func cleanSegment(_ value: String?) -> String? {
            guard let value else { return nil }
            let cleaned = String(value.unicodeScalars.filter { !isControlScalar($0) })
                .replacingOccurrences(of: "/", with: "-")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? nil : cleaned
        }

        let cleanIssuer = cleanSegment(issuer)
        let cleanLabel = cleanSegment(userName) ?? cleanSegment(fallbackLabel)

        var components = URLComponents()
        components.scheme = "otpauth"
        components.host = "totp"
        components.path = "/" + [cleanIssuer, cleanLabel].compactMap { $0 }.joined(separator: ":")
        var queryItems = [
            URLQueryItem(name: "secret", value: base32(secret)),
            URLQueryItem(name: "algorithm", value: normalizedAlgorithm),
            URLQueryItem(name: "digits", value: String(digits)),
            URLQueryItem(name: "period", value: String(period)),
        ]
        if let cleanIssuer {
            queryItems.append(URLQueryItem(name: "issuer", value: cleanIssuer))
        }
        components.queryItems = queryItems

        guard let uri = components.string,
              TOTP(uri).map({ !$0.secret.isEmpty }) == true
        else { return nil }
        return uri
    }

    /// RFC 4648 Base32 without padding.
    public static func base32(_ data: Data) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var out = "", buffer: UInt32 = 0, bits = 0
        for byte in data {
            buffer = (buffer << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                out.append(alphabet[Int((buffer >> UInt32(bits - 5)) & 31)])
                bits -= 5
            }
        }
        if bits > 0 { out.append(alphabet[Int((buffer << UInt32(5 - bits)) & 31)]) }
        return out
    }
}

/// Imports from another credential manager through the FIDO Credential Exchange flow (iOS / macOS 26).
///
/// The exporting app hands the system a token; the system launches this app with an `NSUserActivity` of type
/// `ASCredentialExchangeActivity` whose `userInfo[ASCredentialImportToken]` holds it. Nothing is written to the
/// vault here: the caller shows the drafts and their duplicates, then adds what the user confirms.
@available(iOS 26.0, macOS 26.0, *)
public enum CredentialExchangeImport {
    public struct Mapping: Sendable {
        public var drafts: [CredentialDraft]
        /// Passkeys cannot be stored yet.
        public var skippedPasskeys: Int
        /// SSH keys, item references, and malformed entries that have no valid field representation.
        public var skippedOther: Int
    }

    public struct Candidate: Sendable {
        public var draft: CredentialDraft
        /// Existing logins this draft would duplicate (`UnlockedVault.duplicates(of:)`).
        public var duplicates: [Credential]
    }

    public struct Preview: Sendable {
        public var candidates: [Candidate]
        public var skippedPasskeys: Int
        public var skippedOther: Int
        public var exporterDisplayName: String
    }

    public enum Failure: Error, Equatable {
        case notAnImportActivity
    }

    public static func token(from activity: NSUserActivity) -> UUID? {
        guard activity.activityType == ASCredentialExchangeActivity else { return nil }
        let value = activity.userInfo?[ASCredentialImportToken]
        return value as? UUID ?? (value as? String).flatMap(UUID.init(uuidString:))
    }

    /// Fetches the exported data (the system shows its own consent UI) and maps it against `vault`.
    @MainActor
    public static func preview(_ activity: NSUserActivity, against vault: UnlockedVault) async throws -> Preview {
        guard let token = token(from: activity) else { throw Failure.notAnImportActivity }
        let data = try await ASCredentialImportManager().importCredentials(token: token)
        let mapping = map(data)
        return Preview(candidates: mapping.drafts.map { Candidate(draft: $0, duplicates: vault.duplicates(of: $0)) },
                       skippedPasskeys: mapping.skippedPasskeys, skippedOther: mapping.skippedOther,
                       exporterDisplayName: data.exporterDisplayName)
    }

    public static func map(_ data: ASExportedCredentialData) -> Mapping {
        var mapping = Mapping(drafts: [], skippedPasskeys: 0, skippedOther: 0)
        for account in data.accounts {
            for item in account.items { map(item, into: &mapping) }
        }
        return mapping
    }

    /// One draft per item, from its title, scope URLs, tags and favourite flag. The first login, TOTP and
    /// generated password fill the main fields; further basic-auth credentials become their own drafts, and
    /// everything else (cards, identity documents, Wi-Fi, notes, extra TOTPs...) becomes custom fields or notes.
    /// Items that end up with no content (e.g. passkey only) produce no draft.
    public static func map(_ item: ASImportableItem, into mapping: inout Mapping) {
        let urls = CredentialExchangeSanitizer.sanitizeURLs(item.scope?.urls.map(\.absoluteString) ?? [])
        var base = CredentialDraft(title: item.title, urls: urls, tags: item.tags, favorite: item.favorite)
        var extraLogins: [CredentialDraft] = []
        var notes: [String] = []

        func add(_ fields: [(String, ASImportableEditableField?)]) {
            for (name, field) in fields {
                guard let field, !field.value.isEmpty else { continue }
                base.customFields.append(CustomField(name: field.label ?? name, value: field.value,
                                                     isSecret: field.fieldType == .concealedString))
            }
        }

        for credential in item.credentials {
            switch credential {
            case .basicAuthentication(let login):
                let user = login.userName?.value ?? "", password = login.password?.value ?? ""
                guard !user.isEmpty || !password.isEmpty else { continue }
                if base.username.isEmpty && base.password.isEmpty {
                    base.username = user
                    base.password = password
                } else {
                    var extra = base
                    extra.username = user
                    extra.password = password
                    extra.totpSecret = ""
                    extra.customFields = []
                    extra.notes = ""
                    extraLogins.append(extra)
                }
            case .generatedPassword(let generated):
                guard !generated.password.isEmpty else { continue }
                if base.password.isEmpty {
                    base.password = generated.password
                } else {
                    base.customFields.append(CustomField(name: "Generated password", value: generated.password, isSecret: true))
                }
            case .totp(let totp):
                guard let uri = otpauthURI(totp, fallbackLabel: base.username.isEmpty ? item.title : base.username) else {
                    mapping.skippedOther += 1
                    continue
                }
                if base.totpSecret.isEmpty {
                    base.totpSecret = uri
                } else {
                    let cleanedIssuer = totp.issuer.map {
                        String($0.unicodeScalars.filter { !CredentialExchangeSanitizer.isControlScalar($0) })
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    let fieldName = (cleanedIssuer?.isEmpty == false ? cleanedIssuer : nil) ?? "One-time code"
                    base.customFields.append(CustomField(name: fieldName, value: uri, isSecret: true))
                }
            case .note(let note):
                if !note.content.value.isEmpty { notes.append(note.content.value) }
            case .creditCard(let card):
                add([("Card number", card.number), ("Cardholder", card.fullName), ("Card type", card.cardType),
                     ("Security code", card.verificationNumber), ("Card PIN", card.pin),
                     ("Expiry date", card.expiryDate), ("Valid from", card.validFrom)])
            case .customFields(let group):
                add(group.fields.map { (group.label ?? "Field", $0) })
            case .apiKey(let key):
                add([("API key", key.key), ("API username", key.userName), ("Key type", key.keyType),
                     ("API URL", key.url), ("Valid from", key.validFrom), ("Expiry date", key.expiryDate)])
            case .wifi(let wifi):
                add([("SSID", wifi.ssid), ("Security", wifi.networkSecurityType), ("Wi-Fi password", wifi.passphrase),
                     ("Hidden network", wifi.hidden)])
            case .address(let a):
                add([("Street", a.streetAddress), ("Postal code", a.postalCode), ("City", a.city),
                     ("Region", a.territory), ("Country", a.country), ("Telephone", a.telephone)])
            case .personName(let n):
                add([("Name title", n.title), ("Given name", n.given), ("Informal name", n.givenInformal),
                     ("Middle name", n.given2), ("Surname prefix", n.surnamePrefix), ("Surname", n.surname),
                     ("Second surname", n.surname2), ("Credentials", n.credentials), ("Generation", n.generation)])
            case .driversLicense(let d):
                add([("Full name", d.fullName), ("Birth date", d.birthDate), ("Issue date", d.issueDate),
                     ("Expiry date", d.expiryDate), ("Issuing authority", d.issuingAuthority),
                     ("Region", d.territory), ("Country", d.country), ("License number", d.licenseNumber),
                     ("License class", d.licenseClass)])
            case .identityDocument(let d):
                add([("Issuing country", d.issuingCountry), ("Document number", d.documentNumber),
                     ("Identification number", d.identificationNumber), ("Nationality", d.nationality),
                     ("Full name", d.fullName), ("Birth date", d.birthDate), ("Birth place", d.birthPlace),
                     ("Sex", d.sex), ("Issue date", d.issueDate), ("Expiry date", d.expiryDate),
                     ("Issuing authority", d.issuingAuthority)])
            case .passport(let p):
                add([("Issuing country", p.issuingCountry), ("Passport type", p.passportType),
                     ("Passport number", p.passportNumber), ("National ID number", p.nationalIdentificationNumber),
                     ("Nationality", p.nationality), ("Full name", p.fullName), ("Birth date", p.birthDate),
                     ("Birth place", p.birthPlace), ("Sex", p.sex), ("Issue date", p.issueDate),
                     ("Expiry date", p.expiryDate), ("Issuing authority", p.issuingAuthority)])
            case .passkey:
                mapping.skippedPasskeys += 1
            case .sshKey, .itemReference:
                mapping.skippedOther += 1
            @unknown default:
                mapping.skippedOther += 1
            }
        }

        if let subtitle = item.subtitle, !subtitle.isEmpty { notes.insert(subtitle, at: 0) }
        base.notes = notes.joined(separator: "\n\n")
        let hasContent = !base.isEmpty || !base.notes.isEmpty || !base.customFields.isEmpty
        if hasContent { mapping.drafts.append(base) }
        mapping.drafts += extraLogins
    }

    /// `otpauth://totp/<issuer>:<label>?secret=...` carrying every parameter, which `TOTP(_:)` parses.
    static func otpauthURI(_ totp: ASImportableCredential.TOTP, fallbackLabel: String) -> String? {
        CredentialExchangeSanitizer.otpauthURI(
            secret: totp.secret,
            algorithm: totp.algorithm.rawValue,
            digits: Int(totp.digits),
            period: Int(totp.period),
            issuer: totp.issuer,
            userName: totp.userName,
            fallbackLabel: fallbackLabel
        )
    }

    /// RFC 4648 Base32 without padding.
    static func base32(_ data: Data) -> String {
        CredentialExchangeSanitizer.base32(data)
    }
}
