import SwiftUI
import UniformTypeIdentifiers
import VaultCore
import VaultPlatform
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Staged Attachment (In-Memory Until Save)

/// Plaintext attachment held in RAM while editing a credential. Zeroized via `memset_s` on save,
/// cancel, view disappearance, or vault lock so canceled edits never leave orphan `.vkblob` files.
struct StagedAttachment: Identifiable, Equatable {
    let id: UUID
    let filename: String
    let mimeType: String
    var data: Data

    var byteCount: Int { data.count }

    mutating func zeroize() {
        AttachmentStore.zeroize(&data)
    }

    static func load(from url: URL) throws -> StagedAttachment {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        let bytes = try AttachmentStore.readPlaintextFile(at: url)
        let safeName = AttachmentStore.sanitizeFilename(url.lastPathComponent)
        let mime = AttachmentStore.inferMIMEType(for: safeName)
        return StagedAttachment(id: UUID(), filename: safeName, mimeType: mime, data: bytes)
    }
}

// MARK: - Zero-Temp-File Export Document

/// Exports decrypted attachment bytes directly to a user-selected destination without writing temp files.
struct AttachmentExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }

    private var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }

    mutating func zeroize() {
        AttachmentStore.zeroize(&data)
    }
}

// MARK: - Shared Helpers

enum AttachmentHelpers {
    static var maxFileSizeLabel: String {
        ByteCountFormatter.string(fromByteCount: Int64(AttachmentStore.maxAttachmentBytes), countStyle: .binary)
    }

    static func formatByteCount(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }

    static func symbolName(forMimeType mimeType: String) -> String {
        let lower = mimeType.lowercased()
        if lower.hasPrefix("image/") { return "photo" }
        if lower == "application/pdf" { return "doc.richtext" }
        if lower.hasPrefix("text/") || lower == "application/json" || lower == "application/xml" {
            return "doc.text"
        }
        if lower == "application/x-pem-file" || lower == "application/x-pkcs12" {
            return "key.horizontal"
        }
        if lower == "application/zip" { return "doc.zipper" }
        return "doc"
    }

    static func isPreviewable(_ ref: AttachmentRef) -> Bool {
        let lower = ref.mimeType.lowercased()
        return lower.hasPrefix("image/")
            || lower.hasPrefix("text/")
            || lower == "application/json"
            || lower == "application/xml"
            || lower == "application/x-pem-file"
    }

    @MainActor
    static func store(for session: VaultSession) -> AttachmentStore {
        AttachmentStore(vaultDirectory: session.store.directory)
    }

    @MainActor
    static func allLiveAttachmentIDs(in session: VaultSession) -> Set<UUID> {
        guard let vault = session.vault else { return [] }
        return Set(vault.credentials.flatMap { $0.attachments.value.map(\.id) })
    }

    /// Removes unreferenced `.vkblob` files once the vault is unlocked and persisted.
    @MainActor
    static func purgeOrphans(for session: VaultSession) {
        guard session.vault != nil else { return }
        let keep = allLiveAttachmentIDs(in: session)
        _ = try? store(for: session).purgeOrphans(keeping: keep)
    }

    static func zeroizeAll(_ staged: inout [StagedAttachment]) {
        for index in staged.indices {
            staged[index].zeroize()
        }
        staged.removeAll(keepingCapacity: false)
    }

    static var controlHitArea: CGFloat {
        #if os(iOS)
        return 44
        #else
        return VKLayout.macControlHitArea
        #endif
    }
}

// MARK: - Detail Card

struct AttachmentsDetailCard: View {
    let model: AppModel
    let credential: Credential

    @State private var exportDocument: AttachmentExportDocument?
    @State private var exportFilename = ""
    @State private var isExporting = false
    @State private var previewItem: AttachmentPreviewItem?
    @State private var errorMessage: String?

    private var isVaultLocked: Bool { model.session.vault == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Attachments", systemImage: "paperclip")

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(credential.attachments.value.enumerated()), id: \.element.id) { index, ref in
                    if index > 0 { Divider() }
                    attachmentRow(ref)
                }
            }
            .padding(.horizontal, VKSpace.md)
            .padding(.vertical, VKSpace.xxs)
            .vkCard(padding: 0)
        }
        .fileExporter(isPresented: $isExporting,
                      document: exportDocument,
                      contentType: .data,
                      defaultFilename: exportFilename) { result in
            clearExportState()
            if case .failure(let error) = result {
                errorMessage = ErrorText.message(for: error)
            }
        }
        .onChange(of: isExporting) { _, presenting in
            if !presenting {
                clearExportState()
            }
        }
        .sheet(item: $previewItem, onDismiss: { clearPreviewState() }) { item in
            AttachmentPreviewSheet(item: item) {
                clearPreviewState()
            }
            .privacyCover()
        }
        .onDisappear {
            clearExportState()
            clearPreviewState()
        }
        .onChange(of: isVaultLocked) { _, locked in
            if locked {
                clearExportState()
                clearPreviewState()
            }
        }
        .errorAlert($errorMessage)
    }

    private func attachmentRow(_ ref: AttachmentRef) -> some View {
        let safeName = AttachmentStore.sanitizeFilename(ref.filename)
        let hitArea = AttachmentHelpers.controlHitArea

        return HStack(alignment: .center, spacing: VKSpace.sm) {
            Image(systemName: AttachmentHelpers.symbolName(forMimeType: ref.mimeType))
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.xs))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text(safeName)
                    .font(.body)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(AttachmentHelpers.formatByteCount(ref.byteCount)) · \(ref.createdAt.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: VKSpace.xs)

            if AttachmentHelpers.isPreviewable(ref) {
                Button {
                    previewAttachment(ref)
                } label: {
                    Label("Preview \(safeName)", systemImage: "eye")
                        .labelStyle(.iconOnly)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: hitArea, height: hitArea)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .vkHoverFill(cornerRadius: VKRadius.xs)
                .help("Preview \(safeName)")
            }

            Button {
                exportAttachment(ref)
            } label: {
                Label("Export \(safeName)", systemImage: "square.and.arrow.up")
                    .labelStyle(.iconOnly)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: hitArea, height: hitArea)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .vkHoverFill(cornerRadius: VKRadius.xs)
            .help("Export \(safeName)")
        }
        .padding(.vertical, VKSpace.sm)
    }

    private func decryptAttachment(_ ref: AttachmentRef) throws -> Data {
        guard let vault = model.session.vault else { throw VaultSession.SessionError.locked }
        var keyData = vault.vaultKeyData
        defer { AttachmentStore.zeroize(&keyData) }
        let store = AttachmentHelpers.store(for: model.session)
        return try store.load(ref: ref, vaultKeyData: keyData, vaultID: vault.vaultID, credentialID: credential.id)
    }

    private func exportAttachment(_ ref: AttachmentRef) {
        reportingErrors(to: $errorMessage) {
            clearExportState()
            let plaintext = try decryptAttachment(ref)
            model.session.noteActivity()
            exportFilename = AttachmentStore.sanitizeFilename(ref.filename)
            exportDocument = AttachmentExportDocument(data: plaintext)
            isExporting = true
        }
    }

    private func previewAttachment(_ ref: AttachmentRef) {
        reportingErrors(to: $errorMessage) {
            clearPreviewState()
            let plaintext = try decryptAttachment(ref)
            model.session.noteActivity()
            previewItem = AttachmentPreviewItem(
                id: ref.id,
                filename: AttachmentStore.sanitizeFilename(ref.filename),
                mimeType: ref.mimeType,
                data: plaintext
            )
        }
    }

    private func clearExportState() {
        exportDocument?.zeroize()
        exportDocument = nil
        exportFilename = ""
        isExporting = false
    }

    private func clearPreviewState() {
        previewItem?.zeroize()
        previewItem = nil
    }
}

// MARK: - In-Memory Preview Sheet

private struct AttachmentPreviewItem: Identifiable {
    let id: UUID
    let filename: String
    let mimeType: String
    var data: Data

    mutating func zeroize() {
        AttachmentStore.zeroize(&data)
    }
}

private struct AttachmentPreviewSheet: View {
    let item: AttachmentPreviewItem
    let onClose: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            previewContent
                .padding(VKSpace.md)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(item.filename)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            onClose()
                            dismiss()
                        }
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: VKLayout.editorMinWidth, minHeight: VKLayout.settingsWidth)
        #endif
        .onDisappear { onClose() }
    }

    @ViewBuilder
    private var previewContent: some View {
        if item.mimeType.lowercased().hasPrefix("image/"), let image = decodedImage {
            ScrollView([.horizontal, .vertical]) {
                image
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
            }
            .vkCard()
        } else if let text = String(data: item.data, encoding: .utf8) {
            ScrollView {
                Text(text)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .vkCard()
        } else {
            ContentUnavailableView(
                "Preview unavailable",
                systemImage: AttachmentHelpers.symbolName(forMimeType: item.mimeType),
                description: Text("Use Export to save a decrypted copy of this file to a location you choose.")
            )
        }
    }

    private var decodedImage: Image? {
        #if os(macOS)
        NSImage(data: item.data).map(Image.init(nsImage:))
        #elseif canImport(UIKit)
        UIImage(data: item.data).map(Image.init(uiImage:))
        #else
        nil
        #endif
    }
}

// MARK: - Editor Section

struct AttachmentsEditorSection: View {
    @Binding var existingAttachments: [AttachmentRef]
    @Binding var stagedAttachments: [StagedAttachment]
    var onError: (String) -> Void
    var onActivity: () -> Void

    @State private var isImporting = false

    private var totalCount: Int { existingAttachments.count + stagedAttachments.count }
    private var canAddMore: Bool { totalCount < AttachmentStore.maxAttachmentsPerCredential }

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            ForEach(existingAttachments) { ref in
                let safeName = AttachmentStore.sanitizeFilename(ref.filename)
                HStack(spacing: VKSpace.xs) {
                    Image(systemName: AttachmentHelpers.symbolName(forMimeType: ref.mimeType))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Text(safeName)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(AttachmentHelpers.formatByteCount(ref.byteCount))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: VKSpace.xs)
                    Button(role: .destructive) {
                        existingAttachments.removeAll { $0.id == ref.id }
                        onActivity()
                    } label: {
                        Image(systemName: "minus.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove attachment \(safeName)")
                }
            }

            ForEach(stagedAttachments) { staged in
                HStack(spacing: VKSpace.xs) {
                    Image(systemName: AttachmentHelpers.symbolName(forMimeType: staged.mimeType))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        HStack(spacing: VKSpace.xs) {
                            Text(staged.filename)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("Pending")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, VKSpace.xs)
                                .padding(.vertical, VKSpace.xxs / 2)
                                .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.xs))
                                .overlay {
                                    RoundedRectangle(cornerRadius: VKRadius.xs)
                                        .strokeBorder(VKSurface.hairline, lineWidth: 0.75)
                                }
                        }
                        Text(AttachmentHelpers.formatByteCount(staged.byteCount))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: VKSpace.xs)
                    Button(role: .destructive) {
                        removeStaged(id: staged.id)
                    } label: {
                        Image(systemName: "minus.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove pending attachment \(staged.filename)")
                }
            }

            Button {
                isImporting = true
            } label: {
                Label("Attach file…", systemImage: "paperclip")
            }
            .buttonStyle(.borderless)
            .disabled(!canAddMore)

            Text("\(totalCount) of \(AttachmentStore.maxAttachmentsPerCredential) files · Max \(AttachmentHelpers.maxFileSizeLabel) each, encrypted locally.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .fileImporter(isPresented: $isImporting,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: true) { result in
            handleImport(result)
        }
    }

    private func removeStaged(id: UUID) {
        guard let idx = stagedAttachments.firstIndex(where: { $0.id == id }) else { return }
        stagedAttachments[idx].zeroize()
        stagedAttachments.remove(at: idx)
        onActivity()
    }

    private func handleImport(_ result: Result<[URL], any Error>) {
        switch result {
        case .failure(let error):
            onError(ErrorText.message(for: error))
        case .success(let urls):
            for url in urls {
                guard existingAttachments.count + stagedAttachments.count < AttachmentStore.maxAttachmentsPerCredential else {
                    onError(ErrorText.message(for: AttachmentError.tooManyAttachments(maxCount: AttachmentStore.maxAttachmentsPerCredential)))
                    break
                }
                do {
                    let staged = try StagedAttachment.load(from: url)
                    stagedAttachments.append(staged)
                    onActivity()
                } catch {
                    onError(ErrorText.message(for: error))
                    break
                }
            }
        }
    }
}
