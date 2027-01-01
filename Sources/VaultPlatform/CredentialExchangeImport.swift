import AuthenticationServices
import Foundation
import VaultCore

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
        /// SSH keys and item references, which have no field representation.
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
        let mapping = map(data, against: vault)
        return Preview(candidates: mapping.drafts.map { Candidate(draft: $0, duplicates: vault.duplicates(of: $0)) },
                       skippedPasskeys: mapping.skippedPasskeys, skippedOther: mapping.skippedOther,
                       exporterDisplayName: data.exporterDisplayName)
    }

    public static func map(_ data: ASExportedCredentialData, against vault: UnlockedVault) -> Mapping {
        var mapping = Mapping(drafts: [], skippedPasskeys: 0, skippedOther: 0)
        for account in data.accounts {
            for item in account.items { map(item, as: kind(of: item, in: vault), into: &mapping) }
        }
        return mapping
    }

    /// A card or note that version 0.1 saved as a login stays one, so that it is found and not added a second time.
    private static func kind(of item: ASImportableItem, in vault: UnlockedVault) -> ItemKind {
        let kind = kind(of: item)
        guard kind != .login else { return kind }
        func saved(as kind: ItemKind) -> [Credential] {
            var mapping = Mapping(drafts: [], skippedPasskeys: 0, skippedOther: 0)
            map(item, as: kind, into: &mapping)
            return mapping.drafts.flatMap { vault.duplicates(of: $0) }
        }
        let isOld = saved(as: kind).isEmpty && saved(as: .login).contains {
            $0.username.value.isEmpty && $0.password.value.isEmpty && $0.urls.value.isEmpty
        }
        return isOld ? .login : kind
    }

    /// One draft per item, from its title, scope URLs, tags and favourite flag. The first login, TOTP and
    /// generated password fill the main fields; further basic-auth credentials become their own drafts, and
    /// everything else (identity documents, Wi-Fi, notes, extra TOTPs...) becomes custom fields or notes. An item that is
    /// a card or a note, and nothing else but fields of the user's own, is a card or a secure note.
    /// Items that end up with no content (e.g. passkey only) produce no draft.
    static func map(_ item: ASImportableItem, as kind: ItemKind, into mapping: inout Mapping) {
        var base = CredentialDraft(title: item.title, urls: item.scope?.urls.map(\.absoluteString) ?? [],
                                   tags: item.tags, favorite: item.favorite, kind: kind)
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
                if base.password.isEmpty {
                    base.password = generated.password
                } else {
                    base.customFields.append(CustomField(name: "Generated password", value: generated.password, isSecret: true))
                }
            case .totp(let totp):
                let uri = otpauthURI(totp, fallbackLabel: base.username.isEmpty ? item.title : base.username)
                if base.totpSecret.isEmpty {
                    base.totpSecret = uri
                } else {
                    base.customFields.append(CustomField(name: totp.issuer ?? "One-time code", value: uri, isSecret: true))
                }
            case .note(let note):
                if !note.content.value.isEmpty { notes.append(note.content.value) }
            case .creditCard(var card):
                if base.kind == .card, base.card.isEmpty {
                    func take(_ field: inout ASImportableEditableField?, _ read: (String) -> String? = { $0 }) -> String {
                        guard let value = field.flatMap({ read($0.value) }) else { return "" }
                        field = nil
                        return value
                    }
                    base.card = CardDetails(holder: take(&card.fullName), number: take(&card.number),
                                            expiry: take(&card.expiryDate, CardDetails.expiry),
                                            code: take(&card.verificationNumber), pin: take(&card.pin))
                }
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
        let hasContent = !base.isEmpty || !base.card.isEmpty || !base.notes.isEmpty || !base.customFields.isEmpty
        if hasContent { mapping.drafts.append(base) }
        mapping.drafts += extraLogins
    }

    static func kind(of item: ASImportableItem) -> ItemKind {
        var hasCard = false, hasNote = false
        for credential in item.credentials {
            switch credential {
            case .creditCard: hasCard = true
            case .note: hasNote = true
            case .customFields: break
            default: return .login
            }
        }
        return hasCard ? .card : hasNote ? .note : .login
    }

    /// `otpauth://totp/<issuer>:<label>?secret=...` carrying every parameter, which `TOTP(_:)` parses.
    static func otpauthURI(_ totp: ASImportableCredential.TOTP, fallbackLabel: String) -> String {
        let label = totp.userName ?? fallbackLabel
        var components = URLComponents()
        components.scheme = "otpauth"
        components.host = "totp"
        components.path = "/" + ([totp.issuer, label].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ":"))
        components.queryItems = [
            URLQueryItem(name: "secret", value: base32(totp.secret)),
            URLQueryItem(name: "algorithm", value: totp.algorithm.rawValue.uppercased()),
            URLQueryItem(name: "digits", value: String(totp.digits)),
            URLQueryItem(name: "period", value: String(totp.period)),
        ] + (totp.issuer.map { [URLQueryItem(name: "issuer", value: $0)] } ?? [])
        return components.string ?? ""
    }

    /// RFC 4648 Base32 without padding.
    static func base32(_ data: Data) -> String {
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
