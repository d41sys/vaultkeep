import SwiftUI
import UniformTypeIdentifiers
import VaultCore
import VaultPlatform

// MARK: - Printable PDF FileDocument

struct RecoveryKitPDFDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.pdf] }

    let pdfData: Data

    init(pdfData: Data) {
        self.pdfData = pdfData
    }

    init(configuration: ReadConfiguration) throws {
        self.pdfData = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: pdfData)
    }
}

// MARK: - Devices Section Entry Point

struct RecoveryKitSection: View {
    let model: AppModel
    var embeddedInForm: Bool = false

    @State private var showingSheet = false

    var body: some View {
        Group {
            if embeddedInForm {
                formSection
            } else {
                cardSection
            }
        }
        .sheet(isPresented: $showingSheet) {
            RecoveryKitSheet(model: model)
                .privacyCover()
        }
    }

    private var cardSection: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Offline Recovery Kit", systemImage: "doc.text.magnifyingglass")
            VStack(alignment: .leading, spacing: VKSpace.sm) {
                Text("Print or export a paper recovery sheet containing your vault-bound recovery code, 27-word phrase, and QR code. With an encrypted backup file, it restores access if you forget your master password.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: VKSpace.sm) {
                    Button {
                        showingSheet = true
                    } label: {
                        Label("View Recovery Kit…", systemImage: "key.viewfinder")
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.session.vault == nil)

                    Spacer()
                }
            }
            .vkCard()
        }
    }

    private var formSection: some View {
        Section {
            Button {
                showingSheet = true
            } label: {
                Label("View Offline Recovery Kit…", systemImage: "key.viewfinder")
            }
            .disabled(model.session.vault == nil)
        } header: {
            Text("Offline Recovery Kit")
        } footer: {
            Text("Print an offline recovery sheet to restore your vault from an encrypted backup if you forget your master password.")
        }
    }
}

// MARK: - Recovery Kit Sheet

struct RecoveryKitSheet: View {
    let model: AppModel

    @Environment(\.dismiss) private var dismiss
    @Environment(\.vkAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var material: RecoveryKitMaterial?
    @State private var pdfDocument: RecoveryKitPDFDocument?
    @State private var showingPDFExporter = false
    @State private var showingVerifier = false
    @State private var verifyInput = ""
    @State private var verificationReport: RecoveryKit.VerificationReport?
    @State private var verifyError: String?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: VKSpace.lg) {
                    warningBanner

                    if let material {
                        metadataAndQRCard(material)
                        recoveryCodeCard(material)
                        mnemonicCard(material)
                        dryRunVerifierCard(material)
                    } else {
                        Text("Unlock your vault to generate your offline recovery kit.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .vkCard()
                    }
                }
                .padding(VKSpace.xl)
            }
            .navigationTitle("Offline Recovery Kit")
            .toolbar {
                if let material {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            exportPDF(material)
                        } label: {
                            Label("Save Printable PDF…", systemImage: "printer")
                        }
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: VKLayout.editorIdealWidth, minHeight: VKLayout.editorMinHeight)
        #endif
        .privacyCover()
        .fileExporter(
            isPresented: $showingPDFExporter,
            document: pdfDocument,
            contentType: .pdf,
            defaultFilename: defaultPDFFilename
        ) { result in
            pdfDocument = nil
            if case .failure(let error) = result {
                errorMessage = ErrorText.message(for: error)
            }
        }
        .onAppear(perform: loadMaterial)
        .onDisappear(perform: clearSensitiveState)
        .onChange(of: model.session.vault == nil) { _, isLocked in
            if isLocked {
                clearSensitiveState()
                dismiss()
            }
        }
        .errorAlert($errorMessage)
    }

    private var defaultPDFFilename: String {
        if let fp = material?.keyFingerprint {
            return "VaultKeep-Recovery-Kit-\(fp)"
        }
        return "VaultKeep-Recovery-Kit"
    }

    private var warningBanner: some View {
        HStack(alignment: .top, spacing: VKSpace.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundStyle(VKSurface.warningBorder)
            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text("Store offline on paper only")
                    .font(.headline)
                Text("Print this sheet and delete any temporary PDF copy. Anyone holding both this kit and an encrypted vault backup can unlock your vault.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(VKSpace.md)
        .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.md))
        .overlay {
            RoundedRectangle(cornerRadius: VKRadius.md)
                .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
        }
    }

    private func metadataAndQRCard(_ material: RecoveryKitMaterial) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.md) {
            VKSectionHeader(title: "Vault Identity", systemImage: "checkmark.shield")
            HStack(alignment: .top, spacing: VKSpace.lg) {
                VStack(alignment: .leading, spacing: VKSpace.sm) {
                    labeledMonoRow(title: "Key Fingerprint", value: material.keyFingerprint)
                    labeledMonoRow(title: "Vault ID", value: material.vaultID.uuidString)
                    labeledMonoRow(title: "Generated",
                                   value: material.createdAt.formatted(date: .abbreviated, time: .shortened))
                }
                Spacer(minLength: VKSpace.sm)
                QRCodeView(text: material.qrPayload)
                    .frame(maxWidth: 168, maxHeight: 168)
            }
        }
        .vkCard()
    }

    private func labeledMonoRow(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.xxs) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.monospaced())
                .textSelection(.enabled)
        }
    }

    private func recoveryCodeCard(_ material: RecoveryKitMaterial) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            HStack {
                VKSectionHeader(title: "Recovery Key Code (VK1)", systemImage: "number.square")
                Spacer()
                CopyFeedbackButton(label: "recovery code") {
                    model.copy(material.recoveryCode)
                }
            }
            Text(material.recoveryCode)
                .font(.callout.monospaced().weight(.medium))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(VKSpace.sm)
                .background(
                    VKSurface.subtle,
                    in: RoundedRectangle(cornerRadius: VKRadius.concentric(outer: VKRadius.md, inset: VKSpace.xxs))
                )
        }
        .vkCard()
    }

    private func mnemonicCard(_ material: RecoveryKitMaterial) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            HStack {
                VKSectionHeader(title: "27-Word Recovery Phrase", systemImage: "list.number")
                Spacer()
                CopyFeedbackButton(label: "recovery phrase") {
                    model.copy(material.mnemonicText)
                }
            }

            let columns = Array(repeating: GridItem(.flexible(), spacing: VKSpace.xs), count: 3)
            LazyVGrid(columns: columns, alignment: .leading, spacing: VKSpace.xs) {
                ForEach(Array(material.mnemonicWords.enumerated()), id: \.offset) { index, word in
                    HStack(spacing: VKSpace.xxs) {
                        Text(String(format: "%02d.", index + 1))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 24, alignment: .trailing)
                        Text(word)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                    }
                    .padding(.horizontal, VKSpace.xs)
                    .padding(.vertical, VKSpace.xxs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.xs))
                }
            }
        }
        .vkCard()
    }

    private func dryRunVerifierCard(_ material: RecoveryKitMaterial) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            Button {
                withAnimation(VKMotion.ui(reduceMotion: reduceMotion)) {
                    showingVerifier.toggle()
                }
            } label: {
                HStack {
                    VKSectionHeader(title: "Verify Your Printed Kit", systemImage: "checkmark.seal")
                    Spacer()
                    Image(systemName: showingVerifier ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showingVerifier {
                Text("Type or paste your printed VK1 code, 27-word phrase, or QR payload to verify it decrypts this vault.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextField("VK1-… or 27 words", text: $verifyInput, axis: .vertical)
                    .font(.callout.monospaced())
                    .plainTextEntry()
                    .lineLimit(2...5)
                    .textFieldStyle(.roundedBorder)

                HStack(spacing: VKSpace.sm) {
                    Button("Verify Recovery Key") {
                        runDryVerification(expectedVaultID: material.vaultID)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(verifyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if !verifyInput.isEmpty || verificationReport != nil || verifyError != nil {
                        Button("Clear") {
                            verifyInput = ""
                            verificationReport = nil
                            verifyError = nil
                        }
                        .buttonStyle(.bordered)
                    }
                    Spacer()
                }

                if let report = verificationReport {
                    HStack(spacing: VKSpace.xs) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(accent.accentTextColor)
                        Text("Verified — matches fingerprint \(report.keyFingerprint) and unlocks \(report.credentialCount) login\(report.credentialCount == 1 ? "" : "s").")
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(VKSpace.sm)
                    .background(VKSurface.successFill, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                } else if let verifyError {
                    HStack(spacing: VKSpace.xs) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(VKSurface.warningBorder)
                        Text(verifyError)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(VKSpace.sm)
                    .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                    .overlay {
                        RoundedRectangle(cornerRadius: VKRadius.sm)
                            .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
                    }
                }
            }
        }
        .vkCard()
    }

    private func loadMaterial() {
        guard let vault = model.session.vault else {
            material = nil
            return
        }
        model.session.noteActivity()
        do {
            material = try RecoveryKit.makeMaterial(for: vault)
        } catch {
            errorMessage = ErrorText.message(for: error)
        }
    }

    private func exportPDF(_ material: RecoveryKitMaterial) {
        model.session.noteActivity()
        do {
            let data = try RecoveryKitPDFRenderer.render(material)
            pdfDocument = RecoveryKitPDFDocument(pdfData: data)
            showingPDFExporter = true
        } catch {
            errorMessage = ErrorText.message(for: error)
        }
    }

    private func runDryVerification(expectedVaultID: UUID) {
        guard let vault = model.session.vault else {
            verifyError = "The vault is locked."
            return
        }
        model.session.noteActivity()
        do {
            let data = try vault.serialized()
            let report = try RecoveryKit.verify(input: verifyInput, vaultData: data, expectedVaultID: expectedVaultID)
            verificationReport = report
            verifyError = nil
        } catch {
            verificationReport = nil
            verifyError = ErrorText.message(for: error)
        }
    }

    private func clearSensitiveState() {
        material = nil
        pdfDocument = nil
        verifyInput = ""
        verificationReport = nil
        verifyError = nil
    }
}

// MARK: - Restore From Backup View

struct RestoreBackupView: View {
    let model: AppModel

    private enum RestoreMethod: String, CaseIterable, Identifiable {
        case masterPassword
        case recoveryKey

        var id: String { rawValue }
        var title: String {
            switch self {
            case .masterPassword: "Master Password"
            case .recoveryKey: "Recovery Key"
            }
        }
    }

    private static let minimumNewPasswordLength = 8

    private static var importableTypes: [UTType] {
        var types: [UTType] = [.data]
        if let vkbackup = UTType(filenameExtension: BackupRelay.fileExtension) {
            types.append(vkbackup)
        }
        if let vaultkeep = UTType(filenameExtension: "vaultkeep") {
            types.append(vaultkeep)
        }
        return types
    }

    @Environment(\.vkAccent) private var accent

    @State private var selectedFileName: String?
    @State private var extractedVaultID: UUID?
    @State private var extractedVaultData: Data?
    @State private var extractedSHA256: String?
    @State private var isEnvelopeBackup = false
    @State private var showingImporter = false

    @State private var method: RestoreMethod = .masterPassword
    @State private var masterPassword = ""
    @State private var recoveryInput = ""
    @State private var newPassword = ""
    @State private var confirmNewPassword = ""
    @State private var isRestoring = false
    @State private var errorMessage: String?

    private var canRestore: Bool {
        guard extractedVaultData != nil, !isRestoring else { return false }
        switch method {
        case .masterPassword:
            return !masterPassword.isEmpty
        case .recoveryKey:
            return !recoveryInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && newPassword.count >= Self.minimumNewPasswordLength
                && newPassword == confirmNewPassword
        }
    }

    var body: some View {
        #if os(macOS)
        macBody
        #else
        iosBody
        #endif
    }

    #if os(macOS)
    private var macBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: VKSpace.lg) {
                HStack(spacing: VKSpace.sm) {
                    VaultShieldEmblem(symbol: "arrow.counterclockwise.circle.fill", size: 46)
                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Text("Restore from backup")
                            .font(.title2.bold())
                        Text("Verify an encrypted .vkbackup or .vaultkeep file and unlock it with your master password or offline recovery kit.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                backupFileCard
                if extractedVaultData != nil {
                    credentialsCard
                    restoreActionButton
                }
            }
            .padding(VKSpace.xl)
            .frame(maxWidth: VKLayout.createVaultCardWidth)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Restore from backup")
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: Self.importableTypes) { result in
            handleImportedFile(result)
        }
        .onDisappear(perform: clearSensitiveState)
        .errorAlert($errorMessage)
    }
    #endif

    private var iosBody: some View {
        Form {
            Section("Backup file") {
                Button {
                    showingImporter = true
                } label: {
                    Label(selectedFileName == nil ? "Choose backup file…" : "Choose different file…",
                          systemImage: "doc.badge.plus")
                }
                if let fileName = selectedFileName, let vaultID = extractedVaultID, let sha = extractedSHA256 {
                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Label(isEnvelopeBackup ? "SHA-256 verified" : "Vault header verified",
                              systemImage: "checkmark.seal.fill")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(accent.accentTextColor)
                        Text(fileName)
                            .font(.callout)
                        Text("Vault \(vaultID.uuidString.prefix(8))… · SHA-256 \(sha.prefix(16))…")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if extractedVaultData != nil {
                Section("Unlock method") {
                    Picker("Method", selection: $method) {
                        ForEach(RestoreMethod.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)

                    if method == .masterPassword {
                        SecureField("Master password", text: $masterPassword)
                            .textContentType(.password)
                            .onSubmit(performRestore)
                    } else {
                        TextField("VK1-… code, 27-word phrase, or QR payload", text: $recoveryInput, axis: .vertical)
                            .font(.callout.monospaced())
                            .plainTextEntry()
                            .lineLimit(2...5)
                        SecureField("New master password (8+ chars)", text: $newPassword)
                            .textContentType(.newPassword)
                        SecureField("Confirm new master password", text: $confirmNewPassword)
                            .textContentType(.newPassword)
                            .onSubmit(performRestore)
                        if !newPassword.isEmpty {
                            StrengthMeter(password: newPassword)
                        }
                    }
                }

                Section {
                    restoreActionButton
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Restore from backup")
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: Self.importableTypes) { result in
            handleImportedFile(result)
        }
        .onDisappear(perform: clearSensitiveState)
        .errorAlert($errorMessage)
    }

    private var backupFileCard: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "1. Select Encrypted Backup", systemImage: "doc.zipper")

            Button {
                showingImporter = true
            } label: {
                Label(selectedFileName == nil ? "Choose .vkbackup or .vaultkeep File…" : "Choose Different File…",
                      systemImage: "folder")
            }
            .buttonStyle(.bordered)

            if let fileName = selectedFileName, let vaultID = extractedVaultID, let sha = extractedSHA256 {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Label(isEnvelopeBackup ? "SHA-256 integrity verified" : "Encrypted vault header verified",
                          systemImage: "checkmark.seal.fill")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(accent.accentTextColor)
                    Text(fileName)
                        .font(.callout.weight(.medium))
                    Text("Vault ID: \(vaultID.uuidString)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Text("SHA-256: \(sha.prefix(24))…")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(VKSpace.sm)
                .background(VKSurface.successFill, in: RoundedRectangle(cornerRadius: VKRadius.sm))
            }
        }
        .vkCard()
    }

    private var credentialsCard: some View {
        VStack(alignment: .leading, spacing: VKSpace.md) {
            VKSectionHeader(title: "2. Unlock Backup", systemImage: "key.fill")

            Picker("Unlock method", selection: $method) {
                ForEach(RestoreMethod.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)

            if method == .masterPassword {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text("Master password")
                        .font(.subheadline.weight(.medium))
                    SecureField("Master password", text: $masterPassword)
                        .textFieldStyle(.roundedBorder)
                        .textContentType(.password)
                        .onSubmit(performRestore)
                }
            } else {
                VStack(alignment: .leading, spacing: VKSpace.sm) {
                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Text("Recovery code, 27-word phrase, or QR payload")
                            .font(.subheadline.weight(.medium))
                        TextField("VK1-… or 27 words", text: $recoveryInput, axis: .vertical)
                            .font(.callout.monospaced())
                            .plainTextEntry()
                            .lineLimit(2...5)
                            .textFieldStyle(.roundedBorder)
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Text("New master password")
                            .font(.subheadline.weight(.medium))
                        SecureField("At least \(Self.minimumNewPasswordLength) characters", text: $newPassword)
                            .textFieldStyle(.roundedBorder)
                            .textContentType(.newPassword)
                    }

                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Text("Confirm new master password")
                            .font(.subheadline.weight(.medium))
                        SecureField("Confirm new master password", text: $confirmNewPassword)
                            .textFieldStyle(.roundedBorder)
                            .textContentType(.newPassword)
                            .onSubmit(performRestore)
                    }

                    if !newPassword.isEmpty {
                        StrengthMeter(password: newPassword)
                    }
                    if !newPassword.isEmpty, newPassword.count < Self.minimumNewPasswordLength {
                        Text("Use at least \(Self.minimumNewPasswordLength) characters.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if !confirmNewPassword.isEmpty, newPassword != confirmNewPassword {
                        Label("The new passwords do not match.", systemImage: "exclamationmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(VKSurface.warningBorder)
                    }
                }
            }
        }
        .vkCard()
    }

    private var restoreActionButton: some View {
        Button(action: performRestore) {
            HStack(spacing: VKSpace.xs) {
                if isRestoring {
                    ProgressView().controlSize(.small)
                    Text("Restoring vault…")
                } else {
                    Text("Restore Vault")
                }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(!canRestore)
    }

    private func handleImportedFile(_ result: Result<URL, any Error>) {
        switch result {
        case .failure(let error):
            errorMessage = ErrorText.message(for: error)
        case .success(let url):
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let extracted = try BackupRelay.extractVaultData(from: url)
                selectedFileName = url.lastPathComponent
                extractedVaultID = extracted.vaultID
                extractedVaultData = extracted.vaultData
                extractedSHA256 = extracted.sha256Hex
                isEnvelopeBackup = extracted.isEnvelope
            } catch {
                selectedFileName = nil
                extractedVaultID = nil
                extractedVaultData = nil
                extractedSHA256 = nil
                isEnvelopeBackup = false
                errorMessage = ErrorText.message(for: error)
            }
        }
    }

    private func performRestore() {
        guard canRestore, let vaultData = extractedVaultData else { return }
        isRestoring = true
        let chosenMethod = method
        let enteredMaster = masterPassword
        let enteredRecovery = recoveryInput
        let enteredNewPassword = newPassword

        Task {
            defer { isRestoring = false }
            do {
                let restored: UnlockedVault
                switch chosenMethod {
                case .masterPassword:
                    restored = try await Self.openWithPassword(data: vaultData, password: enteredMaster)
                case .recoveryKey:
                    restored = try await Self.recoverWithKey(
                        data: vaultData,
                        recoveryInput: enteredRecovery,
                        newPassword: enteredNewPassword
                    )
                }
                try model.session.adoptJoinedVault(restored)
                try model.session.save()
                clearSensitiveState()
            } catch {
                errorMessage = ErrorText.message(for: error)
            }
        }
    }

    private nonisolated static func openWithPassword(data: Data, password: String) async throws -> sending UnlockedVault {
        try UnlockedVault.open(data, password: password)
    }

    private nonisolated static func recoverWithKey(data: Data, recoveryInput: String,
                                                   newPassword: String) async throws -> sending UnlockedVault {
        try RecoveryKit.recoverVault(from: data, recoveryInput: recoveryInput, newPassword: newPassword)
    }

    private func clearSensitiveState() {
        masterPassword = ""
        recoveryInput = ""
        newPassword = ""
        confirmNewPassword = ""
        extractedVaultData = nil
    }
}
