#if os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VaultPlatform

/// The sheet of one CSV export: what the file is, before it is written, and where it went.
struct CSVExportView: View {
    let exporter: CSVExporter

    var body: some View {
        NavigationStack {
            CSVExportForm(phase: exporter.phase)
                .navigationTitle(CSVExportForm.title(exporter.phase))
                .toolbar { toolbar }
        }
        .frame(width: VKLayout.passwordSheetWidth)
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
                Button("Export…") { Task { await exporter.export() } }
                    .disabled(isExporting)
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
                Button("Try Again", action: exporter.start)
            }
        }
    }

    private var isExporting: Bool {
        if case .exporting = exporter.phase { true } else { false }
    }

    /// The system's save panel, on the sheet.
    static func chooseDestination() async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "VaultKeep Export.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        return await withTaskCancellationHandler {
            let response = if let window = NSApp.keyWindow {
                await panel.beginSheetModal(for: window)
            } else {
                await panel.begin()
            }
            return response == .OK ? panel.url : nil
        } onCancel: {
            Task { @MainActor in panel.cancel(nil) }
        }
    }
}

/// What the sheet says, apart from the model, so that it only shows what it is given.
struct CSVExportForm: View {
    let phase: CSVExporter.Phase

    static func title(_ phase: CSVExporter.Phase) -> String {
        switch phase {
        case .idle, .warning, .exporting: "Export as CSV"
        case .saved: "Export Finished"
        case .failed: "Export Failed"
        }
    }

    var body: some View {
        Form {
            switch phase {
            case .idle, .warning, .exporting:
                Section {
                    line("The file is plain text. Anyone who can open it can read every password.",
                         systemImage: "exclamationmark.triangle.fill", tint: .orange)
                    line("Password history and the list of generated passwords are not in it.",
                         systemImage: "clock.arrow.circlepath")
                    line("Do not open it in a spreadsheet, which can change values or run them as formulas.",
                         systemImage: "tablecells")
                }
            case .saved(let url):
                Section {
                    line("The file holds your passwords in plain text. Delete it once you have used it.",
                         systemImage: "exclamationmark.triangle.fill", tint: .orange)
                    LabeledContent("Saved to") {
                        Text(url.path(percentEncoded: false))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .buttonStyle(.vkSecondary)
                }
                .onAppear { announce("Export finished. Saved \(url.lastPathComponent). Delete it once you have used it.") }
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
