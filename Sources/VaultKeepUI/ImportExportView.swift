import SwiftUI
import UniformTypeIdentifiers
import VaultCore
import VaultPlatform

// MARK: - In-Memory Export Document

private extension UTType {
    static let vaultKeepBackup = UTType(filenameExtension: "vaultkeep", conformingTo: .data) ?? .data
}

/// Holds serialized vault or CSV bytes strictly in memory for SwiftUI `.fileExporter` (never writes plaintext to `/tmp`).
private struct VaultExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }

    var data: Data

    init(data: Data = Data()) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

// MARK: - CSV Import Sheet

/// Lets the user choose a standard CSV file, inspects recognized columns, and routes every parsed login
/// through `DraftCard` duplicate-check review before anything is saved.
public struct CSVImportSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.vkAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showingImporter = false
    @State private var fileName: String?
    @State private var result: CSVCodec.ImportResult?
    @State private var items: [DraftItem] = []
    @State private var isLoading = false
    @State private var errorMessage: String?

    public init(model: AppModel) {
        self.model = model
    }

    private var savedCount: Int {
        items.reduce(into: 0) { count, item in
            switch item.outcome {
            case .saved, .updated:
                count += 1
            case .discarded, nil:
                break
            }
        }
    }

    private var pendingCount: Int {
        items.filter { $0.outcome == nil }.count
    }

    public var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    VStack(spacing: VKSpace.sm) {
                        ProgressView()
                        Text("Reading CSV file…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let result {
                    reviewList(result)
                } else {
                    pickerPrompt
                }
            }
            .navigationTitle("Import CSV")
            .toolbar {
                if result != nil {
                    ToolbarItem(placement: .automatic) {
                        Button("Choose Another File…") {
                            showingImporter = true
                        }
                        .disabled(isLoading)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        clearState()
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: VKLayout.editorMinWidth,
               idealWidth: VKLayout.editorIdealWidth,
               minHeight: VKLayout.editorMinHeight,
               idealHeight: VKLayout.editorIdealHeight)
        #endif
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.commaSeparatedText]) { outcome in
            handleFileSelection(outcome)
        }
        .onChange(of: model.session.vault == nil) { _, locked in
            if locked {
                clearState()
                dismiss()
            }
        }
        .onDisappear {
            clearState()
        }
        .errorAlert($errorMessage)
        .privacyCover()
    }

    private var pickerPrompt: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: VKSpace.md) {
                VStack(alignment: .leading, spacing: VKSpace.md) {
                    HStack(spacing: VKSpace.sm) {
                        Image(systemName: "tablecells.badge.ellipsis")
                            .font(.title2)
                            .foregroundStyle(accent.accentTextColor)
                            .frame(width: VKSpace.xxl + VKSpace.xs, height: VKSpace.xxl + VKSpace.xs)
                            .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.row))
                        VStack(alignment: .leading, spacing: VKSpace.xxs) {
                            Text("Import Logins from CSV")
                                .font(.headline)
                            Text("Read standard UTF-8 CSV files locally on this device. Every row is checked against existing logins before saving.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: VKSpace.xs) {
                        VKSectionHeader(title: "Supported Column Names", systemImage: "list.bullet.rectangle")
                        Text("Header columns are matched automatically, including title, url, username, password, totp, notes, and tags.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        showingImporter = true
                    } label: {
                        Label("Choose CSV File…", systemImage: "doc.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .vkCard()
            }
            .padding(VKSpace.lg)
            .frame(maxWidth: VKLayout.detailMaxWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func reviewList(_ result: CSVCodec.ImportResult) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: VKSpace.sm) {
                summaryCard(result)

                if items.isEmpty {
                    ContentUnavailableView(
                        "No logins found",
                        systemImage: "doc.text",
                        description: Text("The header row was recognized, but no rows contained login details.")
                    )
                    .padding(.vertical, VKSpace.xl)
                } else {
                    ForEach(items) { item in
                        DraftCard(model: model, item: item)
                    }
                }
            }
            .padding(VKSpace.lg)
            .frame(maxWidth: VKLayout.detailMaxWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func summaryCard(_ result: CSVCodec.ImportResult) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            HStack(alignment: .firstTextBaseline, spacing: VKSpace.xs) {
                Text(items.count == 1 ? "Found 1 login" : "Found \(items.count) logins")
                    .font(.headline)
                if let fileName {
                    Text("in \(fileName)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if savedCount > 0 {
                    Text("\(savedCount) saved · \(pendingCount) remaining")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Label("Recognized columns: \(result.recognizedColumns.joined(separator: ", "))",
                      systemImage: "checkmark.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                if result.skippedEmptyRows > 0 {
                    Label(
                        result.skippedEmptyRows == 1
                            ? "1 empty row was skipped."
                            : "\(result.skippedEmptyRows) empty rows were skipped.",
                        systemImage: "info.circle"
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
            }

            SaveAllNewButton(model: model, items: items)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .vkCard()
    }

    private func handleFileSelection(_ outcome: Result<URL, any Error>) {
        switch outcome {
        case .failure(let error):
            if (error as? CocoaError)?.code != .userCancelled {
                errorMessage = ErrorText.message(for: error)
            }
        case .success(let url):
            guard let capturedVault = model.session.vault else {
                clearState()
                dismiss()
                return
            }
            model.session.noteActivity()
            withAnimation(VKMotion.ui(reduceMotion: reduceMotion)) {
                isLoading = true
            }
            let selectedName = url.lastPathComponent
            Task {
                do {
                    let parsed = try await Task.detached(priority: .userInitiated) {
                        let accessed = url.startAccessingSecurityScopedResource()
                        defer {
                            if accessed { url.stopAccessingSecurityScopedResource() }
                        }
                        if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
                           let fileSize = values.fileSize,
                           fileSize > CSVCodec.maxImportBytes {
                            throw CSVError.fileTooLarge
                        }
                        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
                        return try CSVCodec.parse(data)
                    }.value

                    guard isLoading, let current = model.session.vault, current === capturedVault else {
                        clearState()
                        if model.session.vault == nil { dismiss() }
                        return
                    }

                    withAnimation(VKMotion.ui(reduceMotion: reduceMotion)) {
                        fileName = selectedName
                        result = parsed
                        items = parsed.drafts.map(DraftItem.init)
                        isLoading = false
                    }
                } catch {
                    guard isLoading else { return }
                    withAnimation(VKMotion.ui(reduceMotion: reduceMotion)) {
                        isLoading = false
                    }
                    errorMessage = ErrorText.message(for: error)
                }
            }
        }
    }

    private func clearState() {
        items.removeAll()
        result = nil
        fileName = nil
        isLoading = false
        showingImporter = false
    }
}

// MARK: - Vault Export Sheet

/// Exports the vault either as an encrypted `.vaultkeep` backup (default) or an opt-in plaintext `.csv`
/// after re-verifying the master password off the main actor.
public struct VaultExportSheet: View {
    private enum ExportFormat: String, CaseIterable, Identifiable {
        case encryptedBackup
        case unencryptedCSV

        var id: String { rawValue }

        var title: String {
            switch self {
            case .encryptedBackup: "Encrypted Backup (.vaultkeep)"
            case .unencryptedCSV: "Unencrypted CSV (.csv)"
            }
        }
    }

    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.vkAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var format: ExportFormat = .encryptedBackup
    @State private var masterPassword = ""
    @State private var isVerifying = false
    @State private var exportDocument: VaultExportDocument?
    @State private var exportContentType: UTType = .vaultKeepBackup
    @State private var exportFilename = ""
    @State private var showingExporter = false
    @State private var exportSuccessMessage: String?
    @State private var errorMessage: String?

    public init(model: AppModel) {
        self.model = model
    }

    private var credentialCount: Int {
        model.credentials.count
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: VKSpace.md) {
                    formatSection

                    switch format {
                    case .encryptedBackup:
                        encryptedBackupCard
                    case .unencryptedCSV:
                        unencryptedCSVSection
                    }

                    if let exportSuccessMessage {
                        Label(exportSuccessMessage, systemImage: "checkmark.circle.fill")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(VKSpace.sm)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(VKSurface.successFill, in: RoundedRectangle(cornerRadius: VKRadius.row))
                    }
                }
                .padding(VKSpace.lg)
                .frame(maxWidth: VKLayout.settingsWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Export Vault")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        clearSensitiveState()
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: VKLayout.settingsWidth,
               idealWidth: VKLayout.settingsWidth,
               minHeight: VKLayout.menuBarScrollHeight + VKSpace.xxl * 2)
        #endif
        .fileExporter(
            isPresented: $showingExporter,
            document: exportDocument,
            contentTypes: [exportContentType],
            defaultFilename: exportFilename,
            onCompletion: { outcome in
                clearSensitiveState()
                switch outcome {
                case .success(let url):
                    withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                        exportSuccessMessage = "Saved to “\(url.lastPathComponent)”."
                    }
                case .failure(let error):
                    if (error as? CocoaError)?.code != .userCancelled {
                        errorMessage = ErrorText.message(for: error)
                    }
                }
            },
            onCancellation: {
                clearSensitiveState()
            }
        )
        .onChange(of: format) {
            clearSensitiveState()
            exportSuccessMessage = nil
        }
        .onChange(of: model.session.vault == nil) { _, locked in
            if locked {
                clearSensitiveState()
                dismiss()
            }
        }
        .onDisappear {
            clearSensitiveState()
        }
        .errorAlert($errorMessage)
        .privacyCover()
    }

    private var formatSection: some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            VKSectionHeader(title: "Export Format", systemImage: "square.and.arrow.up")
            Picker("Export Format", selection: $format) {
                ForEach(ExportFormat.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    private var encryptedBackupCard: some View {
        VStack(alignment: .leading, spacing: VKSpace.md) {
            HStack(spacing: VKSpace.sm) {
                Image(systemName: "lock.shield.fill")
                    .font(.title2)
                    .foregroundStyle(accent.accentTextColor)
                    .frame(width: VKSpace.xxl + VKSpace.xs, height: VKSpace.xxl + VKSpace.xs)
                    .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.row))
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text("Encrypted VaultKeep Backup")
                        .font(.headline)
                    Text("Recommended. Exports all \(credentialCount == 1 ? "1 login" : "\(credentialCount) logins") encrypted with your current master password.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                startEncryptedExport()
            } label: {
                Label("Export Encrypted Backup…", systemImage: "lock.doc")
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .vkCard()
    }

    private var unencryptedCSVSection: some View {
        VStack(alignment: .leading, spacing: VKSpace.md) {
            VStack(alignment: .leading, spacing: VKSpace.xs) {
                Label("Unencrypted Plaintext Warning", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                Text("A CSV file stores all \(credentialCount == 1 ? "1 login" : "\(credentialCount) logins"), including passwords and one-time code secrets, in readable text with no encryption. Delete the file after transferring it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(VKSpace.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.row))
            .overlay {
                RoundedRectangle(cornerRadius: VKRadius.row)
                    .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
            }

            VStack(alignment: .leading, spacing: VKSpace.sm) {
                VKSectionHeader(title: "Re-enter Master Password", systemImage: "key.fill")
                RevealableField(title: "Master password", text: $masterPassword)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: masterPassword) { model.session.noteActivity() }
                    .onSubmit(startCSVExport)

                Button(action: startCSVExport) {
                    if isVerifying {
                        HStack(spacing: VKSpace.xs) {
                            ProgressView().controlSize(.small)
                            Text("Verifying…")
                        }
                    } else {
                        Label("Verify & Export CSV…", systemImage: "doc.plaintext")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(masterPassword.isEmpty || isVerifying)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .vkCard()
        }
    }

    private func startEncryptedExport() {
        guard let vault = model.session.vault else {
            clearSensitiveState()
            dismiss()
            return
        }
        model.session.noteActivity()
        exportSuccessMessage = nil
        reportingErrors(to: $errorMessage) {
            let serialized = try vault.serialized()
            exportDocument = VaultExportDocument(data: serialized)
            exportContentType = .vaultKeepBackup
            exportFilename = Self.defaultFilename(prefix: "VaultKeep-Backup", extension: "vaultkeep")
            showingExporter = true
        }
    }

    private func startCSVExport() {
        guard let capturedVault = model.session.vault else {
            clearSensitiveState()
            dismiss()
            return
        }
        guard !masterPassword.isEmpty, !isVerifying else { return }

        model.session.noteActivity()
        exportSuccessMessage = nil
        let passwordAttempt = masterPassword
        masterPassword = ""
        let wrappedKey = capturedVault.passwordKey.value
        isVerifying = true

        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    _ = try wrappedKey.unwrap(password: passwordAttempt)
                }.value

                guard isVerifying,
                      format == .unencryptedCSV,
                      let current = model.session.vault,
                      current === capturedVault else {
                    clearSensitiveState()
                    if model.session.vault == nil { dismiss() }
                    return
                }

                let csvBytes = CSVCodec.export(current.credentials)
                exportDocument = VaultExportDocument(data: csvBytes)
                exportContentType = .commaSeparatedText
                exportFilename = Self.defaultFilename(prefix: "VaultKeep-Export", extension: "csv")
                isVerifying = false
                showingExporter = true
            } catch {
                guard isVerifying, format == .unencryptedCSV else { return }
                isVerifying = false
                errorMessage = ErrorText.message(for: error)
            }
        }
    }

    private func clearSensitiveState() {
        masterPassword = ""
        exportDocument = nil
        showingExporter = false
        isVerifying = false
    }

    private static func defaultFilename(prefix: String, extension ext: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return "\(prefix)-\(formatter.string(from: Date())).\(ext)"
    }
}
