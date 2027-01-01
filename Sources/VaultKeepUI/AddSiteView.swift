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

            if let original = request.original {
                Label("This is not \(original), where you have a login. Its address only looks like it. Add it only if you trust this site.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(VKTextColor.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            LoginSearchList(query: $query, selection: $selection,
                            sections: [VKRowSection(title: nil, items: results)], loginCount: logins.count,
                            onActivity: onActivity)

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
}
#endif
