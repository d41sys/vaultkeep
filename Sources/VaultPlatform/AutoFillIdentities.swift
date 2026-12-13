import AuthenticationServices
import VaultCore

/// Publishes the vault's logins to the system AutoFill identity store, so QuickType and the password menu can
/// offer them before the extension is unlocked. Identities carry only host, username and record id; secrets
/// stay in the vault.
public enum AutoFillIdentities {
    /// One entry the identity store will hold. `recordIdentifier` is the credential's UUID string.
    public struct Entry: Hashable, Sendable {
        public enum Kind: Hashable, Sendable { case password, oneTimeCode }
        public var kind: Kind
        /// Registrable host as normalised by `URLMatcher.site` (lowercased, no `www.`).
        public var host: String
        /// Username for passwords; for one-time codes, the username or else the title.
        public var label: String
        public var recordIdentifier: String
        public var rank: Int

        public init(kind: Kind, host: String, label: String, recordIdentifier: String, rank: Int) {
            self.kind = kind
            self.host = host
            self.label = label
            self.recordIdentifier = recordIdentifier
            self.rank = rank
        }
    }

    public struct IdentityDelta: Equatable, Sendable {
        public var added: [Entry]
        public var removed: [Entry]

        public var isEmpty: Bool { added.isEmpty && removed.isEmpty }

        public init(added: [Entry], removed: [Entry]) {
            self.added = added
            self.removed = removed
        }
    }

    /// Computes the incremental additions and removals between two snapshots, preserving deterministic input order.
    public static func diff(from previous: [Entry], to next: [Entry]) -> IdentityDelta {
        let previousSet = Set(previous)
        let nextSet = Set(next)

        var seenRemoved = Set<Entry>()
        var removed: [Entry] = []
        for entry in previous where !nextSet.contains(entry) && seenRemoved.insert(entry).inserted {
            removed.append(entry)
        }

        var seenAdded = Set<Entry>()
        var added: [Entry] = []
        for entry in next where !previousSet.contains(entry) && seenAdded.insert(entry).inserted {
            added.append(entry)
        }

        return IdentityDelta(added: added, removed: removed)
    }

    /// One password entry per distinct (host, username) of each live credential with a password, and one
    /// one-time-code entry per host of each credential whose TOTP secret parses. Credentials without a
    /// parseable URL produce nothing. Favourites rank above the rest.
    public static func entries(for credentials: [Credential]) -> [Entry] {
        var result: [Entry] = []
        var seen = Set<Entry>()
        for c in credentials where !c.deleted.value {
            let hosts = c.urls.value.compactMap { URLMatcher.site($0)?.host }
            let rank = c.favorite.value ? 1 : 0
            let id = c.id.uuidString
            func add(_ entry: Entry) { if seen.insert(entry).inserted { result.append(entry) } }
            for host in hosts {
                if !c.password.value.isEmpty {
                    add(Entry(kind: .password, host: host, label: c.username.value, recordIdentifier: id, rank: rank))
                }
                if TOTP(c.totpSecret.value) != nil {
                    let label = c.username.value.isEmpty ? c.title.value : c.username.value
                    add(Entry(kind: .oneTimeCode, host: host, label: label, recordIdentifier: id, rank: rank))
                }
            }
        }
        return result
    }

    public static func identity(_ entry: Entry) -> any ASCredentialIdentity {
        let service = ASCredentialServiceIdentifier(identifier: entry.host, type: .domain)
        switch entry.kind {
        case .password:
            let identity = ASPasswordCredentialIdentity(serviceIdentifier: service, user: entry.label,
                                                        recordIdentifier: entry.recordIdentifier)
            identity.rank = entry.rank
            return identity
        case .oneTimeCode:
            let identity = ASOneTimeCodeCredentialIdentity(serviceIdentifier: service, label: entry.label,
                                                           recordIdentifier: entry.recordIdentifier)
            identity.rank = entry.rank
            return identity
        }
    }

    /// Publishes `next` to the system AutoFill identity store, using incremental remove-then-save updates when
    /// `previous` is provided and the store supports them; otherwise replaces all identities. Returns false when
    /// this app is not enabled as an AutoFill provider.
    @discardableResult
    public static func sync(from previous: [Entry]?, to next: [Entry]) async throws -> Bool {
        let store = ASCredentialIdentityStore.shared
        let state = await store.state()
        guard state.isEnabled else { return false }
        guard let previous, state.supportsIncrementalUpdates else {
            try await store.replaceCredentialIdentities(next.map(identity))
            return true
        }
        let delta = diff(from: previous, to: next)
        if !delta.removed.isEmpty {
            try await store.removeCredentialIdentities(delta.removed.map(identity))
        }
        if !delta.added.isEmpty {
            try await store.saveCredentialIdentities(delta.added.map(identity))
        }
        return true
    }

    /// Replaces every identity in the store with the vault's current ones. Does nothing (and returns false)
    /// when the user has not enabled this app as an AutoFill provider.
    @discardableResult
    public static func rebuild(from credentials: [Credential]) async throws -> Bool {
        let store = ASCredentialIdentityStore.shared
        guard await store.state().isEnabled else { return false }
        try await store.replaceCredentialIdentities(entries(for: credentials).map(identity))
        return true
    }

    /// Removes every identity, e.g. after the vault is deleted.
    public static func removeAll() async throws {
        let store = ASCredentialIdentityStore.shared
        guard await store.state().isEnabled else { return }
        try await store.removeAllCredentialIdentities()
    }
}
