import Foundation

/// What Password Check finds, as the command line tool prints it: which logins and why, and nothing of a password, not
/// even how long it is. Its keys are what `--json` prints. A group that was not looked for is nil.
public struct CheckReport: Codable, Equatable, Sendable {
    /// Each is a group of the page in the app, under the name by which `--only` takes it.
    public enum Group: String, Codable, CaseIterable, Sendable {
        case breached, reused, weak, websites, codes, cards
    }

    public struct Breached: Codable, Equatable, Sendable {
        public var login: CommandLogin
        /// How often the password was seen in breaches.
        public var times: Int
    }

    public struct Weak: Codable, Equatable, Sendable {
        public enum Reason: String, Codable, Sendable {
            case commonPassword = "common-password"
            /// The username or the name of the site.
            case ownName = "own-name"
            case simple

            init(_ guess: PasswordStrength.Guess?) {
                self = switch guess {
                case .commonPassword: .commonPassword
                case .ownName: .ownName
                case nil: .simple
                }
            }
        }

        public var login: CommandLogin
        public var reason: Reason
    }

    public struct Website: Codable, Equatable, Sendable {
        public var login: CommandLogin
        /// As it is saved, with http, but without a password that stands in it.
        public var address: String
    }

    public struct MissingCode: Codable, Equatable, Sendable {
        public var login: CommandLogin
        /// The site that takes one-time codes.
        public var site: String
    }

    public struct ExpiringCard: Codable, Equatable, Sendable {
        public var login: CommandLogin
        public var reason: CardExpiry.Warning
        /// As in `2027-08`. The card is good until the end of that month.
        public var expiry: String
    }

    /// How many logins with a password there are.
    public var checked: Int
    public var breached: [Breached]?
    /// Logins with the same password stand together.
    public var reused: [[CommandLogin]]?
    public var weak: [Weak]?
    public var websites: [Website]?
    public var codes: [MissingCode]?
    /// Cards that ran out or do so within two months, the first to run out first.
    public var cards: [ExpiringCard]?

    /// `items` are those of every kind, for the cards. `counts` says how often passwords were seen in breaches, as UTF-8; nil if nobody asked.
    public init(_ logins: [Credential], items: [Credential], counts: [Data: Int]? = nil, codesElsewhere: Set<UUID> = [],
                today: Date = .now) {
        let check = PasswordCheck(logins, answers: counts ?? [:]).hiding(codesOf: codesElsewhere)
        checked = logins.count { !$0.password.value.isEmpty }
        if counts != nil { breached = check.exposed.map { .init(login: .init($0.login), times: $0.count) } }
        reused = check.reused.map { $0.map(CommandLogin.init) }
        weak = check.weak.map { .init(login: .init($0.login), reason: .init($0.strength.guess)) }
        websites = check.insecure.map { .init(login: .init($0.login), address: $0.website.address.hidingUserInfo) }
        codes = check.withoutCode.map { .init(login: .init($0.login), site: $0.site.domain) }
        cards = items.compactMap { item in
            guard let expiry = item.expiryToWarnOf(on: today), let reason = expiry.warning(on: today) else { return nil }
            return .init(login: .init(item), reason: reason, expiry: String(format: "%04d-%02d", expiry.year, expiry.month))
        }.sorted { $0.expiry < $1.expiry }
    }

    /// The same without the other groups.
    public func only(_ groups: Set<Group>) -> CheckReport {
        var report = self
        if !groups.contains(.breached) { report.breached = nil }
        if !groups.contains(.reused) { report.reused = nil }
        if !groups.contains(.weak) { report.weak = nil }
        if !groups.contains(.websites) { report.websites = nil }
        if !groups.contains(.codes) { report.codes = nil }
        if !groups.contains(.cards) { report.cards = nil }
        return report
    }

    public var isClean: Bool {
        [breached?.isEmpty, reused?.isEmpty, weak?.isEmpty, websites?.isEmpty, codes?.isEmpty, cards?.isEmpty].allSatisfy { $0 != false }
    }
}

#if os(macOS)
extension CheckReport {
    /// How often the passwords of `logins` were seen in breaches. Uses the Internet, see `PwnedPasswords`.
    public static func breaches(of logins: [Credential],
                                configure: (URLSessionConfiguration) -> Void = { _ in }) async throws(CommandError) -> [Data: Int] {
        let passwords = Set(logins.map(\.password.value).filter { !$0.isEmpty }.map { Data($0.utf8) })
        do {
            return try await PwnedPasswords.counts(for: Array(passwords), configure: configure)
        } catch {
            throw .breachesUnknown(isOffline: error == .offline)
        }
    }
}
#endif
