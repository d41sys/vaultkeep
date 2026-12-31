#if os(macOS)
import SwiftUI
import VaultBrowser
import VaultCore

/// Asks which login gets the site of the browser's page. Nothing is chosen for the user, and no button is the default.
struct AddSitePrompt: View {
    let request: BrowserAddSiteRequest
    let logins: [Credential]
    let onActivity: () -> Void
    let answer: (UUID?) -> Void
    @State private var query = ""
    @State private var selection: UUID?
    @FocusState private var searchFocused: Bool

    /// The list keeps the height of all the logins, up to this many rows, so the window does not move while one types.
    private static let visibleRows = 7

    var body: some View {
        let results = logins.matching(SearchQuery(query))
        let chosen = results.first { $0.id == selection }
        let refused = chosen.map { CredentialDraft($0).mustNotRemember(request.url) } ?? false
        VStack(alignment: .leading, spacing: VKSpace.md) {
            VKTitleRow(pictureSize: MonogramAvatar.Size.medium.dimension) {
                MonogramAvatar(title: host, seed: host, size: .medium)
            } words: {
                Text("Add this site to a login")
                    .font(.title3.bold())
                // All of it: this is where the chosen password will be filled.
                Text(request.url)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            // One quiet surface for the search and what it finds, with a line between them and no ring.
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
                        .vkMovesSelection(from: selection, in: results.map(\.id)) { select($0) }
                    if !query.isEmpty {
                        VKIconButton(title: "Clear search", systemImage: "xmark.circle.fill") { query = "" }
                    }
                }
                .padding(.leading, VKSpace.sm)
                .padding(.trailing, VKSpace.inset)
                .frame(height: VKLayout.metadataRowHeight)

                Divider()

                list(results)
                    .frame(height: CGFloat(min(max(logins.count, 1), Self.visibleRows)) * VKLayout.rowHeight
                        + 2 * VKSpace.inset)
            }
            .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.md + VKSpace.inset))

            if refused, let chosen {
                Label("“\(chosen.displayTitle)” has an https address, so VaultKeep does not add this http one. Others on your network can read and change an http page.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(VKTextColor.warning)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("VaultKeep will fill the chosen login on this site from then on.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: VKSpace.xs) {
                Button("Cancel", role: .cancel) { answer(nil) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                // Not a bare Return: one already on its way must not add anything.
                Button("Add site") { answer(chosen?.id) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Add this site to the chosen login (⌘↵)")
                    .disabled(chosen == nil || refused)
            }
            .buttonStyle(.vkSecondary)
        }
        .padding(VKSpace.lg)
    }

    private var host: String { URLMatcher.site(request.url)?.host ?? request.url }

    private func select(_ id: UUID) {
        selection = id
        onActivity()
    }

    @ViewBuilder private func list(_ results: [Credential]) -> some View {
        if results.isEmpty {
            Text(logins.isEmpty ? "VaultKeep has no logins yet." : "No login matches your search.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VKSelectableList(rows: VKSelectableRows(
                sections: [VKRowSection(title: nil, items: results)], selection: selection,
                onSelect: { select($0.id) }
            ) { credential, _ in
                LoginRow(credential: credential, accountAlignment: .trailing) {} trailing: {}
            } menu: { _ in EmptyView() })
        }
    }
}
#endif
