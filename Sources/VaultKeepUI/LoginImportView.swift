#if os(macOS)
import SwiftUI
import VaultCore
import VaultPlatform

/// The sheet of one import: for a CSV file of no known source the columns to assign, then the preview, then the report
/// with the offer to delete the file. Preview and report show titles, usernames and websites of the file, and never
/// another value.
struct LoginImportView: View {
    let importer: LoginImporter
    let session: VaultSession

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
            ImportPreviewList(preview: preview, saveError: importer.saveError.map(ErrorText.message(for:)),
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
                let count = preview.added.count
                    + (preview.completions + preview.conflicts).count(where: { importer.choices[$0.number] != .skip })
                Button(importer.isSaving ? "Importing…" : count == 0 ? "Finish Without Importing"
                       : count == 1 ? "Import 1 Login" : "Import \(count) Logins") {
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
            if preview.isFromOnePassword {
                PasskeyNotice()
            }
            Section {
                LabeledContent("To add", value: preview.added.count, format: .number)
                if !preview.completions.isEmpty {
                    LabeledContent("To complete", value: preview.completions.count, format: .number)
                }
                LabeledContent("Already saved, skipped", value: preview.alreadySaved.count, format: .number)
                LabeledContent("In conflict", value: preview.conflicts.count, format: .number)
                LabeledContent("Not readable", value: preview.unreadable.count, format: .number)
                if preview.trashed > 0 {
                    LabeledContent("In the trash, left out", value: preview.trashed, format: .number)
                }
                if !preview.attachments.isEmpty {
                    LabeledContent("Attached files, not imported", value: preview.attachments.count, format: .number)
                }
                if !preview.unreadable.isEmpty {
                    note(preview.names.isEmpty
                         ? "Not imported, because they have more or fewer cells than there are columns: \(rows(preview.unreadable))."
                         : "Not imported, because they cannot be read: \(named(preview.unreadable, preview.names)).")
                }
                if !preview.empty.isEmpty {
                    note(preview.names.isEmpty
                         ? "Nothing to import, because their values are only in columns you left out: \(rows(preview.empty))."
                         : "Nothing to import, because they are empty: \(named(preview.empty, preview.names)).")
                }
                if !preview.unusableCodes.isEmpty {
                    note(preview.names.isEmpty
                         ? "Not a usable one-time code, so kept as a secret custom field: \(rows(preview.unusableCodes))."
                         : "A second or unusable one-time code, kept as a secret custom field: \(named(preview.unusableCodes, preview.names)).")
                }
                if !preview.insecureAddresses.isEmpty {
                    note("An http address is not added to a login that has an https one: \(addresses(preview.insecureAddresses)).")
                }
                if !preview.fullHistories.isEmpty {
                    note(preview.names.isEmpty
                         ? "Old passwords not added, because the history of the login is full: \(rows(preview.fullHistories))."
                         : "Old passwords not added, because the history of the login is full: \(named(preview.fullHistories, preview.names)).")
                }
                if !preview.keptColumns.isEmpty {
                    note("Kept as secret custom fields: \(columns(preview.keptColumns)).")
                }
                if !preview.leftOut.isEmpty {
                    note("Left out, not imported: \(columns(preview.leftOut)).")
                }
            }
            if !preview.attachments.isEmpty {
                Section("Attached files, not imported") {
                    explanation("Save these files from 1Password before you leave it. Each login keeps the names.")
                    ForEach(Array(preview.attachments.enumerated()), id: \.offset) { _, attachment in
                        VStack(alignment: .leading, spacing: VKSpace.hair) {
                            Text(attachment.file)
                            Text(preview.names[attachment.number] ?? "")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            if !preview.completions.isEmpty {
                Section("Adds to a saved login") {
                    explanation("Complete adds what the saved login lacks, and changes nothing it has.")
                    matches(preview.completions, all: "All completions")
                }
            }
            if !preview.conflicts.isEmpty {
                Section("In conflict with a saved login") {
                    explanation("Add as new keeps both. Update takes the file’s values. The old password goes to the history, and other old values become secret fields.")
                    matches(preview.conflicts, all: "All conflicts")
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
        Picker(all, selection: forAll) {
            if forAll.wrappedValue == nil { Text("Mixed").tag(ConflictChoice?.none) }
            ForEach(ConflictChoice.allCases, id: \.self) {
                Text($0.title(completes: matches.first?.completes == true)).tag(ConflictChoice?.some($0))
            }
        }
        ForEach(matches) { match in
            row(match)
        }
    }

    /// Nil while the rows have different choices.
    private func forAll(_ matches: [ImportPreview.Match]) -> Binding<ConflictChoice?> {
        Binding(get: {
            let all = Set(matches.map { choices[$0.number] ?? $0.defaultChoice })
            return all.count == 1 ? all.first : nil
        }, set: { choice in
            guard let choice else { return }
            var new = choices
            for match in matches { new[match.number] = match.allowed(choice) }
            choices = new
        })
    }

    private func row(_ match: ImportPreview.Match) -> some View {
        let title = match.existing.displayTitle
        let host = match.draft.urls.lazy.compactMap { URLMatcher.site($0)?.host }.first
        let account = [match.draft.username, host ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        // Two items can match one login, and then only their own titles tell them apart.
        let name = preview.names[match.number]
        let number = preview.names.isEmpty ? "row \(match.number)" : name.flatMap { $0 == title ? nil : "“\($0)” in the file" }
        let second = [account, number ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        let differs = (match.differences.map(\.title) + (match.addsOldPasswords ? ["old passwords"] : []))
            .formatted(.list(type: .and))
        return LabeledContent {
            Picker("For \(title), \(number ?? name ?? "")", selection: Binding(
                get: { choices[match.number] ?? match.defaultChoice }, set: { choices[match.number] = $0 })) {
                ForEach(match.choices, id: \.self) {
                    Text($0.title(completes: match.completes)).tag($0)
                }
            }
            .labelsHidden()
            .fixedSize()
        } label: {
            VStack(alignment: .leading, spacing: VKSpace.hair) {
                Text(title)
                if !second.isEmpty {
                    Text(second)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(match.completes ? "Adds \(differs)\(keptTitle(match))"
                     : match.canUpdate ? "Different \(differs)" : "Different \(differs) · can only be added: \(reason(match))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if match.oldPasswordsLeftOut > 0 {
                    Text("\(match.oldPasswordsLeftOut) old passwords do not fit: the history keeps \(Credential.historyLimit)")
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
        let saved = match.existing.title.value
        guard !saved.isEmpty, !match.draft.title.isEmpty, match.draft.title != saved else { return "" }
        return " · keeps the title “\(saved)”"
    }

    /// Each left-out address with the item it is from.
    private func addresses(_ leftOut: [LeftOutAddress]) -> String {
        listed(leftOut) {
            let host = URLMatcher.site($0.address)?.host ?? $0.address
            return "\(host) of \(preview.names[$0.number].map { "“\($0)”" } ?? "row \($0.number)")"
        }
    }

    private func reason(_ conflict: ImportPreview.Match) -> String {
        if conflict.differences.contains(.title) { return "an update keeps the saved title" }
        return "the file has more for this login"
    }
}

/// Said before and after an import from 1Password, whose file does not show which logins had a passkey.
private struct PasskeyNotice: View {
    static let text = "Passkeys are not in this file. On each site where you use one, create a new passkey elsewhere or set a password before you leave 1Password."

    var body: some View {
        Label {
            Text(Self.text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "person.badge.key")
                .foregroundStyle(.orange)
        }
    }
}

/// What was imported, and what to do with the file.
struct ImportReportForm: View {
    let report: LoginImporter.Report
    let fileName: String
    let fileState: LoginImporter.FileState
    let onDelete: () -> Void

    var body: some View {
        Form {
            if report.isFromOnePassword {
                Section {
                    PasskeyNotice()
                }
            }
            Section {
                LabeledContent("Added", value: report.added, format: .number)
                if report.completed > 0 {
                    LabeledContent("Completed", value: report.completed, format: .number)
                }
                LabeledContent("Updated", value: report.updated, format: .number)
                LabeledContent("Already saved, skipped", value: report.alreadySaved, format: .number)
                if !report.skipped.isEmpty {
                    LabeledContent("Conflicts you skipped", value: report.skipped.count, format: .number)
                }
                if !report.unreadable.isEmpty {
                    LabeledContent("Not readable", value: report.unreadable.count, format: .number)
                }
                if report.trashed > 0 {
                    LabeledContent("In the trash, left out", value: report.trashed, format: .number)
                }
                if report.attachments > 0 {
                    LabeledContent("Attached files, not imported", value: report.attachments, format: .number)
                }
            }
            Section {
                file
            } footer: {
                Group {
                    if case .kept = fileState, !notImported.isEmpty {
                        Label("Not in your vault: \(notImported.formatted(.list(type: .and))). Delete the file only once you no longer need them.",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(VKTextColor.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .vkFooter()
            }
        }
        .formStyle(.grouped)
        .onChange(of: fileText) { announce(fileText) }
    }

    private var notImported: [String] {
        let missing = (report.skipped + report.unreadable).sorted()
        return (missing.isEmpty ? [] : [named(missing, report.names)])
            + (report.leftOut.isEmpty ? [] : ["what is in \(columns(report.leftOut))"])
            + (report.attachments == 0 ? [] : ["the attached files"])
            + (report.trashed == 0 ? [] : ["what is in the trash"])
    }

    private var fileText: String {
        switch fileState {
        case .kept:
            "“\(fileName)” still holds your passwords in plain text. Anyone who can open it can read them."
        case .deleted:
            "“\(fileName)” was deleted. Other copies, for example in Time Machine or a synced folder, stay."
        case .gone:
            "“\(fileName)” is no longer where it was. If you moved it, it still holds your passwords in plain text."
        case .changed:
            "“\(fileName)” has changed since it was read, so it was not deleted. It holds passwords in plain text."
        case .notDeleted(let error):
            "“\(fileName)” could not be deleted and still holds your passwords in plain text. \(ErrorText.message(for: error))"
        }
    }

    @ViewBuilder
    private var file: some View {
        switch fileState {
        case .kept:
            message(systemImage: "doc.text")
            Button("Delete File", role: .destructive, action: onDelete)
                .buttonStyle(.vkSecondary)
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

/// "row 3", "rows 3, 5–9 and 12". Every number is named: the file may be deleted on the strength of this list.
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
