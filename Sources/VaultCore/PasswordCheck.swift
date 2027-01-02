import Foundation

/// The logins whose password or website should be changed, and why. A login can be in every list. Passwords are compared by
/// their bytes: another Unicode spelling is another password.
public struct PasswordCheck: Sendable {
    public struct Exposed: Sendable {
        public let login: Credential
        /// How often the password was seen in breaches.
        public let count: Int
    }

    public struct Weak: Sendable {
        public let login: Credential
        public let strength: PasswordStrength
    }

    public let exposed: [Exposed]
    /// Each group has one password, and at least two logins.
    public let reused: [[Credential]]
    public let weak: [Weak]
    /// Addresses saved with http, and their logins.
    public let insecure: [(login: Credential, website: InsecureWebsite)]
    /// Logins without a one-time code for a site that takes them.
    public private(set) var withoutCode: [(login: Credential, site: TwoFactorSite)]
    /// How many different passwords the logins have.
    public let total: Int
    /// How many of them have no answer: nothing is known about whether they are exposed.
    public let unchecked: Int

    /// `answers` says of passwords, as their UTF-8 bytes, how often each was seen in breaches: 0 for never.
    /// In a cancelled task it stops early, and what it has then is not to be used.
    public init(_ logins: [Credential], answers: [Data: Int] = [:]) {
        var groups: [Data: Int] = [:], grouped: [[Credential]] = []
        var exposed: [Exposed] = [], weak: [Weak] = [], insecure: [(Credential, InsecureWebsite)] = [], unchecked = 0
        var withoutCode: [(Credential, TwoFactorSite)] = []
        for login in logins where !login.password.value.isEmpty {
            if Task.isCancelled { break }
            let password = Data(login.password.value.utf8), count = answers[password]
            if let group = groups[password] {
                grouped[group].append(login)
            } else {
                groups[password] = grouped.count
                grouped.append([login])
                if count == nil { unchecked += 1 }
            }
            if let count, count > 0 { exposed.append(Exposed(login: login, count: count)) }
            let strength = PasswordStrength(login)
            if strength.level == .weak { weak.append(Weak(login: login, strength: strength)) }
            insecure += InsecureWebsite.all(of: login).map { (login, $0) }
            if let site = login.siteWithUnusedCodes { withoutCode.append((login, site)) }
        }
        self.exposed = exposed
        self.weak = weak
        self.insecure = insecure
        self.withoutCode = withoutCode
        self.unchecked = unchecked
        reused = grouped.filter { $0.count > 1 }
        total = grouped.count
    }

    /// Without the logins whose code the user keeps elsewhere.
    public func hiding(codesOf logins: Set<UUID>) -> PasswordCheck {
        var check = self
        check.withoutCode.removeAll { logins.contains($0.login.id) }
        return check
    }
}
