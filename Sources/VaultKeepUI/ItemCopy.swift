import VaultCore

/// What of an item can be copied with one action. Which value it is depends on the kind of the item.
enum ItemCopy: CaseIterable {
    case main, name, code, expiry, pin

    /// What is copied: its name, and the value, made when it is copied because a code expires. Nil when the item has
    /// none.
    func source(in item: Credential) -> (name: String, value: () -> String)? {
        func source(_ name: String, _ value: String?) -> (name: String, value: () -> String)? {
            guard let value, !value.isEmpty else { return nil }
            return (name, { value })
        }
        let card = item.card?.details
        return switch (self, item.kind) {
        case (.main, .login): source("password", item.password.value)
        case (.main, .note): source("text", item.notes.value)
        case (.main, .card): source("number", card.map { CardNumberText.plain($0.number) })
        case (.name, .login): source("username", item.username.value)
        case (.name, .card): source("name on card", card?.holder)
        case (.code, .login): item.totp.map { totp in ("one-time code", { totp.code() }) }
        case (.code, .card): source("security code", card?.code)
        case (.expiry, .card): source("expiry date", card?.expiry)
        case (.pin, .card): source("PIN", card?.pin)
        default: nil
        }
    }

    func systemImage(for kind: ItemKind) -> String {
        switch self {
        case .main: kind.systemImage
        case .name: "person"
        case .code: kind == .card ? "lock" : "clock"
        case .expiry: "calendar"
        case .pin: "circle.grid.3x3"
        }
    }
}
