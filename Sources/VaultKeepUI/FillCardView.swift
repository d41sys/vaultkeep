#if os(macOS)
import SwiftUI
import VaultBrowser
import VaultCore

/// Asks before a page gets a card. No button is the default, and the security code goes along only if its box is ticked,
/// which it never is to begin with.
struct FillCardPrompt: View {
    let request: BrowserCardRequest
    let answer: (BrowserCardDecision) -> Void
    @State private var includesCode = false

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.md) {
            VKTitleRow(pictureSize: MonogramAvatar.Size.medium.dimension) {
                MonogramAvatar(request.card, size: .medium)
            } words: {
                let account = request.card.subtitle
                Text("Fill “\(request.card.displayTitle)”?")
                    .font(.title3.bold())
                if !account.text.isEmpty {
                    Text(account.text)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(account.spoken)
                }
            }

            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text("This page gets the number, name and expiry date:")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                // All of it: this is who can charge the card.
                Text(request.url)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(VKSpace.sm)
            .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.md))

            if request.offersCode {
                Toggle("Also fill the security code", isOn: $includesCode)
                    .toggleStyle(.checkbox)
            }

            HStack(spacing: VKSpace.xs) {
                Spacer()
                Button("Not now", role: .cancel) { answer(.decline) }
                    .buttonStyle(.vkSecondary)
                    .keyboardShortcut(.cancelAction)
                // No default button: this window comes to the front while the user may be typing elsewhere.
                Button("Fill card") { answer(.fill(includingCode: includesCode)) }
                    .buttonStyle(.vkPrimary)
            }
        }
        .padding(VKSpace.lg)
    }
}
#endif
