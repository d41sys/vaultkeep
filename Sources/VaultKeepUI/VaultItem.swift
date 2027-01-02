#if os(macOS)
import SwiftUI
import VaultCore

/// A page of the main window besides the search, listed there like a login.
enum VaultTool: CaseIterable, Identifiable {
    case codes, paste, generated, check, files, doubles, devices, deleted

    var id: Self { self }

    var title: String {
        switch self {
        case .codes: "One-Time Codes"
        case .paste: "Paste & Parse"
        case .generated: "Generated Passwords"
        case .check: "Password Check"
        case .files: "Passwords in Files"
        case .doubles: "Double Logins"
        case .devices: "Devices & Sync"
        case .deleted: "Recently Deleted"
        }
    }

    var systemImage: String {
        switch self {
        case .codes: "clock"
        case .paste: "text.bubble"
        case .generated: "wand.and.stars"
        case .check: "checkmark.shield"
        case .files: "doc.text.magnifyingglass"
        case .doubles: "square.on.square"
        case .devices: "laptopcomputer.and.iphone"
        case .deleted: "trash"
        }
    }

    var summary: String {
        switch self {
        case .codes: "Every one-time code on one page, running. Type to find one and press Return to copy it."
        case .paste: "Turn notes, messages or exports into logins. Everything is read on this Mac."
        case .generated: "Passwords generated in Chrome or in the app, also when no login was saved."
        case .check: "Find weak and reused passwords, unsafe websites and missing one-time codes, and ask whether a password is in a known breach."
        case .files: "Look through a folder for files that hold passwords in plain text, such as old exports."
        case .doubles: "Find accounts that are saved twice, compare them and make them one."
        case .devices: "Sync directly between your own devices. Nothing passes through a server."
        case .deleted: "Put back what you deleted in the last \(Credential.daysInTrash) days."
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

    /// What the next key works on. The first row until the user moves, so that Return always has a target. A selected item
    /// stays when a change takes it out of the list, and once it is gone nothing is selected: the next key must not work
    /// on another one.
    static func current(_ selection: ID?, in items: [VaultItem], saved: (UUID) -> Credential?) -> VaultItem? {
        guard let selection else { return items.first }
        if let item = items.first(where: { $0.id == selection }) { return item }
        if case .login(let id) = selection { return saved(id).map(VaultItem.login) }
        return nil
    }

    /// What to select once `id` leaves the list: the saved item beside it. Never a tool, which the next Return would
    /// open: without such an item `id` stays, and nothing is selected.
    static func selection(afterRemoving id: ID, from items: [VaultItem]) -> ID {
        items.filter { if case .login = $0 { true } else { false } }.map(\.id).neighbor(of: id) ?? id
    }

    /// Favorites, other items and tools; while searching, one list of items with the best matches first.
    static func sections(_ credentials: [Credential], filter: VaultFilter, order: LoginOrder,
                         search: String) -> [VKRowSection<VaultItem>] {
        let query = ItemSearch(search)
        let logins = credentials.filter(filter.includes).ordered(by: order).matching(query)
        let tools = filter == .all ? VaultTool.allCases.filter { query.matches(name: $0.title) } : []
        var sections: [VKRowSection<VaultItem>] = []
        func add(_ title: String, _ items: [VaultItem]) {
            if !items.isEmpty { sections.append(VKRowSection(title: title, items: items)) }
        }
        if filter == .all, query.isEmpty {
            add("Favorites", logins.filter(\.favorite.value).map(VaultItem.login))
            add("Items", logins.filter { !$0.favorite.value }.map(VaultItem.login))
        } else {
            add(query.isEmpty ? filter.title : "Results", logins.map(VaultItem.login))
        }
        if !tools.isEmpty {
            let section = VKRowSection(title: "Tools", items: tools.map(VaultItem.tool))
            // Return runs the first row: a tool typed by name must not copy the password of a login that only has the
            // text in a tag or address.
            let isToolNamed = !query.isEmpty && !(logins.first?.titleStarts(with: query.words) ?? false)
                && tools.contains { query.words.begins($0.title) }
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
            LoginRow(credential: credential, accountAlignment: .trailing) {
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
                ExpiryMark(item: credential)
            } trailing: {}
        case .tool(let tool):
            HStack(spacing: VKSpace.xs) {
                Image(systemName: tool.systemImage)
                    .font(.callout)
                    .foregroundStyle(.tint)
                    .frame(width: VKLayout.rowIcon, height: VKLayout.rowIcon)
                    .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.xs))
                    // VoiceOver takes a symbol with a checkmark in it for a row that is selected.
                    .accessibilityHidden(true)
                Text(tool.title)
                Spacer(minLength: 0)
            }
            .lineLimit(1)
        }
    }
}

/// A title and the account after it. The account may be all that tells two logins apart, so a long title gives way to
/// it, up to half the row. What a short title leaves free is the account's too.
private struct TitleAndAccount: Layout {
    /// `.trailing` puts the account at the end of the row, `.leading` right after the title.
    let accountAlignment: Alignment

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let title = subviews[0].sizeThatFits(.unspecified), account = subviews[1].sizeThatFits(.unspecified)
        let ideal = title.width + VKSpace.xs + account.width
        let width = proposal.width ?? ideal
        return CGSize(width: width.isFinite ? width : ideal, height: max(title.height, account.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let free = bounds.width - subviews[0].sizeThatFits(.unspecified).width - VKSpace.xs
        let limit = ProposedViewSize(width: min(subviews[1].sizeThatFits(.unspecified).width, max(bounds.width / 2, free)),
                                     height: bounds.height)
        let account = subviews[1].sizeThatFits(limit).width
        let rest = ProposedViewSize(width: max(bounds.width - account - VKSpace.xs, 0), height: bounds.height)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: rest)
        let atEnd = accountAlignment == .trailing
        let x = atEnd ? bounds.maxX : bounds.minX + subviews[0].sizeThatFits(rest).width + VKSpace.xs
        subviews[1].place(at: CGPoint(x: x, y: bounds.midY), anchor: atEnd ? .trailing : .leading, proposal: limit)
    }
}

/// An item on one line: its picture, title with its marks, what tells it apart, and what the caller adds at the end.
struct LoginRow<Marks: View, Trailing: View>: View {
    let credential: Credential
    /// At the trailing edge the accounts of a list end in one line. Beside the title they stay where they are when
    /// `trailing` comes and goes.
    let accountAlignment: Alignment
    @ViewBuilder let marks: Marks
    @ViewBuilder let trailing: Trailing

    var body: some View {
        let account = credential.subtitle
        HStack(spacing: VKSpace.xs) {
            MonogramAvatar(credential, size: .small)
            Group {
                if account.text.isEmpty {
                    title(spoken: credential.displayTitle)
                } else {
                    TitleAndAccount(accountAlignment: accountAlignment) {
                        title(spoken: credential.displayTitle)
                        Text(account.text)
                            .accessibilityLabel(account.spoken)
                            .fontWeight(.regular)
                            .foregroundStyle(.secondary)
                            .truncationMode(.middle)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .lineLimit(1)
    }

    private func title(spoken: String) -> some View {
        HStack(spacing: VKSpace.xxs) {
            Text(credential.displayTitle)
                .accessibilityLabel(spoken)
            marks
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
#endif
