#if os(macOS)
import SwiftUI
import VaultBrowser
import VaultCore

/// Asks with what the user signs in to the site of the browser's page, when it is not with a password. Nothing is chosen
/// for the user, and no button answers to a bare Return.
struct ProviderPrompt: View {
    let request: BrowserAddSiteRequest
    let answer: (BrowserProvider?) -> Void
    @State private var choice: String?
    @State private var other = ""
    @State private var account = ""
    @FocusState private var otherFocused: Bool

    private static let known = ["Google", "Apple", "Microsoft", "GitHub", "Facebook"]
    /// No provider is called this.
    private static let another = ""

    var body: some View {
        let name = (choice == Self.another ? other : choice ?? "").trimmingCharacters(in: .whitespaces)
        VStack(alignment: .leading, spacing: VKSpace.md) {
            VKTitleRow(pictureSize: MonogramAvatar.Size.medium.dimension) {
                MonogramAvatar(title: host, seed: host, size: .medium)
            } words: {
                Text("How do you sign in here?")
                    .font(.title3.bold())
                Text(request.url)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if let original = request.original {
                Label("This is not \(original), where you have a login. Its address only looks like it. Save this only if you trust this site.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(VKTextColor.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: VKSpace.xs) {
                Picker("Sign in with", selection: $choice) {
                    ForEach(Self.known, id: \.self) { Text($0).tag(String?.some($0)) }
                    Text("Another").tag(String?.some(Self.another))
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                if choice == Self.another {
                    TextField("Name of the service", text: $other)
                        .focused($otherFocused)
                        .vkField("Name of the service")
                        .onAppear { otherFocused = true }
                }
                TextField("Account there, if you want to note it", text: $account)
                    .autocorrectionDisabled()
                    .vkField("Account")
            }

            Text("VaultKeep saves this as a login without a password and reminds you on this site.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: VKSpace.xs) {
                Spacer()
                Button("Cancel", role: .cancel) { answer(nil) }
                    .buttonStyle(.vkSecondary)
                    .keyboardShortcut(.cancelAction)
                Button("Save") { answer(BrowserProvider(name: name, account: account)) }
                    .buttonStyle(.vkPrimary)
                    .vkShortcut(.return, for: [name, account])
                    .help("Save (⌘↵)")
                    .disabled(name.isEmpty)
            }
        }
        .padding(VKSpace.lg)
    }

    private var host: String { URLMatcher.site(request.url)?.host ?? request.url }
}
#endif
