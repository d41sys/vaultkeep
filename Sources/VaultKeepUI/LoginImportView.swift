#if os(macOS)
import SwiftUI
import VaultCore
import VaultPlatform

/// The sheet of one import: for a CSV file of no known source the columns to assign, for a KeePass file the password it
/// needs, then the preview, then the report with the offer to delete the file. Preview and report show titles,
/// usernames and websites of the file, and never another value.
struct LoginImportView: View {
    let importer: LoginImporter
    let session: VaultSession
    /// Of a KeePass file, and only until it is open.
    @State private var password = ""

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(title)
                .toolbar { toolbar }
        }
        .frame(width: VKLayout.editorWidth, height: VKLayout.editorHeight)
        // Sync, Chrome or the command line can change the vault while the preview is open.
        .task(id: session.revision) { await importer.compare() }
        .onChange(of: importer.choices) { session.noteActivity() }
        .onChange(of: importer.assignment) { session.noteActivity() }
        .onChange(of: password) { session.noteActivity() }
        .onChange(of: isLocked) { if !isLocked { password = "" } }
    }

    private var isLocked: Bool {
        if case .locked = importer.phase { true } else { false }
    }

    private var canOpen: Bool {
        if case .locked(isOpening: false) = importer.phase { true } else { false }
    }

    private func openKeePass() {
        guard canOpen else { return }
        session.noteActivity()
        Task { await importer.unlock(password: password) }
    }

    /// What became of the last try to import, for VoiceOver.
    private var outcome: String? {
        if case .imported = importer.phase { return title }
        if let error = importer.saveError { return ImportPreviewList.failedText(ErrorText.message(for: error)) }
        return importer.vaultChanged ? ImportPreviewList.vaultChangedText : nil
    }

    private var title: String {
        switch importer.phase {
        case .idle, .reading: "Import"
        case .refused: "Cannot Import This File"
        case .locked: "Import from KeePass"
        case .assigning: "Assign Columns"
        case .preview(let preview): "Import from \(preview.sourceName ?? importer.fileName)"
        case .imported: "Import Finished"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch importer.phase {
        case .idle:
            Color.clear
        case .reading:
            ProgressView("Reading \(importer.fileName)…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .refused(let error):
            let reason = ErrorText.message(for: error)
            VKMessage(title: importer.fileName, message: reason, systemImage: "doc.badge.ellipsis")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onAppear { announce("\(title). \(reason)") }
        case .locked(let isOpening):
            KeePassPasswordStep(
                fileName: importer.fileName, keyFileName: importer.keyFileName,
                errorMessage: importer.unlockError.map(ErrorText.message(for:)), isOpening: isOpening,
                password: $password, onOpen: openKeePass,
                onKeyFile: { picked in
                    session.noteActivity()
                    switch picked {
                    case .success(let url): Task { await importer.chooseKeyFile(url) }
                    case .failure(let error): importer.keyFileFailed(error)
                    }
                },
                onRemoveKeyFile: importer.removeKeyFile)
        case .assigning(let table):
            if table.asksAboutFirstRow(importer.assignment) {
                FirstRowQuestion(table: table) { isNames in
                    if isNames { importer.assignment.firstRowIsNames = true } else { importer.refuseFirstRow() }
                }
            } else {
                AssignColumnsList(table: table,
                                  assignment: Binding(get: { importer.assignment },
                                                      set: { importer.assignment = $0 }))
            }
        case .preview(let preview):
            ImportPreviewList(preview: preview, omitted: importer.notImported, saveError: importer.saveError.map(ErrorText.message(for:)),
                              vaultChanged: importer.vaultChanged,
                              choices: Binding(get: { importer.choices }, set: { importer.choices = $0 }))
                .disabled(importer.isSaving)
        case .imported(let report):
            ImportReportForm(report: report, fileName: importer.fileName, fileState: importer.fileState,
                             onDelete: { Task { await importer.deleteFile() } })
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        switch importer.phase {
        case .locked(let isOpening):
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", role: .cancel) { importer.close() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isOpening ? "Opening…" : "Open", action: openKeePass)
                    .disabled(!canOpen)
            }
        case .assigning(let table):
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", role: .cancel) { importer.close() }
            }
            // The question about the first row has its own buttons, so that Return answers nothing.
            if !table.asksAboutFirstRow(importer.assignment) {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Continue") { Task { await importer.assign() } }
                        .disabled(importer.assignment.problem != nil)
                }
            }
        case .preview(let preview):
            if preview.sourceName == nil {
                // At the leading end of the sheet's buttons.
                ToolbarItem(placement: .destructiveAction) {
                    Button("Back to Columns") { importer.back() }
                        .disabled(importer.isSaving)
                }
            }
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", role: .cancel) { importer.close() }
                    .disabled(importer.isSaving)
            }
            ToolbarItem(placement: .confirmationAction) {
                let count = preview.importCount(choices: importer.choices)
                Button(importer.isSaving ? "Importing…" : count == 0 ? "Finish Without Importing"
                       : count == 1 ? "Import 1 Item" : "Import \(count) Items") {
                    Task {
                        await importer.importLogins()
                        if let outcome { announce(outcome) }
                    }
                }
                .disabled(importer.isSaving)
            }
        case .imported:
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { importer.close() }
            }
        case .idle, .reading, .refused:
            ToolbarItem(placement: .cancellationAction) {
                Button("Close", role: .cancel) { importer.close() }
            }
        }
    }
}

/// What an import would do, apart from the model, so that it only shows what it is given.
struct ImportPreviewList: View {
    let preview: ImportPreview
    /// What the vault does not get with `choices`.
    let omitted: [Omission]
    let saveError: String?
    var vaultChanged = false
    @Binding var choices: [Int: ConflictChoice]

    static let vaultChangedText = "The vault changed, so nothing was imported yet. Check the list, then import again."
    static func failedText(_ error: String) -> String { "Nothing was imported. \(error)" }

    var body: some View {
        // A list, not a form: it makes only the rows on screen, and there can be thousands of conflicts.
        List {
            if vaultChanged {
                Label(Self.vaultChangedText, systemImage: "arrow.triangle.2.circlepath")
            }
            if let saveError {
                Label(Self.failedText(saveError), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(VKTextColor.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            MissingNotice(itemSource: preview.itemSource, sourceName: preview.sourceName)
            if let picked = preview.onePif {
                OnePifNotice(picked: picked)
            }
            Section {
                LabeledContent("To add", value: preview.added.count, format: .number)
                // Of a file with only logins, the number says it all.
                if !preview.addedKinds.keys.allSatisfy({ $0 == .login }) {
                    note("\(kinds(preview.addedKinds)).")
                }
                if !preview.completions.isEmpty {
                    LabeledContent("To complete", value: preview.completions.count, format: .number)
                }
                LabeledContent("Already saved, skipped", value: preview.alreadySaved.count, format: .number)
                LabeledContent("In conflict", value: preview.conflicts.count, format: .number)
                LabeledContent("Not readable", value: preview.unreadable.count, format: .number)
                if preview.trashed > 0 {
                    LabeledContent("In the \(preview.itemSource.trashName), left out", value: preview.trashed, format: .number)
                }
                if preview.attachedFiles > 0 {
                    LabeledContent("Attached files, not imported", value: preview.attachedFiles, format: .number)
                }
                if !preview.unusableCodes.isEmpty {
                    note(preview.names.isEmpty
                         ? "Not a usable one-time code, so kept as a secret custom field: \(rows(preview.unusableCodes))."
                         : "A second or unusable one-time code, kept as a secret custom field: \(named(preview.unusableCodes, preview.names)).")
                }
                if !preview.keptColumns.isEmpty {
                    note("Kept as secret custom fields: \(columns(preview.keptColumns)).")
                }
            }
            if !preview.completions.isEmpty {
                Section("Adds to a saved item") {
                    explanation("Complete adds what the saved item lacks, and changes nothing it has.")
                    matches(preview.completions, all: "All completions")
                }
            }
            if !preview.conflicts.isEmpty {
                Section("In conflict with a saved item") {
                    explanation("Add as new keeps both. Update takes the file’s values. The old password goes to the history, and other old values become secret fields.")
                    matches(preview.conflicts, all: "All conflicts")
                }
            }
            if omitted.contains(where: \.what.isImported) {
                Section("Check these") {
                    OmissionRows(omitted: omitted, areImported: true, names: preview.names, usernames: preview.usernames,
                                 alike: preview.alikeItems, source: preview.itemSource)
                }
            }
            if !omitted.allSatisfy(\.what.isImported) {
                Section("Not imported") {
                    if preview.attachedFiles > 0 {
                        explanation("Save the attached files from \(preview.sourceName ?? "the other app") before you leave it."
                            + (preview.attachments.isEmpty ? "" : " Each item keeps the names of its files."))
                    }
                    PasskeyRow(omitted: omitted, source: preview.itemSource)
                    OmissionRows(omitted: omitted, areImported: false, names: preview.names, usernames: preview.usernames,
                                 alike: preview.alikeItems, source: preview.itemSource)
                }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// A row, not a footer: a list cuts a footer off after one line.
    private func explanation(_ text: String) -> some View { note(text) }

    @ViewBuilder
    private func matches(_ matches: [ImportPreview.Match], all: String) -> some View {
        let forAll = forAll(matches)
        let isMixed = forAll.wrappedValue == nil
        Picker(all, selection: forAll) {
            if isMixed { Text("Mixed").tag(ConflictChoice?.none) }
            ForEach(ConflictChoice.allCases, id: \.self) {
                Text($0.title(completes: matches.first?.completes == true)).tag(ConflictChoice?.some($0))
            }
        }
        ForEach(matches) { row($0) }
    }

    /// Nil while the rows have different choices.
    private func forAll(_ matches: [ImportPreview.Match]) -> Binding<ConflictChoice?> {
        Binding(get: {
            let first = matches.first.map { choices[$0.number] ?? $0.defaultChoice }
            return matches.allSatisfy { (choices[$0.number] ?? $0.defaultChoice) == first } ? first : nil
        }, set: { choice in
            guard let choice else { return }
            var new = choices
            for match in matches { new[match.number] = match.allowed(choice) }
            choices = new
        })
    }

    private func row(_ match: ImportPreview.Match) -> some View {
        let title = match.existing.displayTitle
        let account = [match.draft.username, match.host].filter { !$0.isEmpty }.joined(separator: " · ")
        let name = preview.names[match.number] ?? ""
        let choice = choices[match.number] ?? match.defaultChoice
        let number = preview.names.isEmpty ? "row \(match.number)"
            : "“\(name)”" + (preview.alikeMatches.contains(match.number) ? ", item \(match.number) of the file" : "")
        let more = match.rowCount - 1
        let others = more == 0 ? "" : " and \(more) more " + (preview.names.isEmpty ? "row" : "item") + (more == 1 ? "" : "s")
        let place = match.existing.archived.value ? "in the archive" : ""
        let second = [account, place, number + others].filter { !$0.isEmpty }.joined(separator: " · ")
        let differs = (match.differences.map(\.title) + (match.addsOldPasswords ? ["old passwords"] : []))
            .formatted(.list(type: .and))
        return LabeledContent {
            Picker("For \(title), \(number)\(others)", selection: Binding(
                get: { choice }, set: { choices[match.number] = $0 })) {
                ForEach(match.choices, id: \.self) {
                    Text($0.title(completes: match.completes)).tag($0)
                }
            }
            .labelsHidden()
            .fixedSize()
        } label: {
            VStack(alignment: .leading, spacing: VKSpace.hair) {
                Text(title)
                Text(second)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(match.completes ? "Adds \(differs)\(choice == .update ? keptTitle(match) : "")"
                     : match.isBlocked ? "The saved item cannot take \(untaken(match))"
                     : match.canUpdate ? "Different \(differs)" : "Different \(differs) · can only be added: \(reason(match))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if choice == .update, match.oldPasswordsLeftOut > 0 {
                    Text("\(unfit(match.oldPasswordsLeftOut)): the history keeps \(Credential.historyLimit)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !match.completes, match.canUpdate, !match.replaced.isEmpty {
                    Text("Update keeps the old \(match.replaced.map(\.title).formatted(.list(type: .and))) in secret fields")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(2)
            .truncationMode(.middle)
        }
    }
}

extension ImportPreviewList {
    /// Said on a completion whose title in the file is another: it is not stored.
    private func keptTitle(_ match: ImportPreview.Match) -> String {
        match.lostTitle == nil ? "" : " · keeps the title “\(match.existing.title.value)”"
    }

    private func untaken(_ match: ImportPreview.Match) -> String {
        let parts = (match.barred.isEmpty ? [] : ["its http address"])
            + (match.oldPasswordsLeftOut == 0 ? [] : ["its old passwords"])
            + (match.leavesFieldsOut ? ["its custom fields"] : [])
        return parts.formatted(.list(type: .and))
    }

    private func reason(_ conflict: ImportPreview.Match) -> String {
        if conflict.differences.contains(.title) { return "an update keeps the saved title" }
        if !conflict.updateChanges { return "an update would change nothing" }
        return "the file has more for this item"
    }
}

/// Something to know about an import before the numbers of it.
private struct ImportNotice: View {
    let text: String
    let systemImage: String
    var color = Color.secondary

    var body: some View {
        Label {
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(color)
        }
        .listRowSeparator(.hidden)
    }
}

/// Said before and after an import from a program whose file leaves something out without a sign of it.
private struct MissingNotice: View {
    let itemSource: ItemSource?
    let sourceName: String?

    var body: some View {
        if itemSource == .onePassword {
            passkeys("1Password")
        } else if itemSource == .bitwarden {
            ImportNotice(text: "Attached files are not in this file. Save them from Bitwarden before you leave it.",
                         systemImage: "paperclip", color: .orange)
        } else if itemSource == .protonPass {
            ImportNotice(text: "Vaults that others share with you are not in this file. Copy what you need from them before you leave Proton Pass.",
                         systemImage: "person.2", color: .orange)
        } else if itemSource == .dashlane {
            passkeys("Dashlane")
            ImportNotice(text: "Attached files, and logins that others share with you only to fill in, are not in this file either. Save what you need before you leave Dashlane.",
                         systemImage: "paperclip", color: .orange)
        } else if sourceName == ImportSource.apple.name {
            passkeys(ImportSource.apple.name)
        } else if sourceName == ImportSource.lastPass.name {
            ImportNotice(text: "LastPass leaves one-time codes and attached files out of this file. Set the codes up again and save the files before you leave LastPass.",
                         systemImage: "exclamationmark.triangle", color: .orange)
        }
    }

    private func passkeys(_ program: String) -> some View {
        ImportNotice(text: "Passkeys are not in this file. On each site where you use one, create a new passkey elsewhere or set a password before you leave \(program).",
                     systemImage: "person.badge.key", color: .orange)
    }
}

private extension ItemSource? {
    /// What the program calls the place for what was deleted.
    var trashName: String { self == .keePass ? "Recycle Bin" : "trash" }
}

/// Said above the passkeys of a list: what to do about them.
private struct PasskeyRow: View {
    let omitted: [Omission]
    let source: ItemSource?

    var body: some View {
        // They come first.
        if omitted.first?.what == .passkey {
            ImportNotice(text: "VaultKeep does not import passkeys. On each site where you use one, create a new passkey elsewhere or set a password before you leave \(source?.name ?? "the other app").",
                         systemImage: "person.badge.key", color: .orange)
        }
    }
}

/// Said before an import from 1Password 7.
private struct OnePifNotice: View {
    let picked: OnePifPick

    var body: some View {
        ImportNotice(text: "1Password 7 exports one vault at a time, so import the file of each vault. This import is not yet confirmed with a real export: check your logins before you delete anything."
                     + (picked == .file ? " To have attached files named, choose the .1pif folder, not the file inside it." : ""),
                     systemImage: "info.circle")
    }
}

/// What was imported, and what to do with the file.
struct ImportReportForm: View {
    let report: LoginImporter.Report
    let fileName: String
    let fileState: LoginImporter.FileState
    let onDelete: () -> Void

    var body: some View {
        // A list, not a form: everything that was left behind has a row, and there can be thousands.
        List {
            MissingNotice(itemSource: report.itemSource, sourceName: report.sourceName)
            Section {
                LabeledContent("Added", value: report.added, format: .number)
                if report.completed > 0 {
                    LabeledContent("Completed", value: report.completed, format: .number)
                }
                LabeledContent("Updated", value: report.updated, format: .number)
                LabeledContent("Already saved, skipped", value: report.alreadySaved, format: .number)
                if !report.skipped.isEmpty {
                    LabeledContent("Skipped by your choice", value: report.skipped.count, format: .number)
                }
                if !report.unreadable.isEmpty {
                    LabeledContent("Not readable", value: report.unreadable.count, format: .number)
                }
                if report.trashed > 0 {
                    LabeledContent("In the \(report.itemSource.trashName), left out", value: report.trashed, format: .number)
                }
                if report.attachments > 0 {
                    LabeledContent("Attached files, not imported", value: report.attachments, format: .number)
                }
            }
            Section {
                Group {
                    if report.itemSource == .keePass {
                        Label("“\(fileName)” was not changed. It still holds these items, encrypted as before.",
                              systemImage: "lock.doc")
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        file
                    }
                    if canStillDelete, !report.notImported.isEmpty {
                        Label(report.notImported.allSatisfy(\.what.isImported)
                              ? "Compare the items below with \(report.sourceName ?? "the other app") before you delete the file."
                              : "Not everything in the file is in your vault: see the list below. Delete the file only once you no longer need what is in it.",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(VKTextColor.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                // One matter: what is said of the file, and its button.
                .listRowSeparator(.hidden)
            }
            if report.notImported.contains(where: \.what.isImported) {
                Section("Check these") {
                    OmissionRows(omitted: report.notImported, areImported: true, names: report.names, usernames: report.usernames,
                                 alike: report.alikeItems, source: report.itemSource)
                }
            }
            if !report.notImported.allSatisfy(\.what.isImported) {
                Section("Not in your vault") {
                    PasskeyRow(omitted: report.notImported, source: report.itemSource)
                    OmissionRows(omitted: report.notImported, areImported: false, names: report.names, usernames: report.usernames,
                                 alike: report.alikeItems, source: report.itemSource)
                }
            }
        }
        .onChange(of: fileText) { announce(fileText) }
    }

    private var canStillDelete: Bool {
        if report.itemSource == .keePass { return false }
        return switch fileState {
        case .kept, .deleting, .notDeleted: true
        case .deleted, .gone, .changed: false
        }
    }

    private var fileText: String {
        switch fileState {
        case .kept, .deleting:
            "“\(fileName)” still holds your passwords in plain text. Anyone who can open it can read them."
        case .deleted:
            "“\(fileName)” was deleted. \(filesLeft)Other copies, for example in Time Machine or a synced folder, stay."
        case .gone:
            "“\(fileName)” is no longer where it was. If you moved it, it still holds your passwords in plain text."
        case .changed:
            "“\(fileName)” has changed since it was read, so it was not deleted. It holds passwords in plain text."
        case .notDeleted(let error):
            "“\(fileName)” could not be deleted and still holds your passwords in plain text. \(ErrorText.message(for: error))"
        }
    }

    /// What 1Password 7 saved beside the data file, which only that was deleted of.
    private var filesLeft: String {
        switch report.onePif {
        case .folder where report.leavesFiles: "The other files in its folder, such as attached files, are still on disk, unencrypted. "
        case .file: "Attached files that 1Password saved beside it, if any, are still on disk, unencrypted. "
        default: ""
        }
    }

    @ViewBuilder
    private var file: some View {
        switch fileState {
        case .kept, .deleting:
            message(systemImage: "doc.text")
            let isDeleting = if case .deleting = fileState { true } else { false }
            Button(isDeleting ? "Deleting…" : "Delete File", role: .destructive, action: onDelete)
                .buttonStyle(.vkSecondary)
                .disabled(isDeleting)
        case .deleted:
            message(systemImage: "checkmark.circle")
        case .gone:
            message(systemImage: "questionmark.folder")
        case .changed:
            message(systemImage: "exclamationmark.triangle")
        case .notDeleted:
            message(systemImage: "exclamationmark.triangle")
            Button("Try Again", role: .destructive, action: onDelete)
                .buttonStyle(.vkSecondary)
        }
    }

    private func message(systemImage: String) -> some View {
        Label(fileText, systemImage: systemImage)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// "1 old password does not fit", "3 old passwords do not fit".
private func unfit(_ count: Int) -> String {
    count == 1 ? "1 old password does not fit" : "\(count) old passwords do not fit"
}

/// One row for each thing of the file that the vault does not get, or for each it has that should be looked at, however
/// many there are: a list makes only those on screen.
private struct OmissionRows: View {
    let omitted: [Omission]
    let areImported: Bool
    let names: [Int: String]
    let usernames: [Int: String]
    /// Items of the file that would read the same are told apart by their numbers, also if only one is left out.
    let alike: Set<Int>
    let source: ItemSource?

    var body: some View {
        // Not the indices as they are: a list takes rows with equal ids for one, and the matches have numbers as theirs.
        return ForEach(omitted.indices.filter { omitted[$0].what.isImported == areImported }, id: \.omissionID) { index in
            row(omitted[index], isAlone: omitted[index].number.map { !alike.contains($0) } ?? true)
        }
    }

    private func reading(_ number: Int) -> [String] {
        [names[number] ?? "Row \(number)", usernames[number] ?? ""]
    }

    private func row(_ omission: Omission, isAlone: Bool) -> some View {
        var item = ""
        if case .column(let name) = omission.what {
            item = "Column “\(name)”"
        } else if case .outsideItems(let place, _) = omission.what {
            item = place
        } else if case .folder(let name, _) = omission.what {
            item = name.isEmpty ? "A folder" : "\(source == .keePass ? "Group" : "Folder") “\(name)”"
        } else if case .besideData = omission.what {
            item = "The .1pif folder"
        } else if case .attachment = omission.what, omission.number == nil {
            item = "Attachments folder"
        } else if let number = omission.number {
            item = reading(number).filter { !$0.isEmpty }.joined(separator: " · ")
            if !isAlone { item += ", item \(number) of the file" }
        }
        return VStack(alignment: .leading, spacing: VKSpace.hair) {
            Text(item)
            Text(what(omission.what))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        // Nothing is cut: this is what gets checked before the file is deleted.
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func what(_ what: Omission.What) -> String {
        switch what {
        case .address(let address): "\(address.hidingUserInfo) is not added: the login has an https address"
        case .oldPasswords(let count): unfit(count)
        case .fields(let count):
            (count == 1 ? "1 custom field does not fit" : "\(count) custom fields do not fit")
                + ": an item takes \(LoginImport.fieldLimit.formatted()) from files"
        case .title(let title): "The title “\(title)” is not kept"
        case .skipped: "Skipped by your choice"
        case .unreadable: names.isEmpty ? "Has more or fewer cells than there are columns" : "Cannot be read"
        case .wrongKind: "Is of a kind VaultKeep does not know, or has card values and is not a card"
        case .empty: "Has nothing to import"
        case .attachment(let file): "Attached file \(file)"
        case .passkey: "Has a passkey, which is not imported"
        case .oldReference: "An old password refers to another entry, so it is not kept"
        case .reference(let field): "“\(field)” refers to another entry. VaultKeep keeps the reference as text, not what it stands for"
        case .repeated(let field): "“\(field)” is in the entry more than once. VaultKeep imports only the last"
        case .htmlEscape: "Imported as it is, with a sign like “&amp;” that may stand for “&”: compare it with \(ImportSource.lastPass.name)"
        case .expiry: "Its expiry date cannot be read, so it is not imported"
        case .setting(let name): "\(name) settings are not imported"
        case .unknown(let key): "Holds “\(key)”, which VaultKeep does not know"
        case .outsideItems(_, let key?): "Holds “\(key)”, which VaultKeep does not know"
        case .outsideItems(_, nil): source == .keePass ? "Its notes or description are not imported" : "Its description is not imported"
        case .folder(_, trashed: false): "Has no \(source == .keePass ? "entries" : "items"), so its name is not imported"
        case .folder(_, trashed: true): "In the \(source.trashName)"
        case .besideData(let name): "Holds “\(name)”, which is not imported"
        case .trashed: "In the \(source.trashName)"
        case .column: "Left out, not imported"
        }
    }
}

private struct OmissionID: Hashable { let index: Int }

private extension Int {
    var omissionID: OmissionID { OmissionID(index: self) }
}

/// "1 login, 3 secure notes and 2 cards".
private func kinds(_ counts: [ItemKind: Int]) -> String {
    ItemKind.allCases.compactMap { kind in
        counts[kind].map { "\($0.formatted()) \($0 == 1 ? kind.name : kind.pluralTitle.lowercased())" }
    }
    .formatted(.list(type: .and))
}

/// "row 3", "rows 3, 5–9 and 12".
private func rows(_ numbers: [Int]) -> String {
    let runs = IndexSet(numbers).rangeView.map { run in
        let first = run.lowerBound.formatted(.number.grouping(.never))
        return run.count == 1 ? first : first + "–" + (run.upperBound - 1).formatted(.number.grouping(.never))
    }
    return (numbers.count == 1 ? "row " : "rows ") + runs.formatted(.list(type: .and))
}

/// The items by name, or the rows by number where they have no names.
private func named(_ numbers: [Int], _ names: [Int: String]) -> String {
    names.isEmpty ? rows(numbers) : listed(numbers) { "“\(names[$0] ?? String($0))”" }
}

/// Cut after 20: thousands of names in one text would have to be laid out at once.
private func listed<Element>(_ elements: [Element], _ name: (Element) -> String) -> String {
    let shown = 20
    let more = elements.count > shown ? ["\(elements.count - shown) more"] : []
    return (elements.prefix(shown).map(name) + more).formatted(.list(type: .and))
}

/// "the column “pin”", "the columns “pin” and “junk”".
private func columns(_ names: [String]) -> String {
    (names.count == 1 ? "the column " : "the columns ") + names.map { "“\($0)”" }.formatted(.list(type: .and))
}

private extension ConflictChoice {
    func title(completes: Bool) -> String {
        switch self {
        case .add: "Add as new"
        case .update: completes ? "Complete" : "Update"
        case .skip: "Skip"
        }
    }
}
#endif
