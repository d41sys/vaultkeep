#if os(macOS)
import AppKit
#endif
import SwiftUI
import VaultCore
import VaultPlatform

/// Shown instead of the lock screen when only a backup can bring the vault back. It offers no way to create or join a
/// vault.
struct RecoveryView: View {
    let model: AppModel
    let problem: VaultSession.Recovery

    var body: some View {
        VStack(spacing: VKSpace.lg) {
            VaultShieldEmblem(symbol: "exclamationmark.shield.fill", size: 72)
            VStack(spacing: VKSpace.xs) {
                Text(problem == .damaged ? "Your vault file is damaged" : "Your vault file is missing")
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center)
                BackupRecoveryForm(model: model)
            }
        }
        .frame(maxWidth: VKLayout.onboardingWidth)
        .padding(VKSpace.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Shown when the folder of the vault cannot be looked into. What is in it is not known, so it offers nothing that
/// would create, open or replace a vault.
struct UnreachableView: View {
    let model: AppModel
    @State private var lastTried: Date?

    var body: some View {
        VStack(spacing: VKSpace.lg) {
            VaultShieldEmblem(symbol: "exclamationmark.shield.fill", size: 72)
            VStack(spacing: VKSpace.xs) {
                Text("VaultKeep cannot reach its folder")
                    .font(.title2.weight(.semibold))
                Text("It cannot tell whether your vault is there, so it changes nothing. If trying again does not help, restart your device.")
                    .foregroundStyle(.secondary)
                if let lastTried {
                    Text("Still out of reach at \(lastTried.formatted(date: .omitted, time: .standard)).")
                        .font(.callout)
                        .foregroundStyle(VKTextColor.danger)
                }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            Button("Try Again", action: retry)
                .buttonStyle(.vkPrimary)
                .keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: VKLayout.onboardingWidth)
        .padding(VKSpace.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func retry() {
        // Looks again, and starts what could not be started without the folder.
        model.activate()
        if case .unreachable = model.session.state {
            lastTried = .now
            announce("VaultKeep still cannot reach its folder")
        }
    }
}

/// `BackupRecoveryForm` on the lock screen, after the vault file could not be opened.
struct BackupRecoverySheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            BackupRecoveryForm(model: model)
                .padding(VKSpace.lg)
                .navigationTitle("Open a Backup")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", role: .cancel) { dismiss() }
                    }
                }
        }
        #if os(macOS)
        .frame(width: VKLayout.backupSheetWidth)
        #endif
    }
}

/// Opens a backup with its master password, shows what it holds, and replaces the vault with it once the user
/// confirms.
struct BackupRecoveryForm: View {
    let model: AppModel
    @State private var backups: [VaultStore.Backup]?
    /// Nil stands for the newest backup that opens.
    @State private var choice: VaultStore.Backup?
    @State private var password = ""
    @State private var isOpening = false
    @State private var asksToReplace = false
    @State private var errorMessage: String?
    @FocusState private var passwordFocused: Bool

    var body: some View {
        VStack(spacing: VKSpace.sm) {
            if let opened = model.session.openedBackup {
                contents(of: opened)
            } else if hasNoBackups {
                noBackups
            } else {
                opener
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(VKTextColor.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onDisappear { model.session.closeBackup() }
        .task(id: model.session.revision) {
            do {
                backups = try model.session.store.datedBackups()
            } catch {
                report(ErrorText.message(for: error))
            }
        }
    }

    private func report(_ message: String) {
        errorMessage = message
        announce(message)
    }

    private var hasNoBackups: Bool { backups?.isEmpty == true }

    private func explanation(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, VKSpace.xs)
    }

    private var opener: some View {
        VStack(spacing: VKSpace.sm) {
            explanation("Open a backup to get your logins back. Nothing is replaced until you confirm it.")
            HStack {
                Text("Backup")
                Spacer(minLength: VKSpace.xs)
                Picker("Backup", selection: $choice) {
                    Text("Newest that opens").tag(VaultStore.Backup?.none)
                    ForEach(backups ?? []) { backup in
                        Text([backup.title, backup.versionMark].compactMap(\.self).joined(separator: " · "))
                            .tag(Optional(backup))
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            SecureField("Master password of the backup", text: $password)
                .textContentType(.password)
                #if os(iOS)
                .textFieldStyle(.roundedBorder)
                #endif
                .focused($passwordFocused)
                .onSubmit(open)
                .disabled(isOpening)
                .vkField("Master password of the backup")
            Button(action: open) {
                HStack(spacing: VKSpace.xs) {
                    if isOpening { ProgressView().controlSize(.small) }
                    Text(isOpening ? "Opening…" : "Open Backup")
                }
            }
            .buttonStyle(.vk(isPrimary: true, fillsWidth: true))
            .disabled(password.isEmpty || isOpening)
        }
        .focusedOnAppear($passwordFocused)
        // The field loses the keyboard while it is disabled.
        .onChange(of: isOpening) { if !isOpening { passwordFocused = true } }
        .onChange(of: password) { model.session.noteActivity() }
    }

    private var noBackups: some View {
        VStack(spacing: VKSpace.sm) {
            explanation("There is no backup to open. If you have an older copy, for example in Time Machine, put it in place of “\(model.session.store.vaultURL.lastPathComponent)” in the vault folder.")
            #if os(macOS)
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([model.session.store.vaultURL])
            }
            .buttonStyle(.vkSecondary)
            #endif
        }
    }

    private func contents(of opened: VaultSession.OpenedBackup) -> some View {
        VStack(spacing: VKSpace.sm) {
            VStack(spacing: VKSpace.xxs) {
                Text("Backup from \(opened.date.backupTitle)")
                    .font(.headline)
                Text(currentFile(opened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            if opened.logins.isEmpty {
                Text("This backup has no logins.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                List(opened.logins) { LoginSummary(login: $0) }
                    .scrollContentBackground(.hidden)
                    .frame(height: VKLayout.recoveryListHeight)
                    .background(VKSurface.subtle)
                    .clipShape(RoundedRectangle(cornerRadius: VKRadius.md))
            }
            VKButtonRow { fillsWidth in
                Button("Back") {
                    errorMessage = nil
                    model.session.closeBackup()
                }
                .buttonStyle(.vk(isPrimary: false, fillsWidth: fillsWidth))
                Button("Replace Vault…") { asksToReplace = true }
                    .buttonStyle(.vk(isPrimary: true, fillsWidth: fillsWidth))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .alert("Replace your vault with this backup?", isPresented: $asksToReplace) {
            Button("Cancel", role: .cancel) {}
            Button("Replace Vault", role: .destructive, action: replace)
        } message: {
            Text("Backup from \(opened.date.backupTitle), with \(opened.logins.count == 1 ? "1 login" : "\(opened.logins.count) logins").\n"
                 + currentFile(opened)
                 + (opened.currentFileDate == nil ? "" : "\nThe current file is kept as a copy."))
        }
    }

    private func currentFile(_ opened: VaultSession.OpenedBackup) -> String {
        opened.currentFileDate.map { "Current vault file from \($0.backupTitle)." } ?? "There is no vault file now."
    }

    private func open() {
        guard !password.isEmpty, !isOpening else { return }
        isOpening = true
        errorMessage = nil
        let entered = password
        Task {
            defer { isOpening = false }
            do {
                try await model.session.openBackupToRecover(choice, password: entered)
                password = ""
            } catch VaultSession.SessionError.locked {
                password = ""
            } catch let error as VaultError where choice == nil && error != .wrongPasswordOrCorrupted {
                report("None of the backups could be opened. Choose one to see what is wrong with it.")
            } catch VaultError.wrongPasswordOrCorrupted {
                report("Wrong master password, or the backup is damaged. If you changed your master password, try the one you had before.")
            } catch VaultError.damaged, VaultError.unsupportedKDF {
                report("This backup is damaged. Choose another one.")
            } catch {
                report(ErrorText.message(for: error))
            }
        }
    }

    private func replace() {
        errorMessage = nil
        do {
            try model.session.replaceVaultWithOpenedBackup()
        } catch VaultSession.SessionError.fileChanged where model.session.openedBackup != nil {
            report("Nothing was replaced. The vault file changed meanwhile. Check its date and confirm again.")
        } catch {
            report("Nothing was replaced. \(ErrorText.message(for: error))")
        }
    }
}

extension Date {
    /// How the date of a backup or vault file is written.
    var backupTitle: String { formatted(date: .abbreviated, time: .shortened) }
}
