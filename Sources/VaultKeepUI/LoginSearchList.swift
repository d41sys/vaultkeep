#if os(macOS)
import SwiftUI
import VaultCore

/// A search and the logins it finds, on one quiet surface with a line between them and no ring, for the windows that ask
/// which login gets something. Nothing is chosen until the user chooses.
struct LoginSearchList: View {
    @Binding var query: String
    @Binding var selection: UUID?
    /// What the search finds.
    let sections: [VKRowSection<Credential>]
    /// How many logins there are to search. The list keeps the height of all of them, up to `visibleRows`, so the
    /// window does not move while one types.
    let loginCount: Int
    /// What the titles of the sections add to that height.
    var titlesHeight: CGFloat = 0
    let onActivity: () -> Void
    @FocusState private var searchFocused: Bool

    private static let visibleRows = 7

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: VKSpace.xxs) {
                TextField("Search logins…", text: $query)
                    .accessibilityLabel("Search logins")
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .font(.title3)
                    .focused($searchFocused)
                    .focusedOnAppear($searchFocused)
                    // A login that the search hides must not stay chosen.
                    .onChange(of: query) {
                        selection = nil
                        onActivity()
                    }
                    .vkMovesSelection(from: selection, in: sections.flatMap(\.items).map(\.id)) { select($0) }
                if !query.isEmpty {
                    VKIconButton(title: "Clear search", systemImage: "xmark.circle.fill") { query = "" }
                }
            }
            .padding(.leading, VKSpace.sm)
            .padding(.trailing, VKSpace.inset)
            .frame(height: VKLayout.metadataRowHeight)

            Divider()

            list
                .frame(height: height)
        }
        .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.md + VKSpace.inset))
    }

    private var height: CGFloat {
        let rows = CGFloat(max(loginCount, 1)) * VKLayout.rowHeight + titlesHeight
        return min(rows, CGFloat(Self.visibleRows) * VKLayout.rowHeight) + 2 * VKSpace.inset
    }

    private func select(_ id: UUID) {
        selection = id
        onActivity()
    }

    @ViewBuilder private var list: some View {
        if sections.allSatisfy(\.items.isEmpty) {
            Text(loginCount == 0 ? "VaultKeep has no logins yet." : "No login matches your search.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VKSelectableList(rows: VKSelectableRows(
                sections: sections, selection: selection, onSelect: { select($0.id) }
            ) { credential, _ in
                LoginRow(credential: credential, accountAlignment: .trailing) {} trailing: {}
            } menu: { _ in EmptyView() })
        }
    }
}
#endif
