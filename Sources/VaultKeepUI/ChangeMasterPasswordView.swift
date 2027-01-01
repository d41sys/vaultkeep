import SwiftUI
import VaultCore
import VaultPlatform
#if os(macOS)
import AppKit
#endif

/// Replaces the master password, says what that does not protect, and then offers to delete the backups that still
/// open with an earlier one.
struct ChangeMasterPasswordView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var current = ""
    @State private var password = ""
    @State private var confirmation = ""
    @State private var isWorking = false
    @State private var isChanged = false
    @State private var errorMessage: String?
    /// The copies that still open with an earlier password; nil while unknown.
    @State private var oldCopies: (backups: [URL], kept: [URL])?
    @State private var deletedCount: Int?
    /// The copies in the backup folder that an earlier password may open; nil while unknown.
    @State private var folderCopies: Int?
    /// Why the backup folder could not be looked into.
    @State private var folderProblem: String?
    @State private var confirmsDeletion = false
    @FocusState private var currentFocused: Bool

    private var problem: String? {
        if !password.isEmpty, password.count < CreateVaultView.minimumLength {
            "Use at least \(CreateVaultView.minimumLength) characters."
        } else if !password.isEmpty, password == current {
            "The new password is the same as the current one."
        } else if !confirmation.isEmpty, password != confirmation {
            "The new passwords do not match."
        } else {
            nil
        }
    }

    private var canChange: Bool {
        !isWorking && !current.isEmpty && !password.isEmpty && password == confirmation && problem == nil
    }

    var body: some View {
        NavigationStack {
            Form {
                if isChanged {
                    done
                    oldBackups
                } else {
                    fields
                }
                limits
            }
            .formStyle(.grouped)
            .fixedSize(horizontal: false, vertical: true)
            .navigationTitle("Change Master Password")
            .toolbar {
                if isChanged {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .disabled(isWorking)
                    }
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", role: .cancel) { dismiss() }
                            .disabled(isWorking)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Change Password", action: change)
                            .disabled(!canChange)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(width: VKLayout.passwordSheetWidth)
        #endif
        .interactiveDismissDisabled(isWorking)
        .onChange(of: [current, password, confirmation]) {
            model.session.noteActivity()
            errorMessage = nil
        }
        // The passwords typed here go when the vault locks.
        .onChange(of: model.session.vault == nil) { dismiss() }
        .confirmationDialog("Delete the old backups?", isPresented: $confirmsDeletion) {
            Button("Delete Old Backups", role: .destructive, action: deleteOldBackups)
        } message: {
            Text("A new backup is made first. Logins that are only in the old backups cannot be brought back afterwards."
                 + (deletesUpdateBackups ? " This includes the backups made before a new version." : "")
                 + ((folderCopies ?? 0) > 0 ? " The older copies this Mac made in the backup folder go too." : ""))
        }
    }

    private var deletesUpdateBackups: Bool {
        oldCopies?.backups.contains { VaultStore.beforeVersion(of: $0) != nil } == true
    }

    private var oldCount: Int { (oldCopies?.backups.count ?? 0) + (folderCopies ?? 0) }

    private var oldSummary: String {
        let backups = oldCopies?.backups.count ?? 0, folder = folderCopies ?? 0
        let parts = [backups > 0 ? (backups == 1 ? "1 backup" : "\(backups) backups") : nil,
                     folder > 0 ? (folder == 1 ? "1 copy in the backup folder" : "\(folder) copies in the backup folder") : nil]
            .compactMap(\.self)
        return "\(parts.joined(separator: " and ")) \(oldCount == 1 ? "opens" : "open") with an earlier password."
    }

    private var fields: some View {
        Section {
            // What is typed while the change runs would not be the password that gets set.
            Group {
                SecureField("Current password", text: $current)
                    .textContentType(.password)
                    .focused($currentFocused)
                    .focusedOnAppear($currentFocused)
                    // The field loses the keyboard while it is disabled.
                    .onChange(of: isWorking) { if !isWorking { currentFocused = true } }
                SecureField("New password", text: $password)
                    .textContentType(.newPassword)
                SecureField("Confirm new password", text: $confirmation)
                    .textContentType(.newPassword)
            }
            .onSubmit(change)
            .disabled(isWorking)
            if !password.isEmpty {
                StrengthMeter(strength: PasswordStrength(password))
            }
        } footer: {
            Group {
                if isWorking {
                    ProgressView("Changing the password…")
                        .controlSize(.small)
                } else if let message = errorMessage ?? problem {
                    warning(message)
                }
            }
            .vkFooter()
        }
    }

    private static let changedText = "Your master password has been changed."
    private static func deletedText(_ count: Int) -> String {
        count == 0 ? "No old backup was left to delete. A new one was made."
            : count == 1 ? "Deleted 1 old backup and made a new one."
                   : "Deleted \(count) old backups and made a new one."
    }

    private var done: some View {
        Section {
            Label {
                Text(Self.changedText)
            } icon: {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
        }
    }

    private var oldBackups: some View {
        Section {
            if oldCount > 0 {
                LabeledContent(oldSummary) {
                    Button("Delete…", role: .destructive) { confirmsDeletion = true }
                        .accessibilityLabel("Delete the old backups")
                        .disabled(isWorking)
                }
            } else if let deletedCount {
                Text(Self.deletedText(deletedCount))
            } else if oldCopies != nil {
                Text("VaultKeep found no backup that opens with an earlier password. A backup it cannot read stays.")
            }
            #if os(macOS)
            if model.folderBackup.state != nil, folderCopies == nil, folderProblem == nil {
                Text("Looking in your backup folder…")
                    .foregroundStyle(.secondary)
            }
            #endif
            if let folderProblem {
                Text("Copies in your backup folder may open with an earlier password. \(folderProblem)")
            }
            if let kept = oldCopies?.kept, !kept.isEmpty {
                Text("VaultKeep never deletes what is in its Kept folder. Vault files you replaced with a backup still open with an earlier password, and damaged ones may.")
                #if os(macOS)
                Button("Show Kept Files in Finder") { NSWorkspace.shared.activateFileViewerSelecting(kept) }
                #endif
            }
        } header: {
            Text("Old backups")
        } footer: {
            Group {
                if isWorking {
                    ProgressView("Making a new backup…")
                        .controlSize(.small)
                } else if let errorMessage {
                    warning(errorMessage)
                }
            }
            .vkFooter()
        }
    }

    private var limits: some View {
        Section("What a new password does not protect") {
            limit("The encryption key stays the same. Anyone with the old password and an older copy of the vault file can still open your current vault.",
                  systemImage: "key")
            limit("Paired devices get the new password when they next sync. Until then they open with the old one.",
                  systemImage: "arrow.triangle.2.circlepath")
            limit("Copies elsewhere, such as in Time Machine, stay and open with the old password.",
                  systemImage: "externaldrive")
        }
        .foregroundStyle(.secondary)
    }

    /// The symbols differ in width; the same column for all of them lines the texts up.
    private func limit(_ text: LocalizedStringKey, systemImage: String) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: systemImage)
                .frame(width: VKSpace.lg)
        }
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(VKTextColor.danger)
    }

    private func change() {
        guard canChange else { return }
        isWorking = true
        errorMessage = nil
        Task {
            defer { isWorking = false }
            do {
                try await model.session.changeMasterPassword(from: current, to: password)
                isChanged = true
                announce(Self.changedText)
                listOldCopies()
            } catch VaultError.wrongPasswordOrCorrupted {
                fail("The current password is wrong. Nothing was changed.")
            } catch let error as VaultError {
                fail(ErrorText.message(for: error))
            } catch {
                fail("\(ErrorText.message(for: error)) Your old password still works.")
            }
        }
    }

    private func deleteOldBackups() {
        let before = oldCopies?.backups
        #if os(macOS)
        let inFolder = folderCopies ?? 0
        #endif
        isWorking = true
        errorMessage = nil
        Task {
            defer { isWorking = false }
            do {
                let local = try await model.session.deleteOldBackups(password: password)
                #if os(macOS)
                var count = local
                if inFolder > 0 {
                    do {
                        count += try await model.folderBackup.replaceOldCopies()
                    } catch {
                        listOldCopies()
                        fail("The copies in the backup folder were not deleted. \(ErrorText.message(for: error))")
                        return
                    }
                }
                #else
                let count = local
                #endif
                listOldCopies()
                deletedCount = count
                announce(Self.deletedText(count))
            } catch {
                // Some may be gone already.
                listOldCopies()
                // The password set here no longer opens the vault file: it was replaced elsewhere.
                let cause = error as? VaultError == .wrongPasswordOrCorrupted ? VaultError.passwordChanged : error
                let after = oldCopies?.backups
                let outcome = after != nil && after == before ? "No old backup was deleted."
                                                              : "Not all old backups could be deleted."
                fail("\(outcome) \(ErrorText.message(for: cause))")
            }
        }
    }

    private func listOldCopies() {
        guard let vault = model.session.vault else { return }
        #if os(macOS)
        // What was counted before may be gone.
        folderCopies = nil
        folderProblem = nil
        Task {
            do {
                folderCopies = try await model.folderBackup.countOldCopies()
            } catch {
                folderProblem = ErrorText.message(for: error)
            }
        }
        #endif
        do {
            oldCopies = try model.session.store.copiesUnderOtherPasswords(than: vault)
        } catch {
            // Not what was listed before, some of which may be gone.
            oldCopies = nil
            fail("The backups could not be listed. \(ErrorText.message(for: error))")
        }
    }

    private func fail(_ message: String) {
        errorMessage = message
        announce(message)
    }
}
