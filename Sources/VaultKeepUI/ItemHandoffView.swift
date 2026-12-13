import CoreGraphics
import SwiftUI
import UniformTypeIdentifiers
import VaultCore
import VaultPlatform
import VaultSync
#if os(iOS)
import Vision
import VisionKit
#endif

// MARK: - Process-Scoped Replay Store

/// Process-scoped replay protection for encrypted item handoffs so re-opening a sheet cannot bypass replay detection.
@MainActor
final class SharedHandoffReplayStore {
    static let shared = SharedHandoffReplayStore()
    let cache = HandoffReplayCache()

    private init() {}
}

// MARK: - Transferable & FileDocument Payload

/// Encrypted `.vkhandoff` file wrapper for AirDrop, ShareLink, and file export/import.
struct HandoffDocument: FileDocument, Transferable, Sendable {
    static var readableContentTypes: [UTType] { [.data] }

    let data: Data
    let suggestedFilename: String

    init(data: Data, suggestedFilename: String) {
        self.data = data
        self.suggestedFilename = Self.sanitizedFilename(suggestedFilename)
    }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else {
            throw HandoffFileError.notRegularFile
        }
        guard contents.count <= ItemHandoff.maxPayloadBytes else {
            throw ItemHandoffError.payloadTooLarge
        }
        self.data = contents
        self.suggestedFilename = "credential.\(ItemHandoff.fileExtension)"
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .data) { document in
            document.data
        }
    }

    private static func sanitizedFilename(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        let filtered = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let base = String(filtered)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "-")
        let stem = String((base.isEmpty ? "credential" : base).prefix(48))
        return "\(stem).\(ItemHandoff.fileExtension)"
    }
}

private enum HandoffFileError: Error, LocalizedError {
    case symlinkRejected
    case notRegularFile

    var errorDescription: String? {
        switch self {
        case .symlinkRejected:
            "Symbolic links are not accepted for encrypted handoff files."
        case .notRegularFile:
            "Choose a regular .vkhandoff file."
        }
    }
}

/// Safely loads a `.vkhandoff` file from a security-scoped URL, rejecting symlinks, non-regular files, and files > 64 KiB.
private func loadValidatedHandoffFile(from url: URL) throws -> Data {
    let didAccess = url.startAccessingSecurityScopedResource()
    defer {
        if didAccess {
            url.stopAccessingSecurityScopedResource()
        }
    }
    let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
    guard values.isSymbolicLink != true else {
        throw HandoffFileError.symlinkRejected
    }
    guard values.isRegularFile == true else {
        throw HandoffFileError.notRegularFile
    }
    if let size = values.fileSize, size > ItemHandoff.maxPayloadBytes {
        throw ItemHandoffError.payloadTooLarge
    }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: ItemHandoff.maxPayloadBytes + 1) ?? Data()
    guard data.count <= ItemHandoff.maxPayloadBytes else {
        throw ItemHandoffError.payloadTooLarge
    }
    return data
}

// MARK: - Sender Sheet

/// Encrypts a single credential for a paired device or a receiver's ephemeral X25519 receive code.
struct ShareItemHandoffSheet: View {
    let model: AppModel
    let credential: Credential

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.vkAccent) private var accent

    @State private var mode: HandoffMode = .pairedDevice
    @State private var selectedRecipientID: UUID?
    @State private var ttlSeconds: TimeInterval = ItemHandoff.defaultTTL
    @State private var offerText = ""
    @State private var parsedOfferName: String?

    @State private var sealedEnvelope: HandoffEnvelope?
    @State private var encodedPayload: String?
    @State private var handoffDocument: HandoffDocument?
    @State private var verificationCode: String?

    @State private var copiedCode = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var showFileExporter = false
    #if os(iOS)
    @State private var showOfferScanner = false
    #endif
    @State private var errorMessage: String?

    private static let ttlOptions: [(label: String, seconds: TimeInterval)] = [
        ("1 minute", 60),
        ("5 minutes", 300),
        ("15 minutes", 900),
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: VKSpace.lg) {
                    itemSummaryCard

                    if let envelope = sealedEnvelope {
                        sealedOutputSection(envelope)
                    } else {
                        configurationSection
                    }
                }
                .padding(VKSpace.xl)
                .frame(maxWidth: VKLayout.detailMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Share Encrypted")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        clearSensitiveState()
                        dismiss()
                    }
                }
            }
            .fileExporter(
                isPresented: $showFileExporter,
                document: handoffDocument,
                contentType: .data,
                defaultFilename: handoffDocument?.suggestedFilename
            ) { result in
                if case .failure(let error) = result {
                    errorMessage = ErrorText.message(for: error)
                } else {
                    model.session.noteActivity()
                }
            }
            #if os(iOS)
            .sheet(isPresented: $showOfferScanner) {
                HandoffQRScannerSheet(
                    title: "Scan Receive Code",
                    allowedPrefixes: [ItemHandoff.offerScheme]
                ) { scanned in
                    showOfferScanner = false
                    offerText = scanned
                    encryptForOffer(scanned)
                }
                .privacyCover()
            }
            #endif
            .errorAlert($errorMessage)
            .onAppear {
                if selectedRecipientID == nil {
                    selectedRecipientID = model.sync.pairedDevices.first?.id
                }
                if model.sync.pairedDevices.isEmpty {
                    mode = .ephemeralX25519
                }
            }
            .onChange(of: model.session.vault != nil) { _, unlocked in
                if !unlocked {
                    clearSensitiveState()
                    dismiss()
                }
            }
            .onDisappear {
                clearSensitiveState()
            }
        }
        #if os(macOS)
        .frame(
            minWidth: VKLayout.editorMinWidth,
            idealWidth: VKLayout.editorIdealWidth,
            minHeight: VKLayout.editorMinHeight
        )
        #endif
    }

    private var itemSummaryCard: some View {
        HStack(spacing: VKSpace.sm) {
            MonogramAvatar(title: credential.displayTitle, seed: credential.avatarSeed, size: .medium)
            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text(credential.displayTitle)
                    .font(.headline)
                    .lineLimit(1)
                if !credential.username.value.isEmpty {
                    Text(credential.username.value)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text("Encrypted end-to-end. Password history is never included.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: VKSpace.xs)
        }
        .vkCard()
    }

    private var configurationSection: some View {
        VStack(alignment: .leading, spacing: VKSpace.lg) {
            VStack(alignment: .leading, spacing: VKSpace.xs) {
                VKSectionHeader(title: "Delivery Mode", systemImage: "lock.shield")
                Picker("Delivery Mode", selection: $mode) {
                    Text("Paired Device").tag(HandoffMode.pairedDevice)
                    Text("Any Nearby Device").tag(HandoffMode.ephemeralX25519)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            if mode == .pairedDevice {
                pairedDeviceForm
            } else {
                ephemeralOfferForm
            }

            VStack(alignment: .leading, spacing: VKSpace.xs) {
                VKSectionHeader(title: "Expiration", systemImage: "clock")
                Picker("Expires After", selection: $ttlSeconds) {
                    ForEach(Self.ttlOptions, id: \.seconds) { option in
                        Text(option.label).tag(option.seconds)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .vkCard()
        }
    }

    private var pairedDeviceForm: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Recipient Device", systemImage: "laptopcomputer.and.iphone")

            if model.sync.pairedDevices.isEmpty {
                VStack(alignment: .leading, spacing: VKSpace.xs) {
                    Text("No paired devices yet.")
                        .font(.headline)
                    Text("Pair a device in Devices & Sync for 1-step encrypted handoff, or switch to Any Nearby Device to encrypt for an unpaired device using a one-time receive code.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("Switch to Any Nearby Device") {
                        withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                            mode = .ephemeralX25519
                        }
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .vkCard()
            } else {
                VStack(alignment: .leading, spacing: VKSpace.md) {
                    Picker("Paired Device", selection: $selectedRecipientID) {
                        ForEach(model.sync.pairedDevices, id: \.id) { device in
                            Text(device.name).tag(Optional(device.id))
                        }
                    }

                    Text("Sealed with this device's pairing key. Only the selected paired device can open it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Button {
                        encryptForSelectedPairedDevice()
                    } label: {
                        Label("Encrypt for Device", systemImage: "lock.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedRecipientID == nil)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .vkCard()
            }
        }
    }

    private var ephemeralOfferForm: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Receiver Code", systemImage: "qrcode.viewfinder")

            VStack(alignment: .leading, spacing: VKSpace.md) {
                Text("Ask the receiving device to open Devices › Receive Encrypted Item… › Any Device and show its receive code.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                #if os(iOS)
                Button {
                    showOfferScanner = true
                } label: {
                    Label("Scan Receive QR Code", systemImage: "qrcode.viewfinder")
                }
                .buttonStyle(.bordered)
                #endif

                TextField("vaultkeep-rx:…", text: $offerText, axis: .vertical)
                    .font(.body.monospaced())
                    .plainTextEntry()
                    .lineLimit(2...4)
                    .padding(VKSpace.xs)
                    .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))

                HStack(spacing: VKSpace.sm) {
                    PasteButton(payloadType: String.self) { strings in
                        Task { @MainActor in
                            offerText = strings.first ?? ""
                        }
                    }
                    Spacer()
                    Button {
                        encryptForOffer(offerText)
                    } label: {
                        Label("Encrypt for Receiver", systemImage: "lock.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(offerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .vkCard()
        }
    }

    @ViewBuilder
    private func sealedOutputSection(_ envelope: HandoffEnvelope) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.lg) {
            if let code = verificationCode {
                SASVerificationCard(
                    code: code,
                    subtitle: "Read this 6-digit code aloud or compare screens with \(parsedOfferName ?? "the receiver") before they save the item."
                )
            }

            VStack(spacing: VKSpace.md) {
                if let payload = encodedPayload {
                    HandoffQRCodeCard(
                        text: payload,
                        accessibilityLabel: "Encrypted item handoff QR code",
                        fallbackMessage: "This encrypted item is too large for a QR code. Share the .vkhandoff file or copy the encrypted code below."
                    )
                } else {
                    Label(
                        "This encrypted item is too large for a QR or text code. Share the .vkhandoff file below.",
                        systemImage: "doc.badge.lock"
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                HandoffExpiryLabel(expiresAt: envelope.expirationDate)
            }
            .frame(maxWidth: .infinity)
            .vkCard()

            VStack(alignment: .leading, spacing: VKSpace.sm) {
                VKSectionHeader(title: "Send Encrypted Payload", systemImage: "square.and.arrow.up")

                HStack(spacing: VKSpace.sm) {
                    if let doc = handoffDocument {
                        ShareLink(
                            item: doc,
                            preview: SharePreview(doc.suggestedFilename, image: Image(systemName: "lock.doc"))
                        ) {
                            Label("Share .vkhandoff…", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            showFileExporter = true
                        } label: {
                            Label("Save File…", systemImage: "arrow.down.doc")
                        }
                        .buttonStyle(.bordered)
                    }

                    if let payload = encodedPayload {
                        Button {
                            copyEncryptedCode(payload)
                        } label: {
                            Label(
                                copiedCode ? "Copied Code" : "Copy Code",
                                systemImage: copiedCode ? "checkmark" : "document.on.document"
                            )
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .vkCard()

            HStack {
                Button("Encrypt Again") {
                    withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                        clearSealedOutputOnly()
                    }
                }
                .buttonStyle(.bordered)
                Spacer()
            }
        }
    }

    private func encryptForSelectedPairedDevice() {
        guard let recipientID = selectedRecipientID,
              let recipient = model.sync.pairedDevices.first(where: { $0.id == recipientID }) else {
            return
        }
        reportingErrors(to: $errorMessage) {
            let draft = HandoffDraft(credential)
            let envelope = try ItemHandoff.sealForPairedDevice(
                draft,
                from: model.sync.device.id,
                to: recipient,
                ttl: ttlSeconds
            )
            try populateSealedOutput(envelope: envelope, sas: nil, recipientName: recipient.name)
            model.session.noteActivity()
        }
    }

    private func encryptForOffer(_ rawOffer: String) {
        reportingErrors(to: $errorMessage) {
            let offer = try HandoffReceiverOffer.decode(from: rawOffer)
            let draft = HandoffDraft(credential)
            let sealed = try ItemHandoff.sealForOffer(draft, offer: offer, ttl: ttlSeconds)
            try populateSealedOutput(
                envelope: sealed.envelope,
                sas: sealed.verificationCode,
                recipientName: offer.recipientName
            )
            model.session.noteActivity()
        }
    }

    private func populateSealedOutput(
        envelope: HandoffEnvelope,
        sas: String?,
        recipientName: String
    ) throws {
        let jsonData = try envelope.encodedJSONData()
        let encoded = try? envelope.encodedString()
        withAnimation(VKMotion.ui(reduceMotion: reduceMotion)) {
            sealedEnvelope = envelope
            encodedPayload = encoded
            handoffDocument = HandoffDocument(data: jsonData, suggestedFilename: credential.displayTitle)
            verificationCode = sas
            parsedOfferName = recipientName
        }
    }

    private func copyEncryptedCode(_ payload: String) {
        model.copy(payload)
        withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
            copiedCode = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(1.8))
            if !Task.isCancelled {
                withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                    copiedCode = false
                }
            }
        }
    }

    private func clearSealedOutputOnly() {
        copyResetTask?.cancel()
        copyResetTask = nil
        copiedCode = false
        sealedEnvelope = nil
        encodedPayload = nil
        handoffDocument = nil
        verificationCode = nil
        parsedOfferName = nil
    }

    private func clearSensitiveState() {
        clearSealedOutputOnly()
        offerText = ""
    }
}

// MARK: - Receiver Sheet

/// Receives, decrypts, verifies, and reviews an encrypted single-item handoff before saving to the vault.
struct ReceiveItemHandoffSheet: View {
    let model: AppModel

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.vkAccent) private var accent

    @State private var mode: HandoffMode = .pairedDevice
    @State private var receiverSession: HandoffReceiverSession?
    @State private var offerCodeString = ""
    @State private var copiedOffer = false
    @State private var copyResetTask: Task<Void, Never>?

    @State private var payloadInput = ""
    @State private var openedHandoff: OpenedHandoff?
    @State private var revealPassword = false

    @State private var showFileImporter = false
    #if os(iOS)
    @State private var showItemScanner = false
    #endif
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: VKSpace.lg) {
                    if let opened = openedHandoff {
                        reviewSection(opened)
                    } else {
                        receiveInputSection
                    }
                }
                .padding(VKSpace.xl)
                .frame(maxWidth: VKLayout.detailMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Receive Encrypted Item")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        clearSensitiveState()
                        dismiss()
                    }
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.data, .json]
            ) { result in
                switch result {
                case .success(let url):
                    importFile(url)
                case .failure(let error):
                    errorMessage = ErrorText.message(for: error)
                }
            }
            #if os(iOS)
            .sheet(isPresented: $showItemScanner) {
                HandoffQRScannerSheet(
                    title: "Scan Encrypted Item",
                    allowedPrefixes: [ItemHandoff.itemScheme]
                ) { scanned in
                    showItemScanner = false
                    payloadInput = scanned
                    decryptText(scanned)
                }
                .privacyCover()
            }
            #endif
            .errorAlert($errorMessage)
            .onAppear {
                if model.sync.pairedDevices.isEmpty {
                    mode = .ephemeralX25519
                    ensureActiveReceiverSession()
                }
            }
            .onChange(of: mode) { _, newMode in
                if newMode == .ephemeralX25519 {
                    ensureActiveReceiverSession()
                }
            }
            .onChange(of: model.session.vault != nil) { _, unlocked in
                if !unlocked {
                    clearSensitiveState()
                    dismiss()
                }
            }
            .onDisappear {
                clearSensitiveState()
            }
        }
        #if os(macOS)
        .frame(
            minWidth: VKLayout.editorMinWidth,
            idealWidth: VKLayout.editorIdealWidth,
            minHeight: VKLayout.editorMinHeight
        )
        #endif
    }

    private var receiveInputSection: some View {
        VStack(alignment: .leading, spacing: VKSpace.lg) {
            VStack(alignment: .leading, spacing: VKSpace.xs) {
                VKSectionHeader(title: "Receive Mode", systemImage: "tray.and.arrow.down")
                Picker("Receive Mode", selection: $mode) {
                    Text("From Paired Device").tag(HandoffMode.pairedDevice)
                    Text("From Any Device").tag(HandoffMode.ephemeralX25519)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            if mode == .ephemeralX25519 {
                ephemeralSessionOfferSection
            }

            VStack(alignment: .leading, spacing: VKSpace.md) {
                VKSectionHeader(title: "Encrypted Payload", systemImage: "lock.doc")

                Text(mode == .pairedDevice
                     ? "Import a .vkhandoff file, scan a QR code, or paste a vaultkeep-item: code from a paired device."
                     : "After the sender encrypts for your receive code above, import their .vkhandoff file or paste/scan their vaultkeep-item: code.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                HStack(spacing: VKSpace.sm) {
                    Button {
                        showFileImporter = true
                    } label: {
                        Label("Import .vkhandoff File…", systemImage: "doc.badge.plus")
                    }
                    .buttonStyle(.bordered)

                    #if os(iOS)
                    Button {
                        showItemScanner = true
                    } label: {
                        Label("Scan QR Code", systemImage: "qrcode.viewfinder")
                    }
                    .buttonStyle(.bordered)
                    #endif
                }

                TextField("vaultkeep-item:…", text: $payloadInput, axis: .vertical)
                    .font(.body.monospaced())
                    .plainTextEntry()
                    .lineLimit(2...5)
                    .padding(VKSpace.xs)
                    .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))

                HStack(spacing: VKSpace.sm) {
                    PasteButton(payloadType: String.self) { strings in
                        Task { @MainActor in
                            payloadInput = strings.first ?? ""
                        }
                    }
                    Spacer()
                    Button {
                        decryptText(payloadInput)
                    } label: {
                        Label("Decrypt Item", systemImage: "lock.open")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(payloadInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .vkCard()
        }
    }

    @ViewBuilder
    private var ephemeralSessionOfferSection: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Step 1 — Share Your Receive Code", systemImage: "qrcode")

            VStack(spacing: VKSpace.md) {
                if let session = receiverSession, !offerCodeString.isEmpty {
                    HandoffQRCodeCard(
                        text: offerCodeString,
                        accessibilityLabel: "Receive offer QR code",
                        fallbackMessage: "Could not draw QR code. Copy the receive code below instead."
                    )

                    HandoffExpiryLabel(expiresAt: session.offer.expirationDate)

                    HStack(spacing: VKSpace.sm) {
                        Button {
                            copyOfferCode()
                        } label: {
                            Label(
                                copiedOffer ? "Copied Receive Code" : "Copy Receive Code",
                                systemImage: copiedOffer ? "checkmark" : "document.on.document"
                            )
                        }
                        .buttonStyle(.bordered)

                        Button {
                            rotateReceiverSession()
                        } label: {
                            Label("New Code", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                    }
                } else {
                    Button("Generate Receive Code") {
                        rotateReceiverSession()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .frame(maxWidth: .infinity)
            .vkCard()
        }
    }

    @ViewBuilder
    private func reviewSection(_ opened: OpenedHandoff) -> some View {
        let rawDraft = opened.draft.credentialDraft
        let matchDraft = (try? rawDraft.cleaned()) ?? rawDraft
        let duplicates = model.session.vault?.duplicates(of: matchDraft) ?? []

        VStack(alignment: .leading, spacing: VKSpace.lg) {
            if let code = opened.verificationCode {
                SASVerificationCard(
                    code: code,
                    subtitle: "Confirm this 6-digit code matches the sender's screen before saving this login."
                )
            } else if let senderName = opened.senderName {
                HStack(spacing: VKSpace.xs) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(accent.accentTextColor)
                    Text("Authenticated from paired device: \(senderName)")
                        .font(.callout.weight(.medium))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(VKSpace.sm)
                .background(VKSurface.successFill, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                .overlay {
                    RoundedRectangle(cornerRadius: VKRadius.sm)
                        .strokeBorder(VKSurface.hairline, lineWidth: 1)
                }
            }

            if !duplicates.isEmpty {
                let names = duplicates.map(\.displayTitle).joined(separator: ", ")
                HStack(alignment: .top, spacing: VKSpace.xs) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.primary)
                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Text("Possible Duplicate")
                            .font(.callout.weight(.semibold))
                        Text("Your vault already contains a matching login (\(names)). Saving will create a separate entry.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(VKSpace.sm)
                .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                .overlay {
                    RoundedRectangle(cornerRadius: VKRadius.sm)
                        .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
                }
            }

            VStack(alignment: .leading, spacing: VKSpace.md) {
                VKSectionHeader(title: "Item Preview", systemImage: "key.fill")

                VStack(alignment: .leading, spacing: VKSpace.sm) {
                    previewRow("Title", value: opened.draft.title.isEmpty ? "(Untitled)" : opened.draft.title)

                    if !opened.draft.username.isEmpty {
                        Divider()
                        previewRow("Username", value: opened.draft.username)
                    }

                    if !opened.draft.password.isEmpty {
                        Divider()
                        HStack(alignment: .center, spacing: VKSpace.sm) {
                            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                                Text("Password")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                SecretText(value: opened.draft.password, revealed: revealPassword)
                            }
                            Spacer(minLength: VKSpace.xs)
                            Button {
                                revealPassword.toggle()
                                model.session.noteActivity()
                            } label: {
                                Label(
                                    revealPassword ? "Hide password" : "Show password",
                                    systemImage: revealPassword ? "eye.slash" : "eye"
                                )
                                .labelStyle(.iconOnly)
                                .foregroundStyle(.secondary)
                                .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .vkHoverFill(cornerRadius: VKRadius.xs)
                            .help(revealPassword ? "Hide password" : "Show password")
                        }
                    }

                    if !opened.draft.urls.isEmpty {
                        Divider()
                        previewRow("Websites", value: opened.draft.urls.joined(separator: ", "))
                    }

                    if !opened.draft.totpSecret.isEmpty {
                        Divider()
                        previewRow("One-Time Code", value: "Included")
                    }

                    if !opened.draft.customFields.isEmpty {
                        Divider()
                        previewRow("Custom Fields", value: "\(opened.draft.customFields.count)")
                    }

                    if !opened.draft.tags.isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: VKSpace.xs) {
                            Text("Tags")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            HStack(spacing: VKSpace.xs) {
                                ForEach(opened.draft.tags.prefix(6), id: \.self) { tag in
                                    TagPill(text: tag)
                                }
                            }
                        }
                    }

                    if !opened.draft.notes.isEmpty {
                        Divider()
                        previewRow("Notes", value: opened.draft.notes)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .vkCard()
            }

            HStack(spacing: VKSpace.sm) {
                Button("Discard", role: .destructive) {
                    clearSensitiveState()
                    dismiss()
                }
                .buttonStyle(.bordered)

                Spacer()

                Button {
                    saveOpenedHandoff(opened)
                } label: {
                    Label("Save to Vault", systemImage: "checkmark.circle.fill")
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func previewRow(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.xxs) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.body)
                .lineLimit(3)
        }
    }

    private func ensureActiveReceiverSession() {
        if let existing = receiverSession, existing.isActive, !existing.isExpired() {
            return
        }
        rotateReceiverSession()
    }

    private func rotateReceiverSession() {
        receiverSession?.invalidate()
        let session = HandoffReceiverSession(recipientName: model.sync.device.name)
        receiverSession = session
        reportingErrors(to: $errorMessage) {
            offerCodeString = try session.offer.encodedString()
        }
    }

    private func copyOfferCode() {
        guard !offerCodeString.isEmpty else { return }
        model.copy(offerCodeString)
        withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
            copiedOffer = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(1.8))
            if !Task.isCancelled {
                withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                    copiedOffer = false
                }
            }
        }
    }

    private func importFile(_ url: URL) {
        reportingErrors(to: $errorMessage) {
            let data = try loadValidatedHandoffFile(from: url)
            let envelope = try HandoffEnvelope.decode(from: data)
            try openEnvelope(envelope)
        }
    }

    private func decryptText(_ rawText: String) {
        reportingErrors(to: $errorMessage) {
            let envelope = try HandoffEnvelope.decode(from: rawText)
            try openEnvelope(envelope)
        }
    }

    private func openEnvelope(_ envelope: HandoffEnvelope) throws {
        let cache = SharedHandoffReplayStore.shared.cache
        let opened: OpenedHandoff
        switch envelope.mode {
        case .pairedDevice:
            opened = try ItemHandoff.openPairedDevice(
                envelope,
                localDeviceID: model.sync.device.id,
                pairedDevices: model.sync.pairedDevices,
                replayCache: cache
            )
        case .ephemeralX25519:
            guard let session = receiverSession else {
                throw ItemHandoffError.modeMismatch
            }
            opened = try ItemHandoff.openWithSession(
                envelope,
                session: session,
                replayCache: cache
            )
        }
        model.session.noteActivity()
        withAnimation(VKMotion.ui(reduceMotion: reduceMotion)) {
            openedHandoff = opened
            payloadInput = ""
        }
    }

    private func saveOpenedHandoff(_ opened: OpenedHandoff) {
        reportingErrors(to: $errorMessage) {
            let cleaned = try opened.draft.credentialDraft.cleaned()
            try model.session.add(cleaned)
            clearSensitiveState()
            dismiss()
        }
    }

    private func clearSensitiveState() {
        copyResetTask?.cancel()
        copyResetTask = nil
        copiedOffer = false
        receiverSession?.invalidate()
        receiverSession = nil
        offerCodeString = ""
        payloadInput = ""
        openedHandoff = nil
        revealPassword = false
    }
}

// MARK: - Shared UI Components

private struct SASVerificationCard: View {
    let code: String
    let subtitle: String
    @Environment(\.vkAccent) private var accent

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            VKSectionHeader(title: "6-Digit Verification Code", systemImage: "checkmark.shield")
            Text(groupedCode(code))
                .font(.system(.largeTitle, design: .monospaced).weight(.bold))
                .foregroundStyle(accent.accentTextColor)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, VKSpace.xs)
                .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                .accessibilityLabel("Verification code \(code)")
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .vkCard()
    }
}

private struct HandoffExpiryLabel: View {
    let expiresAt: Date
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = Int(expiresAt.timeIntervalSince(context.date).rounded(.up))
            if remaining > 0 {
                Label(
                    "Expires in \(Duration.seconds(remaining).formatted(.time(pattern: .minuteSecond)))",
                    systemImage: "clock"
                )
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .contentTransition(.numericText(countsDown: true))
                .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: remaining)
            } else {
                Label("This handoff code has expired.", systemImage: "clock.badge.exclamationmark")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Renders a handoff QR code using `QRCodeView.render(...)` directly with a high-contrast quiet zone.
private struct HandoffQRCodeCard: View {
    let text: String
    let accessibilityLabel: String
    let fallbackMessage: String

    private static let maxQRByteCount = 2200

    private var qrImage: CGImage? {
        guard text.utf8.count <= Self.maxQRByteCount,
              let raw = QRCodeView.render(text) else {
            return nil
        }
        return Self.withQuietZone(raw, borderPixels: 24) ?? raw
    }

    var body: some View {
        if let image = qrImage {
            Image(image, scale: 1, label: Text(accessibilityLabel))
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 220, maxHeight: 220)
                .clipShape(RoundedRectangle(cornerRadius: VKRadius.sm))
                .overlay {
                    RoundedRectangle(cornerRadius: VKRadius.sm)
                        .strokeBorder(VKSurface.hairline, lineWidth: 1)
                }
        } else {
            Label(fallbackMessage, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Draws a crisp light quiet zone around the Core Image QR bitmap so camera scanners work in Dark Mode too.
    private static func withQuietZone(_ image: CGImage, borderPixels: Int) -> CGImage? {
        let width = image.width + borderPixels * 2
        let height = image.height + borderPixels * 2
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = .none
        context.setFillColor(gray: 1.0, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(
            image,
            in: CGRect(x: borderPixels, y: borderPixels, width: image.width, height: image.height)
        )
        return context.makeImage()
    }
}

// MARK: - iOS QR Scanner Sheet

#if os(iOS)
/// Self-contained camera scanner accepting `vaultkeep-item:` and `vaultkeep-rx:` QR payloads.
struct HandoffQRScannerSheet: View {
    let title: String
    let allowedPrefixes: [String]
    let onScan: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var errorMessage: String?

    init(
        title: String = "Scan Handoff QR",
        allowedPrefixes: [String] = [ItemHandoff.itemScheme, ItemHandoff.offerScheme],
        onScan: @escaping (String) -> Void
    ) {
        self.title = title
        self.allowedPrefixes = allowedPrefixes
        self.onScan = onScan
    }

    var body: some View {
        NavigationStack {
            Group {
                if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                    HandoffDataScannerView(allowedPrefixes: allowedPrefixes, onScan: onScan) {
                        errorMessage = $0
                    }
                    .ignoresSafeArea(edges: .bottom)
                } else {
                    ContentUnavailableView(
                        "Camera unavailable",
                        systemImage: "camera",
                        description: Text("Allow camera access for VaultKeep in Settings, or paste the encrypted code instead.")
                    )
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .errorAlert($errorMessage)
        }
    }
}

private struct HandoffDataScannerView: UIViewControllerRepresentable {
    let allowedPrefixes: [String]
    let onScan: (String) -> Void
    let onError: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        guard !scanner.isScanning, !context.coordinator.delivered else { return }
        do {
            try scanner.startScanning()
        } catch {
            onError("The camera could not start: \(error.localizedDescription)")
        }
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(allowedPrefixes: allowedPrefixes, onScan: onScan)
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let allowedPrefixes: [String]
        let onScan: (String) -> Void
        var delivered = false

        init(allowedPrefixes: [String], onScan: @escaping (String) -> Void) {
            self.allowedPrefixes = allowedPrefixes
            self.onScan = onScan
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didAdd addedItems: [RecognizedItem],
            allItems: [RecognizedItem]
        ) {
            guard !delivered else { return }
            for item in addedItems {
                guard case .barcode(let barcode) = item,
                      let text = barcode.payloadStringValue,
                      allowedPrefixes.contains(where: { text.hasPrefix($0) }) else {
                    continue
                }
                delivered = true
                dataScanner.stopScanning()
                onScan(text)
                return
            }
        }
    }
}
#endif
