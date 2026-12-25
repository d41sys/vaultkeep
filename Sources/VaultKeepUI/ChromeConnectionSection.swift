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

    var body: some View {
        Section {
            LabeledContent("VaultKeep extension for Chrome") {
                Button("Connect Chrome") { connect([NativeHostManifest.developmentExtensionID]) }
                    .buttonStyle(.borderedProminent)
            }
            if !written.isEmpty {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Label("Installed for:", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(VKTextColor.success)
                    ForEach(written, id: \.self) { url in
                        Text(url.path(percentEncoded: false))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
            DisclosureGroup("Advanced", isExpanded: $showsAdvanced) {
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
            }
        } header: {
            Label("Browser Integration", systemImage: "arrow.down.app")
        } footer: {
            Text("Then load the VaultKeep extension on chrome://extensions (Developer mode, Load unpacked) and click Connect to VaultKeep in its popup.")
        }
    }

    private var typedIDs: [String] {
        extensionIDs.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }

    private func connect(_ ids: [String]) {
        reportingErrors(to: $errorMessage) {
            written = []
            written = try register(ids)
        }
    }
}
#endif
