import Darwin
import SwiftUI
import UniformTypeIdentifiers
import VaultCore
import VaultPlatform

// MARK: - FileDocument & Safe I/O Helpers

struct KeyFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }

    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else {
            throw KeyFileError.unreadableFile
        }
        self.data = contents
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

enum KeyFilePickerHelper {
    static func loadSelectedKeyFile(from url: URL) throws -> (secret: KeyFileSecret, displayName: String) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let secret = try KeyFileSecret.load(from: url)
        return (secret, url.lastPathComponent)
    }

    static func hardenExportedKeyFile(at url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        _ = chmod(url.path(percentEncoded: false), 0o600)
    }
}

// MARK: - Reusable Key-File UI Components

struct KeyFileSelectionRow: View {
    let fileName: String
    let fingerprint: String
    var onClear: (() -> Void)?

    var body: some View {
        HStack(spacing: VKSpace.sm) {
            Image(systemName: "key.horizontal.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text(fileName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("SHA-256: \(fingerprint)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: VKSpace.xs)

            if let onClear {
                Button("Remove key file", systemImage: "xmark.circle.fill", action: onClear)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                    .contentShape(Rectangle())
                    .vkHoverFill(cornerRadius: VKRadius.xs)
                    .help("Remove selected key file")
            }
        }
        .padding(.horizontal, VKSpace.sm)
        .padding(.vertical, VKSpace.xs)
        .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
        .overlay {
            RoundedRectangle(cornerRadius: VKRadius.sm)
                .strokeBorder(VKSurface.hairline, lineWidth: 1)
        }
    }
}

struct KeyFileWarningBanner: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: VKSpace.xs) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.primary)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(VKSpace.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.sm))
        .overlay {
            RoundedRectangle(cornerRadius: VKRadius.sm)
                .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
        }
    }
}

// MARK: - Settings Sheet

struct KeyFileSettingsSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    private enum ManageAction: String, CaseIterable, Identifiable {
        case rotate = "Rotate Key File"
        case remove = "Remove Key File"
        var id: String { rawValue }
    }

    private enum ImportTarget {
        case current
        case replacement
    }

    @State private var manageAction: ManageAction = .rotate
    @State private var currentPassword = ""
    @State private var currentKeyFile: KeyFileSecret?
    @State private var currentKeyFileName: String?

    @State private var newKeyFile: KeyFileSecret?
    @State private var newKeyFileName: String?

    @State private var importTarget: ImportTarget = .replacement
    @State private var isImporting = false
    @State private var isExporting = false
    @State private var pendingExportDocument: KeyFileDocument?
    @State private var pendingGeneratedSecret: KeyFileSecret?

    @State private var isWorking = false
    @State private var errorMessage: String?

    private var requiresKeyFile: Bool { model.session.requiresKeyFile }
    private var needsNewKeyFile: Bool { !requiresKeyFile || manageAction == .rotate }

    private var canSubmit: Bool {
        guard !isWorking, model.session.vault != nil, !currentPassword.isEmpty else { return false }
        if requiresKeyFile && currentKeyFile == nil { return false }
        if needsNewKeyFile && newKeyFile == nil { return false }
        return true
    }

    private var submitTitle: String {
        if !requiresKeyFile { return "Enable Key File" }
        return manageAction == .rotate ? "Rotate Key File" : "Remove Key File"
    }

    var body: some View {
        NavigationStack {
            Form {
                if requiresKeyFile {
                    Section {
                        Picker("Action", selection: $manageAction) {
                            ForEach(ManageAction.allCases) { action in
                                Text(action.rawValue).tag(action)
                            }
                        }
                        .pickerStyle(.segmented)
                        .disabled(isWorking)
                    } header: {
                        VKSectionHeader(title: "Key File Protection", systemImage: "key.horizontal")
                    }
                }

                Section {
                    SecureField("Current master password", text: $currentPassword)
                        .textContentType(.password)
                        .disabled(isWorking)

                    if requiresKeyFile {
                        if let currentKeyFile, let currentKeyFileName {
                            KeyFileSelectionRow(
                                fileName: currentKeyFileName,
                                fingerprint: currentKeyFile.shortFingerprint
                            ) {
                                self.currentKeyFile = nil
                                self.currentKeyFileName = nil
                            }
                        } else {
                            Button {
                                importTarget = .current
                                isImporting = true
                            } label: {
                                Label("Choose Current Key File…", systemImage: "doc")
                            }
                            .disabled(isWorking)
                        }
                    }
                } header: {
                    VKSectionHeader(title: "Verify Current Credentials", systemImage: "checkmark.shield")
                }

                if needsNewKeyFile {
                    Section {
                        if let newKeyFile, let newKeyFileName {
                            KeyFileSelectionRow(
                                fileName: newKeyFileName,
                                fingerprint: newKeyFile.shortFingerprint
                            ) {
                                self.newKeyFile = nil
                                self.newKeyFileName = nil
                            }
                        } else {
                            HStack(spacing: VKSpace.xs) {
                                Button {
                                    beginGenerateAndExport()
                                } label: {
                                    Label("Generate & Save Key File…", systemImage: "plus.circle")
                                }
                                .disabled(isWorking)

                                Button {
                                    importTarget = .replacement
                                    isImporting = true
                                } label: {
                                    Label("Choose Existing File…", systemImage: "doc")
                                }
                                .disabled(isWorking)
                            }
                        }

                        KeyFileWarningBanner(
                            text: "Keep a separate offline backup of this key file. Without both your master password and key file, the vault cannot be opened. Key files stay local and never sync between devices."
                        )
                    } header: {
                        VKSectionHeader(
                            title: requiresKeyFile ? "New Key File" : "Key File",
                            systemImage: "key.fill"
                        )
                    } footer: {
                        Text("You can generate a 256-bit VaultKeep key file (.vkkey) or select any local file between 32 bytes and 1 MB.")
                    }
                } else {
                    Section {
                        Text("Removing the key file returns this vault to master-password-only unlocking. You can enable a key file again at any time.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(requiresKeyFile ? "Manage Key File" : "Set Up Key File")
            #if os(macOS)
            .frame(minWidth: VKLayout.settingsWidth, idealWidth: VKLayout.settingsWidth, minHeight: VKLayout.onboardingCardWidth)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        clearSecrets()
                        dismiss()
                    }
                    .disabled(isWorking)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        submit()
                    } label: {
                        HStack(spacing: VKSpace.xs) {
                            if isWorking { ProgressView().controlSize(.small) }
                            Text(isWorking ? "Updating…" : submitTitle)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSubmit)
                }
            }
        }
        .privacyCover()
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: [.data, .item],
            allowsMultipleSelection: false
        ) { result in
            handleImport(result)
        }
        .fileExporter(
            isPresented: $isExporting,
            document: pendingExportDocument,
            contentType: .data,
            defaultFilename: "VaultKeep.\(KeyFileSecret.fileExtension)"
        ) { result in
            handleExport(result)
        }
        .onChange(of: manageAction) { _, action in
            if action == .remove {
                newKeyFile = nil
                newKeyFileName = nil
            }
        }
        .onChange(of: model.session.vault == nil) { _, isLocked in
            if isLocked {
                clearSecrets()
                dismiss()
            }
        }
        .onDisappear {
            clearSecrets()
        }
        .errorAlert($errorMessage)
    }

    private func beginGenerateAndExport() {
        let generated = KeyFileSecret.generateStructuredKeyFile()
        pendingGeneratedSecret = generated.secret
        pendingExportDocument = KeyFileDocument(data: generated.fileData)
        isExporting = true
    }

    private func handleImport(_ result: Result<[URL], any Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                let loaded = try KeyFilePickerHelper.loadSelectedKeyFile(from: url)
                switch importTarget {
                case .current:
                    currentKeyFile = loaded.secret
                    currentKeyFileName = loaded.displayName
                case .replacement:
                    newKeyFile = loaded.secret
                    newKeyFileName = loaded.displayName
                }
            } catch {
                errorMessage = ErrorText.message(for: error)
            }
        case .failure(let error):
            errorMessage = ErrorText.message(for: error)
        }
    }

    private func handleExport(_ result: Result<URL, any Error>) {
        let generatedSecret = pendingGeneratedSecret
        pendingExportDocument = nil
        pendingGeneratedSecret = nil
        switch result {
        case .success(let url):
            KeyFilePickerHelper.hardenExportedKeyFile(at: url)
            guard let generatedSecret else { return }
            newKeyFile = generatedSecret
            newKeyFileName = url.lastPathComponent
        case .failure(let error):
            if (error as? CocoaError)?.code != .userCancelled {
                errorMessage = ErrorText.message(for: error)
            }
        }
    }

    private func submit() {
        guard canSubmit else { return }
        isWorking = true
        let pwd = currentPassword
        let oldKF = requiresKeyFile ? currentKeyFile : nil
        let targetKF = needsNewKeyFile ? newKeyFile : nil
        Task {
            defer { isWorking = false }
            do {
                try await model.session.updateKeyFile(
                    currentPassword: pwd,
                    currentKeyFile: oldKF,
                    newPassword: nil,
                    newKeyFile: targetKF
                )
                clearSecrets()
                dismiss()
            } catch {
                errorMessage = ErrorText.message(for: error)
            }
        }
    }

    private func clearSecrets() {
        currentPassword = ""
        currentKeyFile = nil
        currentKeyFileName = nil
        newKeyFile = nil
        newKeyFileName = nil
        pendingExportDocument = nil
        pendingGeneratedSecret = nil
    }
}
