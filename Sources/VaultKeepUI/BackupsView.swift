import SwiftUI
import VaultCore
import VaultPlatform

/// The Settings form that lists the backups and opens one to copy lost logins back.
struct BackupsForm: View {
    let model: AppModel
    @State private var backups: [VaultStore.Backup] = []
    @State private var opening: OpenBackup?
    @State private var copiedMessage: String?
    @State private var errorMessage: String?

    private var isUnlocked: Bool { model.session.vault != nil }

    var body: some View {
        #if os(macOS)
        // A short list sizes the window like the other tabs; a long one scrolls.
        let isShort = backups.count <= 6
        form
            .scrollDisabled(isShort)
            .frame(width: VKLayout.settingsWidth, height: isShort ? nil : VKLayout.settingsListHeight)
            .fixedSize(horizontal: false, vertical: isShort)
        #else
        form.navigationTitle("Backups")
        #endif
    }

    private var form: some View {
        Form { section }
            .formStyle(.grouped)
            .task(id: model.session.revision) {
                reportingErrors(to: $errorMessage) { backups = try model.session.store.datedBackups() }
            }
            // An opened backup holds decrypted logins: it goes when the vault locks.
            .onChange(of: isUnlocked) {
                if !isUnlocked { (opening, copiedMessage) = (nil, nil) }
            }
            .sheet(item: $opening) { opening in
                BackupSheet(model: model, backup: opening.backup, vault: opening.vault, onCopy: copy)
                    .privacyCover()
            }
            .errorAlert($errorMessage)
    }

    private var section: some View {
        Section {
            if backups.isEmpty {
                Text("No backups yet. VaultKeep makes one when you save changes, at most every 15 minutes.")
                    .foregroundStyle(.secondary)
            }
            ForEach(backups) { backup in
                LabeledContent {
                    Button("Open…") { open(backup) }
                        .disabled(!isUnlocked)
                        .accessibilityLabel("Open the backup from \(backup.title)")
                } label: {
                    Text(backup.title)
                    Text(backup.date.formatted(.relative(presentation: .named)))
                }
            }
        } header: {
            Label("Backups", systemImage: "clock.arrow.circlepath")
        } footer: {
            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text(isUnlocked ? "Open a backup to copy lost logins back. Nothing in your vault is replaced."
                                : "Unlock VaultKeep to open a backup.")
                if let copiedMessage {
                    Label(copiedMessage, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }
        }
    }

    private func open(_ backup: VaultStore.Backup) {
        copiedMessage = nil
        do {
            opening = OpenBackup(backup: backup, vault: try model.session.openBackup(backup))
        } catch VaultError.wrongPasswordOrCorrupted {
            errorMessage = "This backup is damaged and cannot be opened. Your vault was not changed."
        } catch {
            errorMessage = ErrorText.message(for: error)
        }
    }

    private func copy(_ logins: [Credential]) {
        do {
            try model.session.copyIntoVault(logins)
            copiedMessage = "Copied \(logins.count == 1 ? "1 login" : "\(logins.count) logins") into your vault."
        } catch let error as VaultSession.SessionError {
            errorMessage = ErrorText.message(for: error)
        } catch {
            errorMessage = "The logins are in VaultKeep but could not be saved. \(ErrorText.message(for: error))"
        }
    }
}

/// A backup picked from the list; `vault` is nil while it still needs its password.
private struct OpenBackup: Identifiable {
    let backup: VaultStore.Backup
    let vault: UnlockedVault?
    var id: URL { backup.id }
}

private extension VaultStore.Backup {
    var title: String { date.formatted(date: .abbreviated, time: .shortened) }
}

/// Asks for the password of a backup of another vault, then lets the user pick logins to copy.
private struct BackupSheet: View {
    let model: AppModel
    let backup: VaultStore.Backup
    let onCopy: ([Credential]) -> Void
    @Environment(\.dismiss) private var dismiss

    /// The logins of the opened backup, lost ones first; nil while it needs its password.
    @State private var logins: [Credential]?
    @State private var stillInVault: Set<UUID> = []
    @State private var selected: Set<UUID> = []
    @State private var password = ""
    @State private var isOpening = false
    @State private var passwordError: String?
    @FocusState private var passwordFocused: Bool

    init(model: AppModel, backup: VaultStore.Backup, vault: UnlockedVault?, onCopy: @escaping ([Credential]) -> Void) {
        self.model = model
        self.backup = backup
        self.onCopy = onCopy
        if let vault {
            let (logins, stillInVault) = Self.contents(of: vault, comparedTo: model.session.vault)
            _logins = State(initialValue: logins)
            _stillInVault = State(initialValue: stillInVault)
        }
    }

    private static func contents(of backup: UnlockedVault, comparedTo vault: UnlockedVault?)
        -> ([Credential], Set<UUID>) {
        let logins = backup.credentials
        let present = vault?.stillHas(logins) ?? []
        return (logins.filter { !present.contains($0.id) } + logins.filter { present.contains($0.id) }, present)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let logins {
                    list(logins)
                } else {
                    passwordForm
                }
            }
            .navigationTitle("Backup from \(backup.title)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if let logins {
                        Button(selected.count > 1 ? "Copy \(selected.count) Logins" : "Copy Login") {
                            onCopy(logins.filter { selected.contains($0.id) })
                            dismiss()
                        }
                        .disabled(selected.isEmpty)
                    } else {
                        Button("Open", action: openWithPassword)
                            .disabled(password.isEmpty || isOpening)
                    }
                }
            }
        }
        .onChange(of: selected) { model.session.noteActivity() }
        .onChange(of: password) { model.session.noteActivity() }
        #if os(macOS)
        .frame(width: VKLayout.backupSheetWidth, height: logins == nil ? nil : VKLayout.backupSheetHeight)
        #endif
    }

    private var passwordForm: some View {
        Form {
            Section {
                SecureField("Master password", text: $password)
                    .focused($passwordFocused)
                    .onSubmit(openWithPassword)
            } footer: {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text("This backup is of a different vault. Enter the master password it was made with.")
                    if let passwordError {
                        Label(passwordError, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { passwordFocused = true }
    }

    @ViewBuilder
    private func list(_ logins: [Credential]) -> some View {
        if logins.isEmpty {
            ContentUnavailableView("No Logins", systemImage: "tray", description: Text("This backup is empty."))
        } else {
            List(logins) { login in
                Toggle(isOn: Binding(
                    get: { selected.contains(login.id) },
                    set: { if $0 { selected.insert(login.id) } else { selected.remove(login.id) } })) {
                    row(login)
                }
            }
        }
    }

    private func row(_ login: Credential) -> some View {
        let site = login.urls.value.lazy.compactMap { URLMatcher.site($0)?.host }.first
        let detail = [login.username.value, site ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        return HStack(spacing: VKSpace.xs) {
            VStack(alignment: .leading) {
                Text(login.displayTitle)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer(minLength: VKSpace.xs)
            if stillInVault.contains(login.id) {
                TagPill(text: "In your vault", systemImage: "checkmark")
            }
        }
        .padding(.vertical, VKSpace.xxs)
    }

    private func openWithPassword() {
        guard !password.isEmpty, !isOpening else { return }
        isOpening = true
        passwordError = nil
        Task {
            defer { isOpening = false }
            do {
                let opened = try await model.session.openBackup(backup, password: password)
                (logins, stillInVault) = Self.contents(of: opened, comparedTo: model.session.vault)
                password = ""
            } catch VaultError.wrongPasswordOrCorrupted {
                passwordError = "Wrong master password, or the backup is damaged."
            } catch {
                passwordError = ErrorText.message(for: error)
            }
        }
    }
}
