#if os(macOS)
import SwiftUI
import VaultCore

/// A page of the main window besides the search, listed there like a login.
enum VaultTool: CaseIterable, Identifiable {
    case paste, generated, devices

    var id: Self { self }

    var title: String {
        switch self {
        case .paste: "Paste & Parse"
        case .generated: "Generated Passwords"
        case .devices: "Devices & Sync"
        }
    }

    var systemImage: String {
        switch self {
        case .paste: "text.bubble"
        case .generated: "wand.and.stars"
        case .devices: "laptopcomputer.and.iphone"
        }
    }

    var summary: String {
        switch self {
        case .paste: "Turn notes, messages or exports into logins. Everything is read on this Mac."
        case .generated: "Passwords generated in Chrome, also when the login was never saved."
        case .devices: "Sync directly between your own devices. Nothing passes through a server."
        }
    }
}

/// Which logins the search looks through.
enum VaultFilter: Hashable {
    case all, favorites
    case tag(String)

    var title: String {
        switch self {
        case .all: "All Logins"
        case .favorites: "Favorites"
        case .tag(let tag): tag
        }
    }

    func includes(_ credential: Credential) -> Bool {
        switch self {
        case .all: true
        case .favorites: credential.favorite.value
        case .tag(let tag): credential.tags.value.contains(tag)
        }
    }
}

/// A row of the main window's list.
enum VaultItem: Identifiable {
    case login(Credential)
    case tool(VaultTool)

    enum ID: Hashable {
        case login(UUID)
        case tool(VaultTool)
    }

    var id: ID {
        switch self {
        case .login(let credential): .login(credential.id)
        case .tool(let tool): .tool(tool)
        }
    }

    var title: String {
        switch self {
        case .login(let credential): credential.displayTitle
        case .tool(let tool): tool.title
        }
    }

    /// Favorites, other logins and tools; while searching, one list of logins with the best matches first.
    static func sections(_ credentials: [Credential], filter: VaultFilter, search: String) -> [VKRowSection<VaultItem>] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let logins = credentials.filter(filter.includes).matching(query)
        let tools = filter == .all
            ? VaultTool.allCases.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) } : []
        var sections: [VKRowSection<VaultItem>] = []
        func add(_ title: String, _ items: [VaultItem]) {
            if !items.isEmpty { sections.append(VKRowSection(title: title, items: items)) }
        }
        if filter == .all, query.isEmpty {
            add("Favorites", logins.filter(\.favorite.value).map(VaultItem.login))
            add("Logins", logins.filter { !$0.favorite.value }.map(VaultItem.login))
        } else {
            add(query.isEmpty ? filter.title : "Results", logins.map(VaultItem.login))
        }
        if !tools.isEmpty {
            let section = VKRowSection(title: "Tools", items: tools.map(VaultItem.tool))
            // Return runs the first row: a tool typed by name must not copy the password of a login that only has the
            // text in a tag or address.
            let isToolNamed = !query.isEmpty && !(logins.first?.titleStarts(with: query) ?? false)
                && tools.contains { $0.title.range(of: query, options: [.caseInsensitive, .anchored]) != nil }
            sections.insert(section, at: isToolNamed ? 0 : sections.count)
        }
        return sections
    }
}

struct VaultItemRow: View {
    let item: VaultItem
    let marksFavorite: Bool

    var body: some View {
        switch item {
        case .login(let credential):
            LoginRow(credential: credential) {
                if marksFavorite, credential.favorite.value {
                    Image(systemName: "star.fill")
                        .help("Favorite")
                        .accessibilityLabel("Favorite")
                }
                if credential.totp != nil {
                    Image(systemName: "clock")
                        .help("Has one-time code")
                        .accessibilityLabel("Has one-time code")
                }
            }
        case .tool(let tool):
            HStack(spacing: VKSpace.xs) {
                Image(systemName: tool.systemImage)
                    .font(.callout)
                    .foregroundStyle(.tint)
                    .frame(width: VKLayout.rowIcon, height: VKLayout.rowIcon)
                    .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.xs))
                Text(tool.title)
                Spacer(minLength: 0)
            }
            .lineLimit(1)
        }
    }
}

/// A login on one line: monogram, title, the account beside it, and what the caller adds at the end.
struct LoginRow<Trailing: View>: View {
    let credential: Credential
    @ViewBuilder let trailing: Trailing

    var body: some View {
        let account = credential.username.value.isEmpty ? credential.primaryHost ?? "" : credential.username.value
        HStack(spacing: VKSpace.xs) {
            MonogramAvatar(title: credential.displayTitle, seed: credential.avatarSeed, size: .small)
            Group {
                if account.isEmpty || account == credential.displayTitle {
                    Text(credential.displayTitle)
                } else {
                    // Beside a long title the account would be a sliver, so then the title stands alone.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: VKSpace.xs) {
                            Text(credential.displayTitle)
                                .layoutPriority(1)
                            Text(account)
                                .fontWeight(.regular)
                                .foregroundStyle(.secondary)
                                .truncationMode(.middle)
                                .frame(minWidth: VKLayout.rowAccountMinWidth, idealWidth: VKLayout.rowAccountMinWidth,
                                       maxWidth: .infinity, alignment: .leading)
                        }
                        Text(credential.displayTitle)
                            .accessibilityLabel("\(credential.displayTitle), \(account)")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
    }
}
#endif
