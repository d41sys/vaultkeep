#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers
import VaultCore
import VaultPlatform

/// "Check a Backup": one screen for a backup of the app's, a copy in the backup folder and any other file.
struct BackupCheckView: View {
    @Bindable var checker: BackupChecker
    let backups: [VaultStore.Backup]
    @Environment(\.dismiss) private var dismiss
    @State private var picks = false
    @State private var pickError: String?
    @FocusState private var passwordFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                choice
                result
            }
            .formStyle(.grouped)
            .navigationTitle("Check a Backup")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Check", action: check)
                        .disabled(checker.source == nil || checker.password.isEmpty || checker.isChecking)
                }
            }
        }
        .frame(width: VKLayout.backupSheetWidth)
        .fixedSize(horizontal: false, vertical: true)
        .task {
            if checker.source == nil {
                checker.source = backups.first.map { .file($0.url) }
            }
            passwordFocused = true
            await checker.lookInFolder()
            if checker.source == nil {
                checker.source = checker.folderCopies.first.map(BackupChecker.Source.folderCopy)
            }
        }
        .onChange(of: checker.outcome.map(message)) { _, message in
            if let message { announce(message) }
        }
        // The field loses the keyboard while it is disabled.
        .onChange(of: checker.isChecking) { if !checker.isChecking { passwordFocused = true } }
        .onDisappear(perform: checker.close)
    }

    private var choice: some View {
        Section {
            Picker("Backup", selection: $checker.source) {
                if checker.source == nil {
                    Text("None chosen").tag(BackupChecker.Source?.none)
                }
                if let pickedFile = checker.pickedFile {
                    Text(pickedFile.lastPathComponent).tag(Optional(BackupChecker.Source.file(pickedFile)))
                }
                if !backups.isEmpty {
                    Section("On this Mac") {
                        ForEach(backups) { backup in
                            Text(backup.title).tag(Optional(BackupChecker.Source.file(backup.url)))
                        }
                    }
                }
                if !checker.folderCopies.isEmpty {
                    Section("In the backup folder") {
                        ForEach(checker.folderCopies, id: \.self) { name in
                            Text(title(ofCopy: name)).tag(Optional(BackupChecker.Source.folderCopy(name)))
                        }
                    }
                }
            }
            LabeledContent {
                Button("Choose File…") { picks = true }
            } label: {
                // What is presented hangs on one view.
                Text("Another file")
                    .fileImporter(isPresented: $picks, allowedContentTypes: [.data], onCompletion: pick)
            }
            SecureField("Master password", text: $checker.password)
                .focused($passwordFocused)
                .onSubmit(check)
                .disabled(checker.isChecking)
        } footer: {
            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text("A backup opens with the master password you had when it was made. Checking changes nothing.")
                if checker.isLookingInFolder {
                    Text("Looking in the backup folder…")
                }
                if let problem = checker.folderProblem {
                    Text("The copies in the backup folder are not listed. \(ErrorText.message(for: problem))")
                }
                if let pickError {
                    Label(pickError, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(VKTextColor.danger)
                }
            }
            .vkFooter()
        }
    }

    @ViewBuilder
    private var result: some View {
        if checker.isChecking {
            Section {
                HStack(spacing: VKSpace.xs) {
                    ProgressView().controlSize(.small)
                    Text("Checking…")
                }
            }
        }
        switch checker.outcome {
        case .success(let summary):
            Section {
                Label {
                    Text(message(.success(summary)))
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(VKTextColor.success)
                }
                LabeledContent("Last change", value: summary.lastChange.backupTitle)
                LabeledContent("Logins", value: summary.loginCount.formatted())
            }
        case .failure(let error):
            Section {
                Label {
                    Text(message(.failure(error)))
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(VKTextColor.danger)
                }
            }
        case nil:
            EmptyView()
        }
    }

    private func message(_ outcome: Result<VaultSummary, any Error>) -> String {
        switch outcome {
        case .success:
            "It opens with this password. Every login in it can be read."
        case .failure(VaultError.wrongPasswordOrCorrupted):
            // The file does not say which of the two it is.
            "Wrong master password, or the file is damaged. VaultKeep cannot tell which."
        case .failure(VaultError.damaged), .failure(VaultError.unsupportedKDF):
            VaultError.notAVaultFile
        case .failure(let error):
            ErrorText.message(for: error)
        }
    }

    private func title(ofCopy name: String) -> String {
        BackupFolderNames.day(of: name)?.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: .gmt))
            ?? name
    }

    private func pick(_ result: Result<URL, any Error>) {
        pickError = nil
        do {
            checker.pickedFile = try result.get()
            passwordFocused = true
        } catch {
            pickError = ErrorText.message(for: error)
        }
    }

    private func check() {
        Task { await checker.check() }
    }
}
#endif
