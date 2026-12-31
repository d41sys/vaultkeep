#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers
import VaultPlatform

/// Settings for the folder that gets a copy of the vault every day.
struct BackupFolderSection: View {
    let folder: FolderBackup
    @Binding var errorMessage: String?
    @State private var explains = false
    @State private var picks = false

    var body: some View {
        Section {
            if let state = folder.state {
                LabeledContent("Folder") {
                    Text(state.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(state.path)
                        .textSelection(.enabled)
                }
                LabeledContent("Last copy") {
                    Text(state.lastSuccess?.backupTitle ?? "None yet")
                }
                if let problem = state.problem {
                    Text("Last try: \(ErrorText.message(for: problem))")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: VKSpace.xs) {
                    Spacer()
                    Button("Stop Using", action: folder.stop)
                        .accessibilityLabel("Stop copying to this folder")
                    Button("Choose Another…") { picks = true }
                }
            } else {
                LabeledContent("Keep a copy a day outside this Mac, e.g. on a disk or in iCloud Drive.") {
                    Button("Choose Folder…") {
                        if folder.isExplained { picks = true } else { explains = true }
                    }
                }
            }
        } header: {
            // What is presented hangs on one view: on the section, each of its rows would present it.
            Text("Backup Folder")
                .sheet(isPresented: $explains, onDismiss: { if folder.isExplained { picks = true } }) {
                    BackupFolderNotice {
                        folder.explained()
                        explains = false
                    } onCancel: {
                        explains = false
                    }
                }
                .fileImporter(isPresented: $picks, allowedContentTypes: [.folder], onCompletion: choose)
        } footer: {
            Text("VaultKeep copies five minutes after your last change, and when it locks or quits. It keeps the newest 30 copies made on this Mac and touches no other file.")
                .vkFooter()
        }
    }

    private func choose(_ result: Result<URL, any Error>) {
        Task {
            do {
                try await folder.choose(result.get())
            } catch {
                errorMessage = "The folder cannot be used. \(ErrorText.message(for: error))"
            }
        }
    }
}

/// What to know before the first copy leaves this Mac.
struct BackupFolderNotice: View {
    let onContinue: () -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    line("The copies are encrypted. Opening one takes your master password.", systemImage: "lock")
                    line("Anyone who gets a copy can try passwords against it for as long as they like. A long master password matters most.",
                         systemImage: "exclamationmark.triangle.fill", tint: .orange)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Copy to a Folder")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel, action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Choose Folder…", action: onContinue)
                }
            }
        }
        .frame(width: VKLayout.passwordSheetWidth)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func line(_ text: String, systemImage: String, tint: Color? = nil) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
                // Symbols differ in width, and the words of all lines start on one edge.
                .frame(width: VKLayout.rowIcon)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// In the unlocked window, once the backup folder has had no copy of the newest changes for a week.
struct BackupFolderOverdueNotice: View {
    let model: AppModel
    /// Room around the notice, for a parent that has none of its own.
    var inset: CGFloat = 0
    var isCompact = false

    var body: some View {
        if model.session.vault != nil, let problem = model.folderBackup.overdue {
            VKNotice(title: "No new copy in your backup folder for a week",
                     message: ErrorText.message(for: problem),
                     actionTitle: "Try Again", isCompact: isCompact, action: model.folderBackup.copyNow)
                .padding(inset)
        }
    }
}
#endif
