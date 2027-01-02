#if os(macOS)
import SwiftUI
import VaultCore
import VaultPlatform

/// Starts from an encrypted copy or a backup the user chose on the first screen: its master password, then what it
/// holds, then the confirmation that puts it in place.
struct StartFromBackupView: View {
    let model: AppModel
    let file: URL
    let onBack: () -> Void
    @State private var password = ""
    @State private var isOpening = false
    @State private var errorMessage: String?
    @FocusState private var passwordFocused: Bool

    var body: some View {
        let opened = model.session.openedFile
        VStack(spacing: 0) {
            // Looked up when it runs: Escape keeps the action it had for the step before.
            VKPageHeader(title: "Start from a Backup", onBack: {
                if model.session.openedFile == nil { onBack() } else { model.session.closeBackup() }
            }) {}
                .disabled(isOpening)
            VKPageScroll {
                Group {
                    if let opened {
                        contents(of: opened.summary)
                    } else {
                        passwordStep
                    }
                }
                .padding(VKSpace.xl)
                .frame(maxWidth: VKLayout.onboardingWidth + 2 * VKSpace.xl)
                .frame(maxWidth: .infinity)
            }
            .vkBelowHeader()
            VKActionBar(actions: [action(opened)]) {
                VKBarTitle(title: isOpening ? "Opening…" : "VaultKeep",
                           systemImage: isOpening ? nil : "lock.shield.fill")
            }
        }
        // The field loses the keyboard while it is disabled.
        .onChange(of: isOpening) { if !isOpening { passwordFocused = true } }
        .onChange(of: password) {
            errorMessage = nil
            model.session.noteActivity()
        }
        .onDisappear { model.session.closeBackup() }
    }

    private func action(_ opened: VaultSession.OpenedFile?) -> VKAction {
        if opened == nil {
            VKAction(title: "Open", systemImage: "arrow.right", shortcut: .defaultAction,
                     isEnabled: !password.isEmpty && !isOpening, perform: open)
        } else {
            VKAction(title: "Use This Vault", systemImage: "checkmark", shortcut: .defaultAction, perform: start)
        }
    }

    private func heading(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            Text(title)
                .font(.title2.weight(.semibold))
            Text(text)
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var passwordStep: some View {
        VStack(alignment: .leading, spacing: VKSpace.lg) {
            heading("Enter its master password",
                    "“\(file.lastPathComponent)” opens with the master password the vault had when the file was saved.")
            VStack(alignment: .leading, spacing: VKSpace.xs) {
                SecureField("Master password", text: $password)
                    .textContentType(.password)
                    .focused($passwordFocused)
                    .focusedOnAppear($passwordFocused)
                    .onSubmit(open)
                    .disabled(isOpening)
                    .vkField("Master password")
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(VKTextColor.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func contents(of summary: VaultSummary) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.lg) {
            heading("Start with this vault?",
                    "Check that this is the file you mean. It becomes your vault on this Mac, and the file itself stays as it is.")
            VStack(spacing: 0) {
                VKMetadataRow(label: "File") { Text(file.lastPathComponent).lineLimit(2).truncationMode(.middle) }
                VKRowDivider()
                VKMetadataRow(label: "Last change") { Text(summary.lastChange.backupTitle) }
                VKRowDivider()
                VKMetadataRow(label: "Items") { Text(summary.itemCount.formatted()) }
            }
            .vkCard()
        }
    }

    private func open() {
        guard !password.isEmpty, !isOpening else { return }
        isOpening = true
        errorMessage = nil
        let entered = password
        Task {
            defer { isOpening = false }
            do {
                try await model.session.openFile(file, password: entered)
                password = ""
            } catch VaultSession.SessionError.locked {
                password = ""
            } catch VaultError.damaged, VaultError.unsupportedKDF {
                // Elsewhere the file is the vault; here it may be anything the user picked.
                report(VaultError.notAVaultFile)
            } catch {
                report(ErrorText.message(for: error))
            }
        }
    }

    private func report(_ message: String) {
        errorMessage = message
        announce(message)
    }

    private func start() {
        do {
            try model.session.startFromOpenedFile()
        } catch {
            // With a vault there by now this screen is gone, so it is said at the root.
            model.errorMessage = "Nothing was changed. \(ErrorText.message(for: error))"
        }
    }
}
#endif
