import Foundation
import Observation
import VaultCore

/// The logins used last on this device. It is no part of the vault, so it is never synced, exported or in a backup of it.
/// What is kept is a list of identifiers, encrypted with the key of the vault.
@MainActor @Observable
public final class RecentItems {
    /// Off forgets the list.
    public var isOn: Bool {
        didSet {
            defaults.set(isOn, forKey: Self.switchKey)
            if !isOn { clear() }
        }
    }

    /// Read only when it is asked for: nothing of it is in memory while the vault is locked.
    private var sealed: Data? {
        didSet { defaults.set(sealed, forKey: Self.listKey) }
    }

    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let defaults: UserDefaults
    private static let switchKey = "VaultKeepShowsRecentItems", listKey = "VaultKeepRecentItems"
    private static let purpose = "recent-items"
    /// More than are shown, because some may be archived or deleted later.
    private static let kept = 20

    public init(session: VaultSession, defaults: UserDefaults) {
        self.session = session
        self.defaults = defaults
        isOn = defaults.object(forKey: Self.switchKey) as? Bool ?? true
        sealed = defaults.data(forKey: Self.listKey)
    }

    /// The last used one first. Some may be gone from the vault.
    public var ids: [UUID] {
        guard let sealed, let data = session.vault?.open(sealed, for: Self.purpose) else { return [] }
        return (try? JSONDecoder().decode([UUID].self, from: data)) ?? []
    }

    /// Call when the user copied something of a login or had it filled in.
    public func noteUse(of id: UUID) {
        guard isOn, let vault = session.vault, vault[id]?.isLoginInUse == true else { return }
        let ids = ids
        guard ids.first != id else { return }
        let new = ([id] + ids.filter { $0 != id }).prefix(Self.kept)
        // Not worth a message: the list is only a convenience.
        if let data = try? JSONEncoder().encode(Array(new)), let sealed = try? vault.seal(data, for: Self.purpose) {
            self.sealed = sealed
        }
    }

    public func clear() { sealed = nil }
}
