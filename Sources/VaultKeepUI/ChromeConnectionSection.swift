#if os(macOS)
import SwiftUI
import VaultBrowser

/// Registers the browser host: one button for the bundled extension, typed extension IDs as an advanced option.
struct ChromeConnectionSection: View {
    /// Registers the host for these extension IDs and returns the files written.
    let register: ([String]) throws -> [URL]
    @Binding var errorMessage: String?
    @State private var extensionIDs = ""
    @State private var written: [URL] = []
    @State private var showsAdvanced = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Section {
            LabeledContent("VaultKeep extension for Chrome") {
                Button("Connect Chrome") { connect([NativeHostManifest.developmentExtensionID]) }
                    .buttonStyle(.borderedProminent)
            }
            if !written.isEmpty {
                Label {
                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Text("Installed for:")
                            .foregroundStyle(VKTextColor.success)
                        ForEach(written, id: \.self) { url in
                            Text(url.path(percentEncoded: false))
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                } icon: {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(VKTextColor.success)
                }
            }
            DisclosureGroup(isExpanded: $showsAdvanced) {
                VStack(spacing: VKSpace.xs) {
                    TextField(text: $extensionIDs, prompt: Text("abcdefghijklmnopabcdefghijklmnop")) {
                        Text("Extension ID").font(.body)
                    }
                    .font(.body.monospaced())
                    .autocorrectionDisabled()
                    LabeledContent("Replaces the allowed IDs. Separate several with spaces.") {
                        Button("Register These IDs") { connect(typedIDs) }
                            .disabled(typedIDs.isEmpty)
                    }
                }
                .padding(.top, VKSpace.xs)
            } label: {
                // The system lets only the small arrow open it.
                Text("Advanced")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(VKMotion.ui(reduceMotion: reduceMotion)) { showsAdvanced.toggle() }
                    }
            }
        } header: {
            Text("Browser Integration")
        } footer: {
            Text("Then load the VaultKeep extension on chrome://extensions (Developer mode, Load unpacked) and click Connect to VaultKeep in its popup.")
                .vkFooter()
        }
    }

    private var typedIDs: [String] {
        extensionIDs.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }

    private func connect(_ ids: [String]) {
        reportingErrors(to: $errorMessage) {
            written = []
            written = try register(ids)
            announce("The browser helper is installed")
        }
    }
}
#endif
