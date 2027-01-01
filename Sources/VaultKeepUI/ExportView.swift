#if os(macOS)
import AppKit
import SwiftUI
import VaultCore
import VaultPlatform

/// The sheet of one export: what the file is, before it is written, and where it went.
struct ExportView: View {
    let exporter: ItemExporter
    @State private var password = ""
    @State private var confirmation = ""

    var body: some View {
        NavigationStack {
            ExportForm(format: exporter.format, phase: exporter.phase, password: $password, confirmation: $confirmation,
                       onExport: export)
                .navigationTitle(ExportForm.title(exporter.phase, exporter.format))
                .toolbar { toolbar }
        }
        .frame(width: VKLayout.passwordSheetWidth)
        .onChange(of: [password, confirmation]) { exporter.noteActivity() }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        switch exporter.phase {
        case .idle, .warning, .exporting:
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", role: .cancel) { exporter.close() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Export…", action: export)
                    .disabled(!canExport)
            }
        case .saved:
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { exporter.close() }
            }
        case .failed:
            ToolbarItem(placement: .cancellationAction) {
                Button("Close", role: .cancel) { exporter.close() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Try Again") { exporter.start(exporter.format) }
            }
        }
    }

    private var canExport: Bool {
        guard case .warning = exporter.phase else { return false }
        return exporter.format == .csv || ExportForm.accepts(password, confirmation)
    }

    private func export() {
        guard canExport else { return }
        Task { await exporter.export(password: password) }
    }
}

/// What the sheet says, apart from the model, so that it only shows what it is given.
struct ExportForm: View {
    let format: ItemExporter.Format
    let phase: ItemExporter.Phase
    @Binding var password: String
    @Binding var confirmation: String
    let onExport: () -> Void
    @FocusState private var passwordFocused: Bool

    static func accepts(_ password: String, _ confirmation: String) -> Bool {
        password.count >= CreateVaultView.minimumLength && password == confirmation
    }

    static func title(_ phase: ItemExporter.Phase, _ format: ItemExporter.Format) -> String {
        switch phase {
        case .idle, .warning, .exporting: format == .csv ? "Export as CSV" : "Export to KeePass"
        case .saved(_, nil): "Export Finished"
        case .saved: "Saved, but Cannot Be Imported"
        case .failed: "Export Failed"
        }
    }

    /// Completes "because it …".
    private static func reason(_ refusal: any Error) -> String {
        if case .some(.tooManyEntries) = refusal as? KeePassFileError { return "has more than \(LoginImport.rowLimit.formatted()) items" }
        if case .some(.tooManyParts) = refusal as? KeePassFileError { return "has a value or a name that is too long, or too many of them" }
        return switch refusal as? ImportError {
        case .tooLarge: "is larger than \(LoginImport.byteLimit / 1_048_576) MB"
        case .tooManyRows: "has more than \(LoginImport.rowLimit.formatted()) items"
        case .notText: "has a value with a NUL character, which is not text"
        case .noLogins: "has no items"
        case .badQuotes, .empty, .unknownColumns, .noHeader, nil: "cannot be read back"
        }
    }

    var body: some View {
        Form {
            switch phase {
            case .idle, .warning, .exporting:
                if format == .csv { csv } else { keePass }
            case .saved(let url, let refusal):
                let warning = refusal.map { "VaultKeep cannot import this file, because it \(Self.reason($0))." }
                Section {
                    if let warning {
                        line(warning, systemImage: "xmark.octagon.fill", tint: .red)
                    }
                    if format == .csv {
                        line("The file holds your passwords in plain text. Delete it once you have used it.",
                             systemImage: "exclamationmark.triangle.fill", tint: .orange)
                    } else {
                        line("The file is as safe as the password you gave it. VaultKeep does not keep that password.",
                             systemImage: "lock.fill")
                    }
                    LabeledContent("Saved to") {
                        Text(url.path(percentEncoded: false))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .buttonStyle(.vkSecondary)
                }
                .onAppear {
                    announce("Saved \(url.lastPathComponent). \(warning ?? "Export finished.")\(format == .csv ? " Delete it once you have used it." : "")")
                }
            case .failed(let error):
                let message = "No file was written. \(ErrorText.message(for: error))"
                Section {
                    line(message, systemImage: "exclamationmark.triangle.fill", tint: .orange)
                }
                .onAppear { announce(message) }
            }
        }
        .formStyle(.grouped)
    }

    private var isExporting: Bool { if case .exporting = phase { true } else { false } }

    private var problem: String? {
        if !password.isEmpty, password.count < CreateVaultView.minimumLength {
            "Use at least \(CreateVaultView.minimumLength) characters."
        } else if !confirmation.isEmpty, password != confirmation {
            "The passwords do not match."
        } else {
            nil
        }
    }

    private var csv: some View {
        Section {
            line("The file is plain text. Anyone who can open it can read every password, secure note and card number.",
                 systemImage: "exclamationmark.triangle.fill", tint: .orange)
            line("Password history, the list of generated passwords and what is in Recently Deleted are not in it.",
                 systemImage: "clock.arrow.circlepath")
            line("Do not open it in a spreadsheet, which can change values or run them as formulas.",
                 systemImage: "tablecells")
        }
    }

    @ViewBuilder
    private var keePass: some View {
        Section {
            // What is typed while the file is made would not be its password.
            Group {
                SecureField("Password for the file", text: $password)
                    .focused($passwordFocused)
                    .focusedOnAppear($passwordFocused)
                    // The field loses the keyboard while it is disabled.
                    .onChange(of: isExporting) { if !isExporting { passwordFocused = true } }
                SecureField("Confirm password", text: $confirmation)
            }
            .textContentType(.newPassword)
            .onSubmit(onExport)
            .disabled(isExporting)
            if !password.isEmpty { StrengthMeter(strength: PasswordStrength(password)) }
        } footer: {
            Group {
                if isExporting {
                    ProgressView("Exporting…")
                        .controlSize(.small)
                } else if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(VKTextColor.danger)
                }
            }
            .vkFooter()
        }
        Section {
            line("The file is encrypted. KeePass apps open it with this password, and nobody can open it without.",
                 systemImage: "lock.fill")
            line("Secure notes and cards become entries, and what is in the archive goes into a group named Archive.",
                 systemImage: "folder")
            line("What is in Recently Deleted and the list of generated passwords are not in it.",
                 systemImage: "trash")
        }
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
#endif
