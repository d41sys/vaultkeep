import Foundation

/// Pure, platform-independent representation of a FIDO Credential Exchange export payload.
///
/// Mirrors `ASExportedCredentialData` / `ASImportableAccount` / `ASImportableItem` / `ASImportableCredential`
/// so all filtering, URL validation, TOTP normalization, and custom-field mapping rules are unit-testable
/// in `VaultCore` without depending on `AuthenticationServices`.
public struct CredentialExchangeExportPayload: Equatable, Hashable, Sendable {
    public struct ExportSummary: Equatable, Hashable, Sendable {
        public var itemCount: Int
        public var totpCount: Int
        public var skippedInvalidURLCount: Int
        public var steamFallbackCount: Int

        public init(
            itemCount: Int = 0,
            totpCount: Int = 0,
            skippedInvalidURLCount: Int = 0,
            steamFallbackCount: Int = 0
        ) {
            self.itemCount = itemCount
            self.totpCount = totpCount
            self.skippedInvalidURLCount = skippedInvalidURLCount
            self.steamFallbackCount = steamFallbackCount
        }
    }

    public struct Account: Equatable, Hashable, Sendable {
        public var id: Data
        public var userName: String
        public var email: String
        public var fullName: String?
        public var items: [Item]

        public init(id: Data, userName: String, email: String, fullName: String? = nil, items: [Item]) {
            self.id = id
            self.userName = userName
            self.email = email
            self.fullName = fullName
            self.items = items
        }
    }

    public struct Item: Equatable, Hashable, Sendable {
        public var id: Data
        public var created: Date
        public var lastModified: Date
        public var title: String
        public var subtitle: String?
        public var favorite: Bool
        public var urls: [URL]
        public var credentials: [CredentialEntry]
        public var tags: [String]

        public init(
            id: Data,
            created: Date,
            lastModified: Date,
            title: String,
            subtitle: String? = nil,
            favorite: Bool = false,
            urls: [URL] = [],
            credentials: [CredentialEntry] = [],
            tags: [String] = []
        ) {
            self.id = id
            self.created = created
            self.lastModified = lastModified
            self.title = title
            self.subtitle = subtitle
            self.favorite = favorite
            self.urls = urls
            self.credentials = credentials
            self.tags = tags
        }
    }

    public enum TOTPAlgorithm: String, Equatable, Hashable, Sendable {
        case sha1
        case sha256
        case sha512
    }

    public struct TOTPExport: Equatable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        /// Raw shared secret bytes (matches `ASImportableCredential.TOTP.secret: Data`).
        public var secret: Data
        public var period: UInt16
        public var digits: UInt16
        public var userName: String?
        public var algorithm: TOTPAlgorithm
        public var issuer: String?

        public init(
            secret: Data,
            period: UInt16,
            digits: UInt16,
            userName: String? = nil,
            algorithm: TOTPAlgorithm = .sha1,
            issuer: String? = nil
        ) {
            self.secret = secret
            self.period = period
            self.digits = digits
            self.userName = userName
            self.algorithm = algorithm
            self.issuer = issuer
        }

        public var description: String {
            "TOTPExport(secret: <redacted \(secret.count) bytes>, period: \(period), digits: \(digits), algorithm: \(algorithm.rawValue))"
        }

        public var debugDescription: String { description }
    }

    public struct CustomFieldExport: Equatable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public var label: String
        public var value: String
        public var isConcealed: Bool

        public init(label: String, value: String, isConcealed: Bool) {
            self.label = label
            self.value = value
            self.isConcealed = isConcealed
        }

        public var description: String {
            let renderedValue = isConcealed ? "<redacted>" : value
            return "CustomFieldExport(label: \(label), value: \(renderedValue), isConcealed: \(isConcealed))"
        }

        public var debugDescription: String { description }
    }

    public enum CredentialEntry: Equatable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case basicAuthentication(username: String?, password: String?)
        case totp(TOTPExport)
        case note(String)
        case customFields([CustomFieldExport])

        public var description: String {
            switch self {
            case .basicAuthentication(let username, let password):
                let hasPassword = password != nil ? "<redacted>" : "nil"
                return "basicAuthentication(username: \(username ?? "nil"), password: \(hasPassword))"
            case .totp(let totp):
                return "totp(\(totp.description))"
            case .note:
                return "note(<redacted>)"
            case .customFields(let fields):
                return "customFields(\(fields.count) fields)"
            }
        }

        public var debugDescription: String { description }
    }

    public var exporterRelyingPartyIdentifier: String
    public var exporterDisplayName: String
    public var timestamp: Date
    public var account: Account
    public var summary: ExportSummary

    public init(
        exporterRelyingPartyIdentifier: String = "dev.vaultkeep",
        exporterDisplayName: String = "VaultKeep",
        timestamp: Date = Date(),
        account: Account,
        summary: ExportSummary
    ) {
        self.exporterRelyingPartyIdentifier = exporterRelyingPartyIdentifier
        self.exporterDisplayName = exporterDisplayName
        self.timestamp = timestamp
        self.account = account
        self.summary = summary
    }
}

public enum CredentialExchangeExportBuilder {
    public static let defaultRelyingPartyIdentifier = "dev.vaultkeep"
    public static let defaultExporterDisplayName = "VaultKeep"
    public static let steamFallbackFieldLabel = "Steam Guard TOTP"

    /// Builds a deterministic Credential Exchange export payload from vault credentials.
    ///
    /// Tombstoned credentials (`deleted.value == true`) are strictly excluded.
    public static func build(
        from credentials: [Credential],
        vaultID: UUID,
        accountName: String = defaultExporterDisplayName,
        now: Date = Date()
    ) -> CredentialExchangeExportPayload {
        let liveCredentials = credentials
            .filter { !$0.deleted.value }
            .sorted { lhs, rhs in
                let titleOrder = lhs.title.value.localizedStandardCompare(rhs.title.value)
                if titleOrder != .orderedSame {
                    return titleOrder == .orderedAscending
                }
                if lhs.title.value != rhs.title.value {
                    return lhs.title.value < rhs.title.value
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }

        var summary = CredentialExchangeExportPayload.ExportSummary()
        var items: [CredentialExchangeExportPayload.Item] = []
        items.reserveCapacity(liveCredentials.count)

        for credential in liveCredentials {
            let (validURLs, skippedURLs) = validatedURLs(from: credential.urls.value)
            summary.skippedInvalidURLCount += skippedURLs

            var entries: [CredentialExchangeExportPayload.CredentialEntry] = []

            let username = credential.username.value
            let password = credential.password.value
            if !username.isEmpty || !password.isEmpty {
                entries.append(.basicAuthentication(
                    username: username.isEmpty ? nil : username,
                    password: password.isEmpty ? nil : password
                ))
            }

            var exportedCustomFields: [CredentialExchangeExportPayload.CustomFieldExport] = credential.customFields.value
                .compactMap { field in
                    let label = field.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !label.isEmpty || !field.value.isEmpty else { return nil }
                    return CredentialExchangeExportPayload.CustomFieldExport(
                        label: label.isEmpty ? "Field" : label,
                        value: field.value,
                        isConcealed: field.isSecret
                    )
                }

            let rawTOTP = credential.totpSecret.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawTOTP.isEmpty, let parsedTOTP = TOTP(rawTOTP) {
                if parsedTOTP.isSteam {
                    if !parsedTOTP.secret.isEmpty {
                        exportedCustomFields.append(.init(
                            label: steamFallbackFieldLabel,
                            value: rawTOTP,
                            isConcealed: true
                        ))
                        summary.steamFallbackCount += 1
                    }
                } else {
                    let metadata = extractOTPMetadata(from: rawTOTP)
                    let fallbackUserName = username.isEmpty ? nil : username
                    if let mapped = mapTOTP(
                        parsedTOTP,
                        userName: metadata.userName ?? fallbackUserName,
                        issuer: metadata.issuer
                    ) {
                        entries.append(.totp(mapped))
                        summary.totpCount += 1
                    }
                }
            }

            if !credential.notes.value.isEmpty {
                entries.append(.note(credential.notes.value))
            }

            if !exportedCustomFields.isEmpty {
                entries.append(.customFields(exportedCustomFields))
            }

            let timestamps = fieldDates(for: credential)
            let resolvedTitle = resolvedTitle(for: credential, urls: validURLs)
            let tags = credential.tags.value
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            items.append(CredentialExchangeExportPayload.Item(
                id: uuidData(credential.id),
                created: timestamps.created,
                lastModified: timestamps.lastModified,
                title: resolvedTitle,
                subtitle: nil,
                favorite: credential.favorite.value,
                urls: validURLs,
                credentials: entries,
                tags: tags
            ))
        }

        summary.itemCount = items.count

        let resolvedAccountName = accountName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveAccountName = resolvedAccountName.isEmpty ? defaultExporterDisplayName : resolvedAccountName

        let account = CredentialExchangeExportPayload.Account(
            id: uuidData(vaultID),
            userName: effectiveAccountName,
            email: "",
            fullName: effectiveAccountName,
            items: items
        )

        return CredentialExchangeExportPayload(
            exporterRelyingPartyIdentifier: defaultRelyingPartyIdentifier,
            exporterDisplayName: defaultExporterDisplayName,
            timestamp: now,
            account: account,
            summary: summary
        )
    }

    /// Maps a parsed RFC 6238 `TOTP` into `TOTPExport`, enforcing non-empty secret bytes and `UInt16` bounds.
    /// Returns `nil` for Steam Guard entries, empty secrets, or out-of-range period/digits.
    public static func mapTOTP(
        _ totp: TOTP,
        userName: String? = nil,
        issuer: String? = nil
    ) -> CredentialExchangeExportPayload.TOTPExport? {
        guard !totp.isSteam,
              !totp.secret.isEmpty,
              (1...Int(UInt16.max)).contains(totp.period),
              (1...Int(UInt16.max)).contains(totp.digits)
        else {
            return nil
        }

        let algorithm: CredentialExchangeExportPayload.TOTPAlgorithm = switch totp.algorithm {
        case .sha1: .sha1
        case .sha256: .sha256
        case .sha512: .sha512
        }

        let cleanUserName = userName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanIssuer = issuer?.trimmingCharacters(in: .whitespacesAndNewlines)

        return CredentialExchangeExportPayload.TOTPExport(
            secret: totp.secret,
            period: UInt16(totp.period),
            digits: UInt16(totp.digits),
            userName: cleanUserName.flatMap { $0.isEmpty ? nil : $0 },
            algorithm: algorithm,
            issuer: cleanIssuer.flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    /// Validates a single URL string, strictly allowing only `http` and `https` URLs.
    public static func validatedURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil
        else {
            return nil
        }

        let candidate: String
        if trimmed.contains("://") {
            guard let initial = URLComponents(string: trimmed),
                  let scheme = initial.scheme?.lowercased(),
                  scheme == "http" || scheme == "https"
            else {
                return nil
            }
            candidate = trimmed
        } else {
            if hasNonWebScheme(trimmed) {
                return nil
            }
            candidate = "https://\(trimmed)"
        }

        guard URLMatcher.site(candidate) != nil,
              var components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil
        else {
            return nil
        }

        components.scheme = scheme
        return components.url
    }

    // MARK: Helpers

    private static func validatedURLs(from rawURLs: [String]) -> (valid: [URL], skipped: Int) {
        var valid: [URL] = []
        var seen = Set<String>()
        var skipped = 0

        for raw in rawURLs {
            guard let url = validatedURL(raw) else {
                skipped += 1
                continue
            }
            if seen.insert(url.absoluteString).inserted {
                valid.append(url)
            }
        }
        return (valid, skipped)
    }

    /// Detects strings like `javascript:alert(1)`, `javascript:123`, `mailto:a@b`, `file:/etc/passwd`, `data:...`, `tel:555`
    /// while permitting schemeless `host:port` forms such as `example.com:8443` or `localhost:3000/login`.
    private static func hasNonWebScheme(_ trimmed: String) -> Bool {
        let authorityEnd = trimmed.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? trimmed.endIndex
        let authority = trimmed[..<authorityEnd]
        guard let colon = authority.firstIndex(of: ":") else { return false }

        // Bracketed IPv6 literal like `[::1]:8080`
        if authority.hasPrefix("[") {
            return false
        }

        let beforeColon = authority[..<colon]
        let afterColon = authority[authority.index(after: colon)...]

        // Only treat `before:after` as `host:port` if `after` is a valid TCP port and `before` looks like a host.
        guard !afterColon.isEmpty,
              afterColon.allSatisfy({ $0.isASCII && $0.isNumber }),
              let port = Int(afterColon), (1...65535).contains(port)
        else {
            return true
        }

        let loweredHost = beforeColon.lowercased()
        let looksLikeHost = loweredHost == "localhost" || loweredHost.contains(".")
        return !looksLikeHost
    }

    private static func extractOTPMetadata(from raw: String) -> (issuer: String?, userName: String?) {
        guard raw.lowercased().hasPrefix("otpauth://"),
              let components = URLComponents(string: raw),
              components.host?.lowercased() == "totp"
        else {
            return (nil, nil)
        }

        let queryIssuer = components.queryItems?
            .first(where: { $0.name.lowercased() == "issuer" })?
            .value?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let rawPath = components.path.hasPrefix("/") ? String(components.path.dropFirst()) : components.path
        let trimmedPath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)

        var pathIssuer: String?
        var pathAccount: String?
        if let colon = trimmedPath.firstIndex(of: ":") {
            let lhs = trimmedPath[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
            let rhs = trimmedPath[trimmedPath.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            pathIssuer = lhs.isEmpty ? nil : lhs
            pathAccount = rhs.isEmpty ? nil : rhs
        } else if !trimmedPath.isEmpty {
            pathAccount = trimmedPath
        }

        let issuer = (queryIssuer?.isEmpty == false ? queryIssuer : nil) ?? pathIssuer
        return (issuer, pathAccount)
    }

    private static func fieldDates(for credential: Credential) -> (created: Date, lastModified: Date) {
        let stamps = [
            credential.title.stamp,
            credential.urls.stamp,
            credential.username.stamp,
            credential.password.stamp,
            credential.notes.stamp,
            credential.totpSecret.stamp,
            credential.customFields.stamp,
            credential.tags.stamp,
            credential.favorite.stamp,
            credential.deleted.stamp,
        ]
        let nonZero = stamps.filter { $0.millis > 0 }
        let createdStamp = nonZero.min() ?? stamps.min()!
        let lastModifiedStamp = credential.lastModified
        return (created: createdStamp.date, lastModified: max(createdStamp.date, lastModifiedStamp.date))
    }

    private static func resolvedTitle(for credential: Credential, urls: [URL]) -> String {
        let trimmed = credential.title.value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let host = urls.first?.host, !host.isEmpty { return host }
        let user = credential.username.value.trimmingCharacters(in: .whitespacesAndNewlines)
        return user.isEmpty ? "Untitled" : user
    }

    private static func uuidData(_ uuid: UUID) -> Data {
        withUnsafeBytes(of: uuid.uuid) { Data($0) }
    }
}
