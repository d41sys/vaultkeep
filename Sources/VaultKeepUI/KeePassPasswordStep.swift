#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers
import VaultPlatform

/// Asks for what opens a KeePass file, and stays while it is being opened, so that a wrong password can be corrected.
struct KeePassPasswordStep: View {
    let fileName: String
    let keyFileName: String?
    let errorMessage: String?
    let isOpening: Bool
    @Binding var password: String
    let onOpen: () -> Void
    let onKeyFile: (Result<URL, any Error>) -> Void
    let onRemoveKeyFile: () -> Void

    @State private var picksKeyFile = false
    @FocusState private var passwordFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: VKSpace.lg) {
                VStack(alignment: .leading, spacing: VKSpace.xs) {
                    Text("Enter the file’s password")
                        .font(.title2.weight(.semibold))
                    Text("“\(fileName)” opens with the password it has in your KeePass app. If it also needs a key file, choose that too.")
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: VKSpace.sm) {
                    Group {
                        SecureField("Password", text: $password)
                            .focused($passwordFocused)
                            .focusedOnAppear($passwordFocused)
                            .onSubmit(onOpen)
                            .vkField("Password")
                        keyFile
                    }
                    .disabled(isOpening)
                    status
                }
            }
            .padding(VKSpace.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: isOpening) {
            // The field loses the keyboard while it is disabled.
            if isOpening { announce("Opening") } else { passwordFocused = true }
        }
        .onChange(of: errorMessage) { if let errorMessage { announce(errorMessage) } }
        .fileImporter(isPresented: $picksKeyFile, allowedContentTypes: [.data], onCompletion: onKeyFile)
        .fileDialogMessage("Choose the key file of “\(fileName)”.")
    }

    @ViewBuilder
    private var keyFile: some View {
        if let keyFileName {
            Text(keyFileName)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                // The name of the field takes the place of the text.
                .accessibilityValue(keyFileName)
                .vkField("Key file") {
                    VKIconButton(title: "Remove key file", systemImage: "minus.circle", action: onRemoveKeyFile)
                }
        } else {
            Button("Choose Key File…") { picksKeyFile = true }
                .buttonStyle(.vkSecondary)
        }
    }

    @ViewBuilder
    private var status: some View {
        if isOpening {
            HStack(spacing: VKSpace.xs) {
                ProgressView().controlSize(.small)
                Text("Opening… The file decides how long this takes, often a second.")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
        } else if let errorMessage {
            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(VKTextColor.danger)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
#endif
