import SwiftUI
import VaultCore
import VaultPlatform

/// The Settings form that lists the backups and opens one to copy lost items back.
struct BackupsForm: View {
    let model: AppModel
    @State private var backups: [VaultStore.Backup] = []
    @State private var opening: OpenBackup?
    @State private var copiedMessage: String?
    @State private var errorMessage: String?
    #if os(macOS)
    @State private var checks = false
    #endif

    private var isUnlocked: Bool { model.session.vault != nil }

    private var hint: String {
        switch model.session.state {
        case .unlocked: "Open a backup to copy lost items back. Nothing in your vault is replaced."
        case .recovery: "Your vault needs recovery. The VaultKeep window shows how."
        case .unreachable: "VaultKeep cannot reach its folder. The VaultKeep window shows more."
        case .locked, .noVault: "Unlock VaultKeep to open a backup."
        }
    }

    var body: some View {
        #if os(macOS)
        // A short list sizes the window like the other tabs; a long one scrolls.
        let isShort = backups.count <= 3
        content
            .scrollDisabled(isShort)
            .frame(width: VKLayout.settingsWidth, height: isShort ? nil : VKLayout.settingsListHeight)
            .fixedSize(horizontal: false, vertical: isShort)
        #else
        content.navigationTitle("Backups")
        #endif
    }

    private var content: some View {
        VStack(spacing: 0) {
            // Settings has no other place that says a copied item is not on disk yet.
            SaveNotices(model: model, inset: VKSpace.lg, isCompact: true)
            form
        }
    }

    private var form: some View {
        Form {
            #if os(macOS)
            checkSection
            BackupFolderSection(folder: model.folderBackup, errorMessage: $errorMessage)
            #endif
            section
        }
            .formStyle(.grouped)
            .task(id: model.session.revision) {
                reportingErrors(to: $errorMessage) { backups = try model.session.store.datedBackups() }
            }
            // An opened backup holds decrypted items: it goes when the vault locks.
            .onChange(of: isUnlocked) {
                if !isUnlocked { (opening, copiedMessage) = (nil, nil) }
            }
            .sheet(item: $opening) { opening in
                BackupSheet(model: model, backup: opening.backup, contents: opening.contents, onCopy: copy)
                    .privacyCover()
            }
            .errorAlert($errorMessage)
    }

    #if os(macOS)
    private var checkSection: some View {
        Section {
            LabeledContent {
                Button("Check a Backup…") { checks = true }
            } label: {
                // What is presented hangs on one view.
                Text("Make sure your master password opens a backup.")
                    .sheet(isPresented: $checks) {
                        BackupCheckView(checker: model.backupChecker, backups: backups)
                            .privacyCover()
                    }
            }
        }
    }
    #endif

    private var section: some View {
        Section {
            if backups.isEmpty {
                Text("No backups yet. VaultKeep makes one when you save changes, at most every 15 minutes.")
                    .foregroundStyle(.secondary)
            }
            ForEach(backups) { backup in
                HStack(spacing: VKSpace.xs) {
                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Text(backup.title)
                        Text(backup.date.formatted(.relative(presentation: .named)))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: VKSpace.xs)
                    if let mark = backup.versionMark {
                        TagPill(text: mark, systemImage: "pin.fill")
                    }
                    Button("Open…") { open(backup) }
                        .disabled(!isUnlocked)
                        .accessibilityLabel("Open the backup from \(backup.title)")
                }
                #if os(macOS)
                .contextMenu {
                    Button("Check…") {
                        model.backupChecker.source = .file(backup.url)
                        checks = true
                    }
                }
                #endif
            }
        } header: {
            Text("Backups")
        } footer: {
            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text(hint)
                if backups.contains(where: { $0.beforeVersion != nil }) {
                    Text("A backup marked with a version was made before that version changed a vault file it had not saved itself. VaultKeep keeps up to three of these.")
                }
                if let copiedMessage {
                    Label(copiedMessage, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(VKTextColor.success)
                }
            }
            .vkFooter()
        }
    }

    private func open(_ backup: VaultStore.Backup) {
        copiedMessage = nil
        do {
            let opened = try model.session.openBackup(backup)
            opening = OpenBackup(backup: backup, contents: opened.map {
                BackupContents($0, comparedTo: model.session.vault)
            })
        } catch VaultError.damaged, VaultError.unsupportedKDF {
            errorMessage = "This backup is damaged and cannot be opened. Your vault was not changed."
        } catch {
            errorMessage = ErrorText.message(for: error)
        }
    }

    private func copy(_ items: [Credential]) {
        let count = items.count == 1 ? "1 item" : "\(items.count) items"
        do {
            try model.session.copyIntoVault(items)
            let message = "Copied \(count) into your vault."
            copiedMessage = message
            announce(message)
        } catch let error as VaultSession.SessionError {
            errorMessage = ErrorText.message(for: error)
        } catch {
            // The items are in the vault, and the notice above the list says they are not saved.
            announce("\(count) not saved yet")
        }
    }
}

/// A backup picked from the list; `contents` is nil while it still needs its password.
private struct OpenBackup: Identifiable {
    let backup: VaultStore.Backup
    let contents: BackupContents?
    var id: URL { backup.id }
}

/// The items of an opened backup, the lost ones first and then those that changed since, and which of them the vault
/// still has.
struct BackupContents {
    private(set) var items: [Credential]
    private(set) var stillInVault: Set<UUID> = []
    /// Those whose values are others now. None for a backup of another vault: its items are not the same ones.
    private(set) var changed: Set<UUID> = []
    private let vaultID: UUID

    init(_ backup: UnlockedVault, comparedTo vault: UnlockedVault?) {
        items = backup.items
        vaultID = backup.vaultID
        compare(to: vault)
        items = items.filter { !stillInVault.contains($0.id) } + items.filter { changed.contains($0.id) }
            + items.filter { stillInVault.contains($0.id) && !changed.contains($0.id) }
    }

    mutating func compare(to vault: UnlockedVault?) {
        stillInVault = vault?.stillHas(items) ?? []
        changed = []
        guard let vault, vault.vaultID == vaultID else { return }
        for item in items {
            guard let now = vault[item.id], now.lastModified != item.lastModified else { continue }
            if CredentialDraft(now).differs(from: CredentialDraft(item)) { changed.insert(item.id) }
        }
    }
}

extension VaultStore.Backup {
    var title: String { date.backupTitle }
    var versionMark: String? { beforeVersion.map { "Before version \($0)" } }
}

/// An item of a backup in a list: its picture, its title, and what tells it apart.
struct ItemSummary: View {
    let item: Credential

    private var detail: (text: String, spoken: String) {
        guard item.kind == .login else { return item.subtitle }
        let site = item.urls.value.lazy.compactMap { URLMatcher.site($0)?.host }.first
        let text = [item.username.value, site ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        return (text, text)
    }

    var body: some View {
        let detail = detail
        HStack(spacing: VKSpace.xs) {
            MonogramAvatar(item, size: .small)
            VStack(alignment: .leading) {
                Text(item.displayTitle)
                if !detail.text.isEmpty {
                    Text(detail.text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(detail.spoken)
                }
            }
            .lineLimit(1)
        }
    }
}

/// Asks for the password of a backup of another vault, then lets the user pick items to copy.
private struct BackupSheet: View {
    let model: AppModel
    let backup: VaultStore.Backup
    let onCopy: ([Credential]) -> Void
    @Environment(\.dismiss) private var dismiss

    /// Nil while the backup needs its password.
    @State private var contents: BackupContents?
    @State private var selected: Set<UUID> = []
    @State private var password = ""
    @State private var isOpening = false
    @State private var passwordError: String?
    /// The item, as it is in the backup, that is compared with the one in the vault.
    @State private var compared: Credential?
    @FocusState private var passwordFocused: Bool

    init(model: AppModel, backup: VaultStore.Backup, contents: BackupContents?,
         onCopy: @escaping ([Credential]) -> Void) {
        self.model = model
        self.backup = backup
        self.onCopy = onCopy
        _contents = State(initialValue: contents)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let contents {
                    list(contents)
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
                    if let items = contents?.items {
                        Button(selected.count > 1 ? "Copy \(selected.count) Items" : "Copy Item") {
                            onCopy(items.filter { selected.contains($0.id) })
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
        // The main window, Chrome or sync can change the vault meanwhile. Rows keep their places.
        .onChange(of: model.session.revision) {
            contents?.compare(to: model.session.vault)
        }
        .onChange(of: selected) { model.session.noteActivity() }
        .onChange(of: password) { model.session.noteActivity() }
        #if os(macOS)
        .sheet(item: $compared) { item in
            BackupComparisonView(session: model.session, then: item, date: backup.title)
                .privacyCover()
        }
        .frame(width: VKLayout.backupSheetWidth, height: contents == nil ? nil : VKLayout.backupSheetHeight)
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
                            .foregroundStyle(VKTextColor.danger)
                    }
                }
                .vkFooter()
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .focusedOnAppear($passwordFocused)
    }

    @ViewBuilder
    private func list(_ contents: BackupContents) -> some View {
        if contents.items.isEmpty {
            ContentUnavailableView("No Items", systemImage: "tray", description: Text("This backup is empty."))
        } else {
            List(contents.items) { item in
                HStack(spacing: VKSpace.xs) {
                    Toggle(isOn: Binding(
                        get: { selected.contains(item.id) },
                        set: { if $0 { selected.insert(item.id) } else { selected.remove(item.id) } })) {
                        row(item, in: contents)
                    }
                    #if os(macOS)
                    if contents.changed.contains(item.id) {
                        Button("Compare…") { compared = item }
                            .accessibilityLabel("Compare \(item.displayTitle)")
                    }
                    #endif
                }
            }
        }
    }

    private func row(_ item: Credential, in contents: BackupContents) -> some View {
        HStack(spacing: VKSpace.xs) {
            ItemSummary(item: item)
            Spacer(minLength: VKSpace.xs)
            if contents.changed.contains(item.id) {
                TagPill(text: "Changed since", systemImage: "pencil")
            } else if contents.stillInVault.contains(item.id) {
                // Under another id it may be a second account, so say no more than that it looks like one.
                TagPill(text: model.session.vault?[item.id] == nil ? "Similar in your vault" : "In your vault",
                        systemImage: "checkmark")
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
                contents = BackupContents(opened, comparedTo: model.session.vault)
                password = ""
            } catch VaultError.wrongPasswordOrCorrupted, VaultError.damaged, VaultError.unsupportedKDF {
                fail("Wrong master password, or the backup is damaged.")
            } catch {
                fail(ErrorText.message(for: error))
            }
        }
    }

    private func fail(_ message: String) {
        passwordError = message
        announce(message)
    }
}

private extension CredentialDraft {
    /// By the bytes, too: a website gets those.
    func differs(from other: CredentialDraft) -> Bool {
        self != other || !username.hasSameBytes(as: other.username) || !password.hasSameBytes(as: other.password)
            || !urls.hasSameBytes(as: other.urls)
    }
}

#if os(macOS)
/// An item as it was in a backup beside what it is now, to put values back.
struct BackupComparisonView: View {
    let session: VaultSession
    let then: Credential
    /// Of the backup.
    let date: String

    @Environment(\.dismiss) private var dismiss
    /// What the table shows of the item in the vault. What is saved is made of it, so it has to be that still.
    @State private var now: CredentialDraft?
    /// The labels of the values that are not put back. By these a choice outlasts a change of the item.
    @State private var leftOut: Set<String> = []
    @State private var areSecretsShown = false
    @State private var note: String?
    @State private var problem: String?

    var body: some View {
        let old = CredentialDraft(then)
        let rows = now.map { ComparedValue.differences(between: [old, $0]) } ?? []
        let chosen = rows.filter { !leftOut.contains($0.label) }
        VStack(spacing: 0) {
            HStack(spacing: VKSpace.xs) {
                Text(then.displayTitle)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if rows.contains(where: \.isSecret) {
                    RevealButton(label: "secrets", isRevealed: $areSecretsShown)
                }
            }
            .padding(.leading, VKSpace.lg)
            .padding(.trailing, VKSpace.sm)
            .frame(height: VKLayout.headerHeight)
            Divider()
            if rows.isEmpty {
                VKMessage(title: now == nil ? "No longer in your vault" : "Nothing differs",
                          message: now == nil ? "Copy the item from the backup to have it again."
                              : "The item in your vault has these values.",
                          systemImage: now == nil ? "tray" : "checkmark")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: VKSpace.md) {
                        ComparisonTable(columnCount: 2, rows: rows, areSecretsShown: areSecretsShown) { index in
                            Text(index == 0 ? "Then, \(date)" : "Now")
                                .fontWeight(.semibold)
                                .padding(.bottom, VKSpace.sm)
                        } accessory: { row in
                            Toggle("Put back \(row.label)", isOn: Binding(
                                get: { !leftOut.contains(row.label) },
                                set: { if $0 { leftOut.remove(row.label) } else { leftOut.insert(row.label) } }))
                                .labelsHidden()
                                .toggleStyle(.checkbox)
                        }
                        Text("The values with a check mark are put back. A password that is replaced stays in the old passwords of the login.")
                            .foregroundStyle(.secondary)
                    }
                    .padding(VKSpace.lg)
                }
            }
            VKActionBar(actions: [
                VKAction(title: chosen.count == rows.count ? "Put Back This Version" : "Put Back \(chosen.count) of \(rows.count)",
                         systemImage: "arrow.uturn.backward", shortcut: .init(.return, modifiers: .command),
                         isEnabled: !chosen.isEmpty) { putBack(chosen, from: old) },
                VKAction(title: "Cancel", systemImage: "xmark", shortcut: .cancelAction) { dismiss() },
            ]) {
                VKBarTitle(title: note ?? "From a backup", systemImage: note == nil ? "clock.arrow.circlepath" : "exclamationmark.triangle")
            }
        }
        .frame(width: VKLayout.comparisonWidth, height: VKLayout.comparisonHeight)
        .onAppear { now = live }
        .onChange(of: session.revision, compareAgain)
        .onChange(of: areSecretsShown) { session.noteActivity() }
        .errorAlert($problem)
    }

    private var live: CredentialDraft? { session.vault?[then.id].map(CredentialDraft.init) }

    /// The main window, Chrome or sync can change the item while it is shown here.
    private func compareAgain() {
        let live = live
        guard live != now else { return }
        now = live
        note = "The item changed just now"
        announce("The item changed just now. Compare it again.")
    }

    private func putBack(_ rows: [ComparedValue], from old: CredentialDraft) {
        guard let now, live == now else { return compareAgain() }
        do {
            try session.update(then.id, to: ComparedValue.copy(rows, from: old, to: now))
            announce("Put back \(then.displayTitle)")
            dismiss()
        } catch {
            problem = ErrorText.message(for: error)
        }
    }
}
#endif
