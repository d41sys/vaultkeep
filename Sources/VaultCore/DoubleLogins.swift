import Foundation

/// Logins that are likely one account saved several times: they have the same username, whatever its case and the spaces
/// around it, and a website of one covers a website of another, as `URLMatcher.match` has it. At least two.
public struct DoubleLogins: Identifiable, Sendable {
    /// The one with the newest password first.
    public let logins: [Credential]

    public var ids: Set<UUID> { Set(logins.map(\.id)) }
    public var id: String { ids.map(\.uuidString).min() ?? "" }

    /// The groups among `logins`, in the order of their first login there.
    public static func groups(of logins: [Credential]) -> [DoubleLogins] {
        struct Place: Hashable {
            let user: String, host: String, port: Int?
        }
        // Each login points to an earlier one of its group, or to itself.
        var leader = Array(logins.indices)
        func first(_ index: Int) -> Int {
            var index = index
            while leader[index] != index {
                leader[index] = leader[leader[index]]
                index = leader[index]
            }
            return index
        }
        func join(_ a: Int, _ b: Int) {
            let a = first(a), b = first(b)
            leader[max(a, b)] = min(a, b)
        }

        var places: [Place: Int] = [:]
        var covered: [(place: Place, login: Int)] = []
        for (index, login) in logins.enumerated() where login.kind == .login {
            let user = login.username.value.usernameKey
            for site in login.urls.value.addresses.compactMap({ URLMatcher.site($0) }) {
                let place = Place(user: user, host: site.host, port: site.port)
                if let other = places[place] { join(index, other) } else { places[place] = index }
                for parent in URLMatcher.parents(of: site.host) {
                    covered.append((Place(user: user, host: parent, port: site.port), index))
                }
            }
        }
        for (place, login) in covered {
            if let other = places[place] { join(login, other) }
        }

        var members: [Int: [Credential]] = [:]
        for index in logins.indices { members[first(index), default: []].append(logins[index]) }
        return logins.indices.compactMap { members[$0] }.filter { $0.count > 1 }.map { group in
            DoubleLogins(logins: group.sorted { $0.password.stamp > $1.password.stamp })
        }
    }
}

/// A login with what others of the same account have besides. Nothing of it is changed: another password goes to its old
/// ones, another one-time code to a secret field, and other notes below its own.
public struct JoinedLogin: Sendable {
    public let draft: CredentialDraft
    public let oldPasswords: [PasswordHistoryEntry]
    /// What it cannot take, such as an http address while it has an https one.
    public let leftOut: [Omission.What]
    /// The logins have several one-time codes. That can be two accounts after all, so the user is asked.
    public let hasSeveralCodes: Bool

    public init(keeping kept: Credential, with others: [Credential]) {
        var login = FilledLogin(kept)
        var rows: [ImportPreview.Addition] = [], old: [ImportPreview.Addition] = []
        for (number, other) in others.enumerated() {
            var draft = CredentialDraft(other)
            draft.username = kept.username.value
            let password = draft.password
            if !login.draft.password.isEmpty { draft.password = "" }
            let used = password.isEmpty ? [] : [PasswordHistoryEntry(password: password, stamp: other.password.stamp)]
            rows.append(.init(number: number, draft: draft, history: used))
            old.append(.init(number: number, draft: draft, history: other.passwordHistory))
            login.take(rows[number])
        }
        // A full history takes the passwords in use before those that were old already.
        let passwords = rows + old
        login.remember(passwords) {}
        draft = login.draft
        oldPasswords = login.addedPasswords

        var addresses: [String] = [], fields = 0
        for row in rows {
            for what in login.leftOut(of: row) {
                switch what {
                case .address(let url): if !addresses.contains(url) { addresses.append(url) }
                case .fields(let count): fields += count
                default: break
                }
            }
        }
        let missing = login.missingPasswords(of: passwords) {}.count
        leftOut = addresses.map { .address($0) } + (fields > 0 ? [.fields(fields)] : [])
            + (missing > 0 ? [.oldPasswords(missing)] : [])

        var codes: [String] = []
        for code in ([kept] + others).map(\.totpSecret.value) where !code.isEmpty {
            if !codes.contains(where: code.isSameCode) { codes.append(code) }
        }
        hasSeveralCodes = codes.count > 1
    }
}

/// Logins that were joined, to take it back.
public struct LoginJoin: Sendable {
    public let kept: UUID
    public let others: [UUID]
    let before: CredentialDraft, after: CredentialDraft

    /// `live` with the values from before, but for those that changed again since.
    func undone(in live: CredentialDraft) -> CredentialDraft {
        var draft = live
        func takeBack<V>(_ field: WritableKeyPath<CredentialDraft, V>, isSame: (V, V) -> Bool) {
            if isSame(live[keyPath: field], after[keyPath: field]) { draft[keyPath: field] = before[keyPath: field] }
        }
        func takeBack(_ field: WritableKeyPath<CredentialDraft, String>) { takeBack(field) { $0.hasSameBytes(as: $1) } }
        takeBack(\.title); takeBack(\.urls) { $0.hasSameBytes(as: $1) }; takeBack(\.notes)
        takeBack(\.password); takeBack(\.totpSecret); takeBack(\.customFields) { $0.hasSameBytes(as: $1) }
        takeBack(\.tags) { $0.hasSameBytes(as: $1) }; takeBack(\.favorite, isSame: ==)
        return draft
    }
}

extension UnlockedVault {
    /// The changes that give `kept` what `others` have and move these to Recently Deleted. Nil if one of them is gone, or
    /// if they have several one-time codes and the user has not been asked: `joiningCodes`.
    public func join(_ others: [UUID], into kept: UUID, joiningCodes: Bool) -> (LoginBatch, LoginJoin)? {
        let found = others.compactMap { self[$0] }
        guard let login = self[kept], !found.isEmpty, found.count == others.count, !others.contains(kept) else { return nil }
        let joined = JoinedLogin(keeping: login, with: found)
        guard joiningCodes || !joined.hasSeveralCodes else { return nil }
        var batch = LoginBatch(edits: ItemEdits(.setDeleted(true), of: others))
        batch.updated = [.init(id: kept, draft: joined.draft, oldPasswords: joined.oldPasswords)]
        return (batch, LoginJoin(kept: kept, others: others, before: CredentialDraft(login), after: joined.draft))
    }

    /// The changes that take `join` back. The old passwords that the login got stay: another device may have them already.
    public func undo(_ join: LoginJoin) -> LoginBatch {
        var batch = LoginBatch(edits: effective(ItemEdits(.setDeleted(false), of: join.others)))
        if let login = self[join.kept] {
            batch.updated = [.init(id: join.kept, draft: join.undone(in: CredentialDraft(login)))]
        }
        return batch
    }
}
