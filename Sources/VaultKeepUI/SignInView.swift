#if os(macOS)
import SwiftUI
import VaultBrowser
import VaultCore

/// Asks which login Chrome signs in with, where Chrome itself would ask for a username and password. Only one login can be
/// chosen from the start: the only one that fits. No button answers to a bare Return.
struct SignInPrompt: View {
    let request: BrowserSignInRequest
    let onActivity: () -> Void
    let answer: (UUID?) -> Void
    @State private var query = ""
    @State private var selection: UUID?

    var body: some View {
        let only = request.logins.count == 1 ? request.logins.first : nil
        let results = request.logins.matching(SearchQuery(query))
        let chosen = only ?? results.first { $0.id == selection }
        VStack(alignment: .leading, spacing: VKSpace.md) {
            VKTitleRow(pictureSize: MonogramAvatar.Size.medium.dimension) {
                if let only {
                    MonogramAvatar(only, size: .medium)
                } else {
                    MonogramAvatar(title: host, seed: host, size: .medium)
                }
            } words: {
                if let only {
                    let account = only.subtitle
                    Text("Sign in with “\(only.displayTitle)”?")
                        .font(.title3.bold())
                    if !account.text.isEmpty {
                        Text(account.text)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(account.spoken)
                    }
                } else {
                    Text("Choose a login to sign in with")
                        .font(.title3.bold())
                }
            }

            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text("This address asks for a username and password:")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                // All of it: this is who gets them.
                Text(request.url)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(VKSpace.sm)
            .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.md))

            if only == nil {
                LoginSearchList(query: $query, selection: $selection,
                                sections: [VKRowSection(title: nil, items: results)], loginCount: request.logins.count,
                                onActivity: onActivity)
            }

            if !request.isEncrypted {
                warning("The connection is not encrypted. Others on your network can read the password.")
            }
            if request.isOnLocalNetwork {
                warning("On another network, this can be the address of a different device. Sign in only if you are on the network you saved it for.")
            }

            Text("Chrome stays signed in there until you quit it, also while VaultKeep is locked.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: VKSpace.xs) {
                Spacer()
                Button("Cancel", role: .cancel) { answer(nil) }
                    .buttonStyle(.vkSecondary)
                    .keyboardShortcut(.cancelAction)
                    .help("Let Chrome ask instead")
                // Not a bare Return: this window comes to the front while the user may be typing elsewhere.
                Button("Sign in") { answer(chosen?.id) }
                    .buttonStyle(.vkPrimary)
                    .vkShortcut(.return, for: chosen?.id)
                    .help("Sign in (⌘↵)")
                    .disabled(chosen == nil)
            }
        }
        .padding(VKSpace.lg)
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.callout)
            .foregroundStyle(VKTextColor.warning)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var host: String { URLMatcher.site(request.url)?.host ?? request.url }
}
#endif
