#if os(macOS)
import SwiftUI
import VaultCore
import VaultPlatform

/// The sheet of one CSV import: for a file of no known source the columns to assign, then the preview, then the report
/// with the offer to delete the file. Preview and report show titles, usernames and websites of the file, and never
/// another value.
struct CSVImportView: View {
    let importer: CSVImporter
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
        case .preview(let preview): "Import from \(preview.source?.name ?? importer.fileName)"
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
                             onDelete: importer.deleteFile)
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
            if preview.source == nil {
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
                    + preview.conflicts.count(where: { importer.choices[$0.number] != .skip })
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
            Section {
                LabeledContent("To add", value: preview.added.count, format: .number)
                LabeledContent("Already saved, skipped", value: preview.alreadySaved.count, format: .number)
                LabeledContent("In conflict", value: preview.conflicts.count, format: .number)
                LabeledContent("Not readable", value: preview.unreadable.count, format: .number)
                if !preview.unreadable.isEmpty {
                    note("Not imported, because they have more or fewer cells than there are columns: \(rows(preview.unreadable)).")
                }
                if !preview.empty.isEmpty {
                    note("Nothing to import, because their values are only in columns you left out: \(rows(preview.empty)).")
                }
                if !preview.unusableCodes.isEmpty {
                    note("Not a usable one-time code, so kept as a secret custom field: \(rows(preview.unusableCodes)).")
                }
                if !preview.keptColumns.isEmpty {
                    note("Kept as secret custom fields: \(columns(preview.keptColumns)).")
                }
                if !preview.leftOut.isEmpty {
                    note("Left out, not imported: \(columns(preview.leftOut)).")
                }
            }
            if !preview.conflicts.isEmpty {
                Section("In conflict with a saved login") {
                    // A row, not a footer: a list cuts a footer off after one line.
                    Text("Add as new keeps both. Update changes the saved login and keeps its old password in its history.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Picker("All conflicts", selection: forAll) {
                        if forAll.wrappedValue == nil { Text("Mixed").tag(ConflictChoice?.none) }
                        ForEach(ConflictChoice.allCases, id: \.self) { Text($0.title).tag(ConflictChoice?.some($0)) }
                    }
                    ForEach(preview.conflicts) { conflict in
                        row(conflict)
                    }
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

    /// Nil while the conflicts have different choices.
    private var forAll: Binding<ConflictChoice?> {
        Binding(get: {
            let all = Set(preview.conflicts.map { choices[$0.number] ?? .add })
            return all.count == 1 ? all.first : nil
        }, set: { choice in
            guard let choice else { return }
            choices = Dictionary(uniqueKeysWithValues: preview.conflicts.map {
                ($0.number, $0.allowed(choice))
            })
        })
    }

    private func row(_ conflict: ImportPreview.Conflict) -> some View {
        let title = conflict.existing.displayTitle
        let host = conflict.draft.urls.lazy.compactMap { URLMatcher.site($0)?.host }.first
        let account = [conflict.draft.username, host ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        let differs = conflict.differences.map(\.title).formatted(.list(type: .and))
        return LabeledContent {
            Picker("For \(title), row \(conflict.number)", selection: Binding(
                get: { choices[conflict.number] ?? .add }, set: { choices[conflict.number] = $0 })) {
                ForEach(conflict.choices, id: \.self) {
                    Text($0.title).tag($0)
                }
            }
            .labelsHidden()
            .fixedSize()
        } label: {
            VStack(alignment: .leading, spacing: VKSpace.hair) {
                Text(title)
                Text(account.isEmpty ? "Row \(conflict.number)" : "\(account) · row \(conflict.number)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(conflict.canUpdate ? "Different \(differs)" : "Different \(differs) · can only be added: \(reason(conflict))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if conflict.canUpdate, conflict.setsCodeAside {
                    Text("Update keeps the saved code and adds the file’s as a secret field")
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
    private func reason(_ conflict: ImportPreview.Conflict) -> String {
        if conflict.differences.contains(.title) { return "an update keeps the saved title" }
        return "the file has more for this login"
    }
}

/// What was imported, and what to do with the file.
struct ImportReportForm: View {
    let report: CSVImporter.Report
    let fileName: String
    let fileState: CSVImporter.FileState
    let onDelete: () -> Void

    var body: some View {
        Form {
            Section {
                LabeledContent("Added", value: report.added, format: .number)
                LabeledContent("Updated", value: report.updated, format: .number)
                LabeledContent("Already saved, skipped", value: report.alreadySaved, format: .number)
                if !report.skipped.isEmpty {
                    LabeledContent("Conflicts you skipped", value: report.skipped.count, format: .number)
                }
                if !report.unreadable.isEmpty {
                    LabeledContent("Not readable", value: report.unreadable.count, format: .number)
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
        return (missing.isEmpty ? [] : [rows(missing)])
            + (report.leftOut.isEmpty ? [] : ["what is in \(columns(report.leftOut))"])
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

/// "the column “pin”", "the columns “pin” and “junk”".
private func columns(_ names: [String]) -> String {
    (names.count == 1 ? "the column " : "the columns ") + names.map { "“\($0)”" }.formatted(.list(type: .and))
}

private extension ConflictChoice {
    var title: String {
        switch self {
        case .add: "Add as new"
        case .update: "Update"
        case .skip: "Skip"
        }
    }
}
#endif
