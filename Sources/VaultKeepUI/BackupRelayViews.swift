#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers
import VaultCore
import VaultPlatform

struct BackupRelaySection: View {
    let model: AppModel

    private static let retentionChoices = [5, 15, 30]

    @Environment(\.vkAccent) private var accent
    @State private var coordinator = BackupRelayCoordinator()
    @State private var showingFolderPicker = false
    @State private var statusBanner: String?
    @State private var errorMessage: String?

    private var invalidCount: Int {
        coordinator.auditEntries.filter { !$0.isValid }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Encrypted Backup Relay", systemImage: "externaldrive.badge.checkmark")

            VStack(alignment: .leading, spacing: VKSpace.md) {
                Text("Write SHA-256 verified, encrypted .vkbackup snapshots atomically to a local folder, external drive, or mounted volume.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                destinationRow

                Divider()

                retentionAndActionsRow

                if let statusBanner {
                    HStack(spacing: VKSpace.xs) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(accent.accentTextColor)
                        Text(statusBanner)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(VKSpace.sm)
                    .background(VKSurface.successFill, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                }

                if let lastRelayError = coordinator.lastRelayError {
                    HStack(spacing: VKSpace.xs) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(VKSurface.warningBorder)
                        Text(lastRelayError)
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

                if !coordinator.auditEntries.isEmpty {
                    Divider()
                    snapshotsSummary
                }

                if let latest = coordinator.snapshots.first {
                    Divider()
                    remoteUploadHelper(latestSnapshot: latest)
                }
            }
            .vkCard()
        }
        .fileImporter(isPresented: $showingFolderPicker, allowedContentTypes: [.folder]) { result in
            handleFolderSelection(result)
        }
        .errorAlert($errorMessage)
    }

    private var destinationRow: some View {
        HStack(spacing: VKSpace.sm) {
            Image(systemName: coordinator.destinationURL == nil ? "folder" : "folder.fill")
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)

            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text(coordinator.destinationName ?? "No backup folder selected")
                    .font(.headline)
                if let lastDate = coordinator.lastRelayDate {
                    Text("Last relayed \(lastDate.formatted(.relative(presentation: .named)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if coordinator.destinationURL != nil {
                    Text("Ready to relay encrypted snapshots")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Choose a local or mounted directory (symbolic links are rejected)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button(coordinator.destinationURL == nil ? "Choose Folder…" : "Change…") {
                showingFolderPicker = true
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            if coordinator.destinationURL != nil {
                Button("Clear", role: .destructive) {
                    coordinator.clearDestination()
                    statusBanner = nil
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var retentionAndActionsRow: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            HStack(spacing: VKSpace.sm) {
                Picker("Keep newest snapshots", selection: $coordinator.keepLast) {
                    ForEach(Self.retentionChoices, id: \.self) { count in
                        Text("\(count) snapshots").tag(count)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 260, alignment: .leading)

                Spacer()
            }

            HStack(spacing: VKSpace.sm) {
                Button {
                    relayNow()
                } label: {
                    Label(coordinator.isBusy ? "Working…" : "Relay Backup Now",
                          systemImage: "arrow.up.doc.on.clipboard")
                }
                .buttonStyle(.borderedProminent)
                .disabled(coordinator.destinationURL == nil || model.session.vault == nil || coordinator.isBusy)

                Button {
                    verifyAll()
                } label: {
                    Label("Verify All Snapshots", systemImage: "checkmark.shield")
                }
                .buttonStyle(.bordered)
                .disabled(coordinator.destinationURL == nil || coordinator.isBusy)

                Spacer()
            }
        }
    }

    private var snapshotsSummary: some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            HStack {
                Text("Snapshots (\(coordinator.snapshots.count) verified\(invalidCount > 0 ? ", \(invalidCount) failed" : ""))")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
            }

            ForEach(coordinator.auditEntries.prefix(5)) { entry in
                HStack(spacing: VKSpace.xs) {
                    Image(systemName: entry.isValid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(entry.isValid ? accent.accentTextColor : VKSurface.warningBorder)
                        .font(.callout)

                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Text(entry.fileName)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let info = entry.info {
                            Text("\(info.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(ByteCountFormatter.string(fromByteCount: Int64(info.byteCount), countStyle: .file)) · \(info.sha256Hex.prefix(12))")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        } else if let err = entry.errorDescription {
                            Text(err)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()
                }
                .padding(.vertical, VKSpace.xxs)
            }
        }
    }

    private func remoteUploadHelper(latestSnapshot: BackupRelay.SnapshotInfo) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            HStack {
                Text("Remote Upload Command (Copy Only)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("Tool", selection: $coordinator.uploadTool) {
                    ForEach(BackupRelay.UploadTool.allCases) { tool in
                        Text(tool.displayName).tag(tool)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 150)
            }

            TextField("user@server:/backups/vaultkeep/", text: $coordinator.remoteTarget)
                .textFieldStyle(.roundedBorder)
                .font(.callout.monospaced())
                .plainTextEntry()

            let trimmedTarget = coordinator.remoteTarget.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedTarget.isEmpty {
                switch Result(catching: { try coordinator.uploadCommand(for: latestSnapshot) }) {
                case .success(let command):
                    HStack(alignment: .top, spacing: VKSpace.xs) {
                        Text(command)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        CopyFeedbackButton(label: "upload command") {
                            model.copy(command)
                        }
                    }
                    .padding(VKSpace.sm)
                    .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                case .failure(let error):
                    Text(ErrorText.message(for: error))
                        .font(.caption)
                        .foregroundStyle(VKSurface.warningBorder)
                }
            }

            Text("VaultKeep never executes shell commands automatically. Copy and review the command before running it in Terminal.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func handleFolderSelection(_ result: Result<URL, any Error>) {
        switch result {
        case .failure(let error):
            errorMessage = ErrorText.message(for: error)
        case .success(let url):
            do {
                try coordinator.selectDestination(url)
                statusBanner = "Backup folder configured (\(coordinator.snapshots.count) existing verified snapshot\(coordinator.snapshots.count == 1 ? "" : "s"))."
                model.session.noteActivity()
            } catch {
                errorMessage = ErrorText.message(for: error)
            }
        }
    }

    private func relayNow() {
        guard let vault = model.session.vault else { return }
        model.session.noteActivity()
        do {
            let info = try coordinator.relayNow(vault: vault)
            statusBanner = "Relayed and verified \(info.fileName) (SHA-256 \(info.sha256Hex.prefix(12))…)."
        } catch {
            statusBanner = nil
            errorMessage = ErrorText.message(for: error)
        }
    }

    private func verifyAll() {
        model.session.noteActivity()
        do {
            let entries = try coordinator.verifyAllSnapshots()
            let valid = entries.filter(\.isValid).count
            let failed = entries.count - valid
            if entries.isEmpty {
                statusBanner = "No .vkbackup snapshots found in this folder yet."
            } else if failed == 0 {
                statusBanner = "All \(valid) snapshot\(valid == 1 ? "" : "s") passed SHA-256 and vault header verification."
            } else {
                statusBanner = nil
                errorMessage = "\(failed) of \(entries.count) snapshot\(entries.count == 1 ? "" : "s") failed verification."
            }
        } catch {
            statusBanner = nil
            errorMessage = ErrorText.message(for: error)
        }
    }
}
#endif
