import AuthenticationServices
import SwiftUI
import VaultCore
import VaultPlatform

/// Guides the user through exporting the unlocked vault via FIDO Credential Exchange (OS 26+).
///
/// Requires off-main-actor master-password re-verification immediately before invoking
/// `ASCredentialExportManager`, clears entered secrets on submit/dismiss/lock, and auto-dismisses
/// if the vault locks.
public struct CredentialExchangeExportView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.vkAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var masterPassword = ""
    @State private var isExporting = false
    @State private var didComplete = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var exportTask: Task<Void, Never>?
    @FocusState private var passwordFocused: Bool

    public init(model: AppModel) {
        self.model = model
    }

    private var summary: CredentialExchangeExportPayload.ExportSummary {
        guard let vault = model.session.vault else {
            return CredentialExchangeExportPayload.ExportSummary()
        }
        return CredentialExchangeExportBuilder.build(
            from: model.credentials,
            vaultID: vault.vaultID
        ).summary
    }

    public var body: some View {
        NavigationStack {
            Group {
                if #available(iOS 26.0, macOS 26.0, *) {
                    supportedContent
                } else {
                    unavailableContent
                }
            }
            .navigationTitle("Credential Exchange Export")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(didComplete ? "Done" : "Cancel") {
                        clearSecrets()
                        dismiss()
                    }
                    .disabled(isExporting)
                }
            }
        }
        .privacyCover()
        #if os(macOS)
        .frame(
            minWidth: VKLayout.editorMinWidth,
            idealWidth: VKLayout.editorIdealWidth,
            minHeight: VKLayout.windowMinHeight
        )
        #endif
        .onAppear {
            if model.session.vault == nil {
                clearSecrets()
                dismiss()
            } else {
                passwordFocused = true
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
    }

    // MARK: OS 26+ Export Flow

    @available(iOS 26.0, macOS 26.0, *)
    private var supportedContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: VKSpace.md) {
                headerCard
                summaryCard
                securityNoticeCard

                if didComplete {
                    completionCard
                } else {
                    verificationCard
                }

                if let statusMessage {
                    statusBanner(statusMessage)
                }

                if let errorMessage {
                    errorBanner(errorMessage)
                }
            }
            .padding(VKSpace.lg)
        }
        .animation(VKMotion.ui(reduceMotion: reduceMotion), value: didComplete)
        .animation(VKMotion.quick(reduceMotion: reduceMotion), value: errorMessage)
    }

    private var headerCard: some View {
        HStack(spacing: VKSpace.md) {
            VaultShieldEmblem(symbol: "square.and.arrow.up.fill", size: 48)
            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text("Export via Credential Exchange")
                    .font(.headline)
                Text("Transfer your live logins directly to another password manager using the system Credential Exchange flow.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var summaryCard: some View {
        let currentSummary = summary
        return VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Export Summary", systemImage: "list.bullet.rectangle")

            HStack(spacing: VKSpace.md) {
                summaryMetric(
                    value: currentSummary.itemCount,
                    label: currentSummary.itemCount == 1 ? "Login" : "Logins",
                    systemImage: "key.fill"
                )
                summaryMetric(
                    value: currentSummary.totpCount,
                    label: currentSummary.totpCount == 1 ? "One-time code" : "One-time codes",
                    systemImage: "clock.badge.checkmark"
                )
            }

            if currentSummary.steamFallbackCount > 0 {
                Label(
                    "\(currentSummary.steamFallbackCount) Steam Guard \(currentSummary.steamFallbackCount == 1 ? "code" : "codes") will be included as concealed custom fields.",
                    systemImage: "info.circle"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            if currentSummary.skippedInvalidURLCount > 0 {
                Label(
                    "\(currentSummary.skippedInvalidURLCount) invalid website \(currentSummary.skippedInvalidURLCount == 1 ? "URL" : "URLs") will be omitted.",
                    systemImage: "link.badge.plus"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .vkCard(padding: VKSpace.md, cornerRadius: VKRadius.md)
    }

    private func summaryMetric(value: Int, label: String, systemImage: String) -> some View {
        HStack(spacing: VKSpace.xs) {
            Image(systemName: systemImage)
                .font(.callout.weight(.semibold))
                .foregroundStyle(accent.accentTextColor)
            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text("\(value)")
                    .font(.title3.weight(.semibold))
                    .contentTransition(.numericText())
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(VKSpace.sm)
        .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
    }

    private var securityNoticeCard: some View {
        HStack(alignment: .top, spacing: VKSpace.sm) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.title3)
                .foregroundStyle(.primary)
            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text("Security Notice")
                    .font(.subheadline.weight(.semibold))
                Text("Exporting sends decrypted usernames, passwords, notes, and one-time codes to the app you select in the system prompt. VaultKeep never writes an unencrypted file to disk or copies secrets to the clipboard.")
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

    @available(iOS 26.0, macOS 26.0, *)
    private var verificationCard: some View {
        let hasItems = summary.itemCount > 0
        return VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Confirm Master Password", systemImage: "lock.fill")

            Text("Re-enter your master password to authorize this export.")
                .font(.callout)
                .foregroundStyle(.secondary)

            SecureField("Master password", text: $masterPassword)
                .textFieldStyle(.roundedBorder)
                .focused($passwordFocused)
                .disabled(isExporting || !hasItems)
                .onSubmit {
                    if canStartExport(hasItems: hasItems) {
                        startExport()
                    }
                }

            HStack(spacing: VKSpace.sm) {
                if !hasItems {
                    Text("Add at least one login before exporting.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    startExport()
                } label: {
                    if isExporting {
                        HStack(spacing: VKSpace.xs) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Verifying…")
                        }
                    } else {
                        Text("Verify & Export…")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canStartExport(hasItems: hasItems))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .vkCard(padding: VKSpace.md, cornerRadius: VKRadius.md)
    }

    private var completionCard: some View {
        HStack(alignment: .top, spacing: VKSpace.sm) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(accent.accentTextColor)
            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text("Export Complete")
                    .font(.subheadline.weight(.semibold))
                Text("Your credentials were handed off through the system Credential Exchange flow.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(VKSpace.md)
        .background(VKSurface.successFill, in: RoundedRectangle(cornerRadius: VKRadius.md))
        .overlay {
            RoundedRectangle(cornerRadius: VKRadius.md)
                .strokeBorder(VKSurface.hairline, lineWidth: 1)
        }
    }

    private func statusBanner(_ message: String) -> some View {
        Label(message, systemImage: "info.circle")
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .vkCard(padding: VKSpace.sm, cornerRadius: VKRadius.sm)
    }

    private func errorBanner(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.callout)
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(VKSpace.sm)
            .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.sm))
            .overlay {
                RoundedRectangle(cornerRadius: VKRadius.sm)
                    .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
            }
    }

    // MARK: OS < 26 Availability Notice

    private var unavailableContent: some View {
        VStack(spacing: VKSpace.md) {
            VaultShieldEmblem(symbol: "square.and.arrow.up", size: 52)
            VStack(spacing: VKSpace.xs) {
                Text("Requires macOS 26 or iOS 26")
                    .font(.headline)
                Text("System Credential Exchange export is available on macOS 26 and iOS 26 or later.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(VKSpace.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Verification & Export

    private func canStartExport(hasItems: Bool) -> Bool {
        hasItems && !isExporting && !masterPassword.isEmpty && model.session.vault != nil
    }

    @available(iOS 26.0, macOS 26.0, *)
    private func startExport() {
        guard let capturedVault = model.session.vault else {
            clearSecrets()
            dismiss()
            return
        }

        let enteredPassword = masterPassword
        masterPassword = ""
        guard !enteredPassword.isEmpty else { return }

        let wrappedKey = capturedVault.passwordKey.value
        isExporting = true
        errorMessage = nil
        statusMessage = nil
        didComplete = false

        exportTask?.cancel()
        exportTask = Task { @MainActor in
            let verified: Bool = await Task.detached(priority: .userInitiated) {
                (try? wrappedKey.unwrap(password: enteredPassword)) != nil
            }.value

            guard !Task.isCancelled,
                  let liveVault = model.session.vault,
                  liveVault === capturedVault
            else {
                isExporting = false
                clearSecrets()
                if model.session.vault == nil {
                    dismiss()
                }
                return
            }

            guard verified else {
                isExporting = false
                errorMessage = "Wrong master password. Try again."
                passwordFocused = true
                return
            }

            model.session.noteActivity()
            let payload = CredentialExchangeExportBuilder.build(
                from: liveVault.credentials,
                vaultID: liveVault.vaultID
            )

            do {
                try await CredentialExchangeExport.export(payload)
                guard !Task.isCancelled,
                      let stillUnlocked = model.session.vault,
                      stillUnlocked === capturedVault
                else {
                    isExporting = false
                    clearSecrets()
                    if model.session.vault == nil {
                        dismiss()
                    }
                    return
                }
                isExporting = false
                didComplete = true
            } catch {
                guard !Task.isCancelled else {
                    isExporting = false
                    return
                }
                isExporting = false
                if isCancellation(error) {
                    statusMessage = "Export was cancelled."
                    passwordFocused = true
                } else {
                    errorMessage = ErrorText.message(for: error)
                    passwordFocused = true
                }
            }
        }
    }

    private func clearSecrets() {
        masterPassword = ""
        exportTask?.cancel()
        exportTask = nil
    }

    private func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        let nsError = error as NSError
        if nsError.domain == ASAuthorizationError.errorDomain,
           nsError.code == ASAuthorizationError.canceled.rawValue {
            return true
        }
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == NSUserCancelledError {
            return true
        }
        return false
    }
}
