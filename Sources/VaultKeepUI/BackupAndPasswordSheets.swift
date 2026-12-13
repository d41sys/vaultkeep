import SwiftUI
import VaultCore
import VaultPlatform

// MARK: - Change Master Password Sheet

struct ChangeMasterPasswordSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @State private var isSaving = false
    @State private var errorMessage: String?

    private static let minimumLength = 8

    private var isUnlocked: Bool { model.session.vault != nil }
    private var isNewPasswordLongEnough: Bool { newPassword.count >= Self.minimumLength }
    private var passwordsMatch: Bool { !newPassword.isEmpty && newPassword == confirmPassword }
    private var canSubmit: Bool {
        isUnlocked && !isSaving && !currentPassword.isEmpty && isNewPasswordLongEnough && passwordsMatch
    }

    var body: some View {
        Group {
            #if os(macOS)
            macBody
            #else
            iosBody
            #endif
        }
        .interactiveDismissDisabled(isSaving)
        .privacyCover()
        .onAppear {
            if !isUnlocked {
                clearSensitiveInputs()
                dismiss()
            }
        }
        .onChange(of: isUnlocked) { _, unlocked in
            if !unlocked {
                clearSensitiveInputs()
                dismiss()
            }
        }
        .onDisappear {
            clearSensitiveInputs()
        }
    }

    #if os(macOS)
    private var macBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: VKSpace.sm) {
                VaultShieldEmblem(symbol: "key.fill", size: VKSpace.xxl + VKSpace.sm)
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text("Change Master Password")
                        .font(.headline)
                    Text("Re-wraps your vault key under a new master password without altering your logins.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
            .padding(.horizontal, VKSpace.lg)
            .padding(.vertical, VKSpace.md)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: VKSpace.md) {
                    if let errorMessage {
                        warningBanner(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    }

                    VStack(alignment: .leading, spacing: VKSpace.xs) {
                        VKSectionHeader(title: "Current Password", systemImage: "lock.fill")
                        VStack(alignment: .leading, spacing: VKSpace.xs) {
                            RevealableField(title: "Current master password", text: $currentPassword)
                                .textFieldStyle(.roundedBorder)
                                .disabled(isSaving)
                        }
                        .vkCard()
                    }

                    VStack(alignment: .leading, spacing: VKSpace.xs) {
                        VKSectionHeader(title: "New Password", systemImage: "key.horizontal.fill")
                        VStack(alignment: .leading, spacing: VKSpace.sm) {
                            RevealableField(title: "New master password", text: $newPassword)
                                .textFieldStyle(.roundedBorder)
                                .disabled(isSaving)

                            if !newPassword.isEmpty {
                                StrengthMeter(password: newPassword)
                                if !isNewPasswordLongEnough {
                                    Text("Use at least \(Self.minimumLength) characters.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            RevealableField(title: "Confirm new password", text: $confirmPassword)
                                .textFieldStyle(.roundedBorder)
                                .disabled(isSaving)
                                .onSubmit {
                                    if canSubmit { submit() }
                                }

                            if !confirmPassword.isEmpty && !passwordsMatch {
                                Text("New passwords do not match.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .vkCard()
                    }

                    infoNote
                }
                .padding(VKSpace.lg)
            }

            Divider()

            HStack(spacing: VKSpace.sm) {
                Button("Cancel", role: .cancel) {
                    clearSensitiveInputs()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(isSaving)

                Spacer()

                if isSaving {
                    ProgressView()
                        .controlSize(.small)
                }

                Button("Update Password") {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmit)
            }
            .padding(.horizontal, VKSpace.lg)
            .padding(.vertical, VKSpace.sm)
        }
        .frame(width: VKLayout.settingsWidth)
        .fixedSize(horizontal: false, vertical: true)
    }
    #else
    private var iosBody: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        warningBanner(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    }
                }

                Section("Current Password") {
                    RevealableField(title: "Current master password", text: $currentPassword)
                        .disabled(isSaving)
                }

                Section {
                    RevealableField(title: "New master password", text: $newPassword)
                        .disabled(isSaving)
                    if !newPassword.isEmpty {
                        StrengthMeter(password: newPassword)
                        if !isNewPasswordLongEnough {
                            Text("Use at least \(Self.minimumLength) characters.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    RevealableField(title: "Confirm new password", text: $confirmPassword)
                        .disabled(isSaving)
                    if !confirmPassword.isEmpty && !passwordsMatch {
                        Text("New passwords do not match.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("New Password")
                } footer: {
                    Text("Paired devices receive the updated password on their next sync, and \(Biometry.name) unlock stays enabled.")
                }
            }
            .navigationTitle("Change Master Password")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        clearSensitiveInputs()
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("Update") { submit() }
                            .disabled(!canSubmit)
                    }
                }
            }
        }
    }
    #endif

    private var infoNote: some View {
        HStack(alignment: .top, spacing: VKSpace.xs) {
            Image(systemName: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
            Text("Paired devices receive the updated master password automatically on their next sync. \(Biometry.name) unlock and existing encrypted backups continue to work.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(VKSpace.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
    }

    private func warningBanner(_ text: String, systemImage: String) -> some View {
        HStack(alignment: .top, spacing: VKSpace.xs) {
            Image(systemName: systemImage)
                .font(.callout)
                .foregroundStyle(.primary)
            Text(text)
                .font(.callout)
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

    private func submit() {
        guard canSubmit else { return }
        let current = currentPassword
        let next = newPassword
        isSaving = true
        withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
            errorMessage = nil
        }

        Task {
            do {
                try await model.session.changePassword(current: current, to: next)
                clearSensitiveInputs()
                isSaving = false
                dismiss()
            } catch {
                isSaving = false
                withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                    errorMessage = ErrorText.message(for: error)
                }
            }
        }
    }

    private func clearSensitiveInputs() {
        currentPassword = ""
        newPassword = ""
        confirmPassword = ""
        errorMessage = nil
    }
}

// MARK: - Encrypted Backups Manager Sheet

struct BackupsManagerSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.vkAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var backups: [BackupInfo] = []
    @State private var selectedBackup: BackupInfo?
    @State private var restoreMode: UnlockedVault.RestoreMode = .mergeAndRevert
    @State private var preview: UnlockedVault.RestorePreview?
    @State private var previewError: String?
    @State private var statusBanner: String?
    @State private var errorMessage: String?
    @State private var showRestoreConfirmation = false

    private var isUnlocked: Bool { model.session.vault != nil }

    var body: some View {
        Group {
            #if os(macOS)
            macBody
            #else
            iosBody
            #endif
        }
        .privacyCover()
        .errorAlert($errorMessage)
        .confirmationDialog(
            restoreConfirmationTitle,
            isPresented: $showRestoreConfirmation,
            titleVisibility: .visible
        ) {
            Button(
                restoreMode == .exactSnapshot ? "Restore Exact Snapshot" : "Restore Backup",
                role: restoreMode == .exactSnapshot ? .destructive : nil
            ) {
                performRestore()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(restoreConfirmationMessage)
        }
        .onAppear {
            if !isUnlocked {
                resetState()
                dismiss()
            } else {
                reloadBackups()
            }
        }
        .onChange(of: isUnlocked) { _, unlocked in
            if !unlocked {
                resetState()
                dismiss()
            }
        }
        .onChange(of: selectedBackup) { _, _ in
            refreshPreview()
        }
        .onChange(of: restoreMode) { _, _ in
            refreshPreview()
        }
        .onDisappear {
            resetState()
        }
    }

    #if os(macOS)
    private var macBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: VKSpace.sm) {
                VaultShieldEmblem(symbol: "clock.arrow.circlepath", size: VKSpace.xxl + VKSpace.sm)
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text("Encrypted Backups")
                        .font(.headline)
                    Text("\(backups.count) local encrypted \(backups.count == 1 ? "snapshot" : "snapshots")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    createBackupNow()
                } label: {
                    Label("Back Up Now", systemImage: "plus.circle")
                }
                .buttonStyle(.bordered)
                .disabled(!isUnlocked)
            }
            .padding(.horizontal, VKSpace.lg)
            .padding(.vertical, VKSpace.md)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: VKSpace.md) {
                    if let statusBanner {
                        successBanner(statusBanner)
                    }

                    backupListSection

                    if let selectedBackup {
                        inspectionSection(for: selectedBackup)
                    }
                }
                .padding(VKSpace.lg)
            }

            Divider()

            HStack {
                Text("Backups stay encrypted on this device with 0600 permissions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, VKSpace.lg)
            .padding(.vertical, VKSpace.sm)
        }
        .frame(
            minWidth: VKLayout.editorMinWidth,
            idealWidth: VKLayout.editorIdealWidth,
            minHeight: VKLayout.menuBarScrollHeight + VKSpace.xxl * 4,
            idealHeight: VKLayout.editorMinHeight
        )
    }
    #else
    private var iosBody: some View {
        NavigationStack {
            List {
                if let statusBanner {
                    Section {
                        successBanner(statusBanner)
                    }
                }

                Section {
                    Button {
                        createBackupNow()
                    } label: {
                        Label("Create Encrypted Backup Now", systemImage: "plus.circle")
                    }
                    .disabled(!isUnlocked)
                }

                Section("Saved Snapshots") {
                    if backups.isEmpty {
                        ContentUnavailableView(
                            "No Backups Yet",
                            systemImage: "clock.arrow.circlepath",
                            description: Text("VaultKeep automatically saves encrypted backups as you edit, or you can create one now.")
                        )
                    } else {
                        ForEach(backups) { backup in
                            backupRowButton(backup)
                        }
                    }
                }

                if let selectedBackup {
                    Section("Restore Preview") {
                        inspectionSection(for: selectedBackup)
                    }
                }
            }
            .navigationTitle("Encrypted Backups")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
    #endif

    @ViewBuilder
    private var backupListSection: some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            VKSectionHeader(title: "Saved Snapshots", systemImage: "externaldrive.badge.timemachine")

            if backups.isEmpty {
                ContentUnavailableView(
                    "No Backups Yet",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("VaultKeep automatically saves encrypted backups as you edit, or you can create one now.")
                )
                .frame(maxWidth: .infinity)
                .padding(.vertical, VKSpace.lg)
                .vkCard()
            } else {
                VStack(spacing: VKSpace.xxs) {
                    ForEach(backups) { backup in
                        backupRowButton(backup)
                    }
                }
                .vkCard(padding: VKSpace.xs)
            }
        }
    }

    private func backupRowButton(_ backup: BackupInfo) -> some View {
        let isSelected = selectedBackup?.id == backup.id
        return Button {
            withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                selectedBackup = backup
            }
        } label: {
            HStack(spacing: VKSpace.sm) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "doc.badge.clock")
                    .font(.callout)
                    .foregroundStyle(isSelected ? accent.accentTextColor : .secondary)

                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text(backup.createdAt.formatted(date: .abbreviated, time: .standard))
                        .font(.body.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                    Text(backup.url.lastPathComponent)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Text(ByteCountFormatter.string(fromByteCount: Int64(backup.byteCount), countStyle: .file))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, VKSpace.sm)
            .padding(.vertical, VKSpace.xs)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: VKRadius.row)
                        .fill(VKSurface.subtle)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .vkHoverFill(cornerRadius: VKRadius.row, isInteractive: !isSelected)
    }

    @ViewBuilder
    private func inspectionSection(for backup: BackupInfo) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Inspect & Restore", systemImage: "arrow.counterclockwise")

            VStack(alignment: .leading, spacing: VKSpace.sm) {
                Picker("Restore mode", selection: $restoreMode) {
                    Text("Merge & Revert").tag(UnlockedVault.RestoreMode.mergeAndRevert)
                    Text("Exact Snapshot").tag(UnlockedVault.RestoreMode.exactSnapshot)
                }
                .pickerStyle(.segmented)

                Text(restoreModeDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let previewError {
                    warningCard(previewError)
                } else if let preview {
                    VStack(spacing: VKSpace.xs) {
                        previewMetricRow("Logins in backup", value: preview.credentialCount)
                        Divider()
                        previewMetricRow("Missing or deleted logins to restore", value: preview.willAddCount)
                        Divider()
                        previewMetricRow("Modified logins to revert", value: preview.willRestoreCount)
                        if restoreMode == .exactSnapshot {
                            Divider()
                            previewMetricRow("Newer local logins to delete", value: preview.willDeleteCount)
                        }
                    }
                    .padding(VKSpace.sm)
                    .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.concentric(outer: VKRadius.md, inset: VKSpace.xs)))

                    warningCard(
                        restoreMode == .exactSnapshot
                        ? "A safety backup of your current vault is saved automatically before restoring. Your current master password is preserved. Newer local logins absent from this snapshot will be deleted across synced devices."
                        : "A safety backup of your current vault is saved automatically before restoring. Your current master password is preserved and newer local logins are kept."
                    )

                    HStack {
                        Spacer()
                        Button(
                            restoreMode == .exactSnapshot ? "Restore Exact Snapshot…" : "Restore Backup…",
                            role: restoreMode == .exactSnapshot ? .destructive : nil
                        ) {
                            showRestoreConfirmation = true
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!isUnlocked || (preview.willAddCount == 0 && preview.willRestoreCount == 0 && preview.willDeleteCount == 0))
                    }
                }
            }
            .vkCard()
        }
    }

    private func previewMetricRow(_ label: String, value: Int) -> some View {
        HStack {
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            Text("\(value)")
                .font(.callout.monospacedDigit().weight(.semibold))
                .foregroundStyle(.primary)
                .contentTransition(.numericText())
                .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: value)
        }
    }

    private func successBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: VKSpace.xs) {
            Image(systemName: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.primary)
            Text(text)
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(VKSpace.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VKSurface.successFill, in: RoundedRectangle(cornerRadius: VKRadius.sm))
    }

    private func warningCard(_ text: String) -> some View {
        HStack(alignment: .top, spacing: VKSpace.xs) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.primary)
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

    private var restoreModeDescription: String {
        switch restoreMode {
        case .mergeAndRevert:
            "Restores deleted logins and reverts changed logins from this snapshot while keeping any newer logins you added afterwards."
        case .exactSnapshot:
            "Makes your vault match this snapshot exactly by also deleting live logins created after the snapshot was taken."
        }
    }

    private var restoreConfirmationTitle: String {
        restoreMode == .exactSnapshot ? "Restore Exact Snapshot?" : "Restore Backup?"
    }

    private var restoreConfirmationMessage: String {
        guard let preview else {
            return "A safety backup of your current vault will be saved before restoring."
        }
        var parts: [String] = []
        if preview.willAddCount > 0 { parts.append("restore \(preview.willAddCount)") }
        if preview.willRestoreCount > 0 { parts.append("revert \(preview.willRestoreCount)") }
        if preview.willDeleteCount > 0 { parts.append("delete \(preview.willDeleteCount)") }
        let actionSummary = parts.isEmpty ? "leave all logins unchanged" : parts.joined(separator: ", ")
        return "This will \(actionSummary). A safety backup of your current vault is saved automatically first, and your current master password remains unchanged."
    }

    private func reloadBackups() {
        do {
            backups = try model.session.listBackups()
            if let current = selectedBackup, !backups.contains(current) {
                selectedBackup = backups.first
            } else if selectedBackup == nil {
                selectedBackup = backups.first
            }
            refreshPreview()
        } catch {
            errorMessage = ErrorText.message(for: error)
        }
    }

    private func refreshPreview() {
        guard isUnlocked, let selectedBackup else {
            preview = nil
            previewError = nil
            return
        }
        do {
            preview = try model.session.previewBackup(at: selectedBackup.url, mode: restoreMode)
            previewError = nil
        } catch {
            preview = nil
            previewError = ErrorText.message(for: error)
        }
    }

    private func createBackupNow() {
        reportingErrors(to: $errorMessage) {
            let url = try model.session.createBackupNow()
            reloadBackups()
            if let created = backups.first(where: { $0.url == url }) {
                selectedBackup = created
            }
            withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                statusBanner = "Created encrypted backup \(url.lastPathComponent)."
            }
        }
    }

    private func performRestore() {
        guard let selectedBackup else { return }
        reportingErrors(to: $errorMessage) {
            let summary = try model.session.restoreBackup(at: selectedBackup.url, mode: restoreMode)
            reloadBackups()
            let message = "Restore complete: \(summary.revivedIDs.count) restored, \(summary.updatedIDs.count) reverted, \(summary.deletedIDs.count) deleted. A safety backup was saved first."
            withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                statusBanner = message
            }
        }
    }

    private func resetState() {
        selectedBackup = nil
        preview = nil
        previewError = nil
        statusBanner = nil
        errorMessage = nil
        showRestoreConfirmation = false
    }
}
