#if os(macOS)
import SwiftUI
import VaultCore
import VaultPlatform

// MARK: - SSH Keys & Local Agent Workspace

struct SSHAgentView: View {
    let model: AppModel

    private enum Sheet: String, Identifiable {
        case generate
        case importKey
        var id: String { rawValue }
    }

    @State private var activeSheet: Sheet?
    @State private var pendingDelete: Credential?
    @State private var errorMessage: String?
    @Environment(\.vkAccent) private var accent

    private var sshCredentials: [Credential] {
        model.credentials.filter(SSHKeyCodec.isSSHKeyCredential)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: VKSpace.lg) {
                    agentCard
                    keysSection
                }
                .padding(VKSpace.xl)
                .frame(maxWidth: VKLayout.workspaceMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("SSH Keys & Agent")
        .navigationSubtitle("\(sshCredentials.count) \(sshCredentials.count == 1 ? "key" : "keys")")
        .sheet(item: $activeSheet) { sheet in
            Group {
                switch sheet {
                case .generate:
                    GenerateSSHKeySheet(model: model)
                case .importKey:
                    ImportSSHKeySheet(model: model)
                }
            }
            .privacyCover()
        }
        .confirmationDialog(
            "Delete “\(pendingDelete?.displayTitle ?? "")”?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { credential in
            Button("Delete", role: .destructive) {
                delete(credential)
            }
        } message: { _ in
            Text("This removes the SSH key from this vault and from paired devices.")
        }
        .errorAlert($errorMessage)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: VKSpace.md) {
            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text("SSH Keys & Agent")
                    .font(.title2.bold())
                Text("Store Ed25519 SSH keys in your encrypted vault and approve SSH or Git signing locally.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                activeSheet = .importKey
            } label: {
                Label("Import Key…", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.bordered)

            Button {
                activeSheet = .generate
            } label: {
                Label("Generate Key", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, VKSpace.xl)
        .padding(.vertical, VKSpace.md)
    }

    private var agentCard: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Local SSH Agent", systemImage: "terminal")

            VStack(alignment: .leading, spacing: VKSpace.md) {
                HStack(spacing: VKSpace.md) {
                    Image(systemName: "terminal.fill")
                        .font(.title2)
                        .foregroundStyle(accent.accentTextColor)
                        .frame(width: VKSpace.xxl + VKSpace.sm, height: VKSpace.xxl + VKSpace.sm)
                        .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.row))

                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Text("Local Unix-Socket Agent")
                            .font(.headline)
                        Text("Every signature request prompts for your approval. Keys are never cached after lock.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    statusBadge

                    Toggle("Enable local SSH agent", isOn: Binding(
                        get: { model.sshAgent.isEnabled },
                        set: { enabled in
                            model.sshAgent.setEnabled(enabled)
                            model.session.noteActivity()
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityLabel("Enable local SSH agent")
                }

                if let serverError = model.sshAgent.serverError {
                    HStack(alignment: .top, spacing: VKSpace.xs) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.primary)
                        Text(serverError)
                            .font(.callout)
                            .foregroundStyle(.primary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(VKSpace.sm)
                    .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                    .overlay {
                        RoundedRectangle(cornerRadius: VKRadius.sm)
                            .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
                    }
                }

                VStack(alignment: .leading, spacing: VKSpace.xs) {
                    Text("SHELL CONFIGURATION")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)

                    HStack(spacing: VKSpace.xs) {
                        Text(model.sshAgent.shellExportSnippet)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        CopyFeedbackButton(label: "SSH_AUTH_SOCK snippet") {
                            model.copy(model.sshAgent.shellExportSnippet)
                        }
                    }
                    .padding(.horizontal, VKSpace.sm)
                    .padding(.vertical, VKSpace.xs)
                    .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                    .overlay {
                        RoundedRectangle(cornerRadius: VKRadius.sm)
                            .strokeBorder(VKSurface.hairline, lineWidth: 1)
                    }

                    Text("Add this line to your shell profile (~/.zshrc) or configure IdentityAgent in ~/.ssh/config.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .vkCard(padding: VKSpace.md)
        }
    }

    private var statusBadge: some View {
        let running = model.sshAgent.isRunning
        return HStack(spacing: VKSpace.xxs) {
            Image(systemName: running ? "checkmark.circle.fill" : "pause.circle")
                .font(.caption)
                .foregroundStyle(running ? accent.accentTextColor : .secondary)
            Text(running ? "Running" : "Stopped")
                .font(.caption.weight(.medium))
                .foregroundStyle(running ? .primary : .secondary)
        }
        .padding(.horizontal, VKSpace.sm)
        .padding(.vertical, VKSpace.xxs)
        .background(running ? VKSurface.successFill : VKSurface.subtle, in: Capsule())
        .overlay {
            Capsule().strokeBorder(VKSurface.hairline, lineWidth: 0.75)
        }
    }

    private var keysSection: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Stored SSH Keys", systemImage: "key.horizontal")

            if sshCredentials.isEmpty {
                VStack(spacing: VKSpace.sm) {
                    VaultShieldEmblem(symbol: "key.horizontal.fill", size: 48)
                    Text("No SSH keys yet")
                        .font(.headline)
                    Text("Generate a new Ed25519 key or import an unencrypted OpenSSH private key.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: VKSpace.sm) {
                        Button {
                            activeSheet = .generate
                        } label: {
                            Label("Generate Ed25519 Key", systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            activeSheet = .importKey
                        } label: {
                            Label("Import OpenSSH Key…", systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.top, VKSpace.xxs)
                }
                .frame(maxWidth: .infinity)
                .vkCard(padding: VKSpace.xl)
            } else {
                VStack(spacing: VKSpace.sm) {
                    ForEach(sshCredentials) { credential in
                        sshKeyRow(credential)
                    }
                }
            }
        }
    }

    private func sshKeyRow(_ credential: Credential) -> some View {
        let publicKey = SSHKeyCodec.extractPublicKey(from: credential)

        return VStack(alignment: .leading, spacing: VKSpace.sm) {
            HStack(alignment: .center, spacing: VKSpace.sm) {
                MonogramAvatar(title: credential.displayTitle, seed: credential.avatarSeed, size: .medium)

                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    HStack(spacing: VKSpace.xs) {
                        Text(credential.displayTitle)
                            .font(.headline)
                            .lineLimit(1)
                        TagPill(text: SSHKeyCodec.algorithmEd25519)
                    }
                    if let comment = publicKey?.comment, !comment.isEmpty {
                        Text(comment)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                if let publicKey {
                    CopyActionPill(title: "Copy Public Key", systemImage: "document.on.document") {
                        model.copy(publicKey.authorizedKeysLine)
                    }
                }

                Button(role: .destructive) {
                    pendingDelete = credential
                } label: {
                    Label("Delete SSH key", systemImage: "trash")
                        .labelStyle(.iconOnly)
                        .font(.callout)
                        .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .vkHoverFill(cornerRadius: VKRadius.xs)
                .help("Delete SSH key")
            }

            if let publicKey {
                VStack(alignment: .leading, spacing: VKSpace.xs) {
                    HStack(spacing: VKSpace.xs) {
                        Text("FINGERPRINT")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                        Spacer()
                        CopyFeedbackButton(label: "fingerprint") {
                            model.copy(publicKey.fingerprintSHA256)
                        }
                    }
                    Text(publicKey.fingerprintSHA256)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .foregroundStyle(.primary)

                    Text(publicKey.authorizedKeysLine)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                .padding(VKSpace.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                .overlay {
                    RoundedRectangle(cornerRadius: VKRadius.sm)
                        .strokeBorder(VKSurface.hairline, lineWidth: 0.75)
                }
            }
        }
        .vkCard(padding: VKSpace.md)
    }

    private func delete(_ credential: Credential) {
        reportingErrors(to: $errorMessage) {
            try model.session.delete(credential.id)
        }
    }
}

// MARK: - Generate SSH Key Sheet

private struct GenerateSSHKeySheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var comment = ""
    @State private var notes = ""
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.md) {
            HStack(spacing: VKSpace.sm) {
                VaultShieldEmblem(symbol: "key.horizontal.fill", size: 40)
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text("Generate Ed25519 SSH Key")
                        .font(.title3.bold())
                    Text("Creates a new Ed25519 key pair encrypted inside your vault.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: VKSpace.sm) {
                TextField("Title (e.g. Git Signing or Work Servers)", text: $title)
                    .textFieldStyle(.roundedBorder)
                TextField("Comment (e.g. name@host)", text: $comment)
                    .textFieldStyle(.roundedBorder)
                    .plainTextEntry()
                TextField("Notes (optional)", text: $notes)
                    .textFieldStyle(.roundedBorder)
            }
            .vkCard(padding: VKSpace.md)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Generate & Save") {
                    generateAndSave()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(VKSpace.xl)
        .frame(width: VKLayout.createVaultCardWidth)
        .errorAlert($errorMessage)
    }

    private func generateAndSave() {
        let cleanComment = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let keyPair = try SSHKeyCodec.generateEd25519KeyPair(comment: cleanComment)
            let draft = SSHKeyCodec.makeCredentialDraft(
                title: cleanTitle.isEmpty ? (cleanComment.isEmpty ? "Ed25519 SSH Key" : cleanComment) : cleanTitle,
                keyPair: keyPair,
                notes: notes.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            try model.session.add(draft)
            dismiss()
        } catch let error as SSHKeyError {
            errorMessage = Self.describe(error)
        } catch {
            errorMessage = ErrorText.message(for: error)
        }
    }

    fileprivate static func describe(_ error: SSHKeyError) -> String {
        switch error {
        case .invalidPEM:
            return "That is not a valid OpenSSH private key PEM block."
        case .encryptedKeyUnsupported:
            return "Passphrase-encrypted OpenSSH keys are not supported yet. Remove the passphrase with ssh-keygen -p before importing."
        case .unsupportedKeyType(let type):
            return "Only ssh-ed25519 keys are supported (found \(type))."
        case .mismatchedPublicKey:
            return "The private key's embedded public key does not match its secret seed."
        case .invalidPadding, .trailingData:
            return "The OpenSSH private key has invalid padding or trailing data."
        case .commentContainsNewline:
            return "SSH key comments cannot contain line breaks."
        case .invalidFormat, .invalidPublicKey, .invalidPrivateKey:
            return "The SSH key data is malformed or unsupported."
        }
    }
}

// MARK: - Import SSH Key Sheet

private struct ImportSSHKeySheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var pemText = ""
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.md) {
            HStack(spacing: VKSpace.sm) {
                VaultShieldEmblem(symbol: "square.and.arrow.down.fill", size: 40)
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text("Import OpenSSH Ed25519 Key")
                        .font(.title3.bold())
                    Text("Paste an unencrypted -----BEGIN OPENSSH PRIVATE KEY----- block.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: VKSpace.sm) {
                TextField("Title (optional)", text: $title)
                    .textFieldStyle(.roundedBorder)

                TextEditor(text: $pemText)
                    .font(.caption.monospaced())
                    .frame(height: 150)
                    .padding(VKSpace.xs)
                    .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                    .overlay {
                        RoundedRectangle(cornerRadius: VKRadius.sm)
                            .strokeBorder(VKSurface.hairline, lineWidth: 1)
                    }
            }
            .vkCard(padding: VKSpace.md)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    pemText = ""
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Import Key") {
                    importKey()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(pemText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(VKSpace.xl)
        .frame(width: VKLayout.editorMinWidth)
        .onDisappear {
            pemText = ""
        }
        .errorAlert($errorMessage)
    }

    private func importKey() {
        do {
            let keyPair = try SSHKeyCodec.parsePrivateKeyPEM(pemText)
            let draft = SSHKeyCodec.makeCredentialDraft(
                title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                keyPair: keyPair
            )
            try model.session.add(draft)
            pemText = ""
            dismiss()
        } catch let error as SSHKeyError {
            errorMessage = GenerateSSHKeySheet.describe(error)
        } catch {
            errorMessage = ErrorText.message(for: error)
        }
    }
}

// MARK: - SSH Signing Approval Window

/// Per-use signing approval window presented when a local process asks the SSH agent to sign.
/// Closing the window without clicking Approve denies the request.
public struct SSHApprovalWindowView: View {
    let model: AppModel
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.vkAccent) private var accent

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        Group {
            if let request = model.sshAgent.pendingApproval {
                approvalBody(request)
            } else {
                Text("No SSH signing requests are waiting.")
                    .foregroundStyle(.secondary)
                    .padding(VKSpace.xxl)
            }
        }
        .frame(width: VKLayout.createVaultCardWidth)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: model.sshAgent.pendingApproval == nil, initial: true) { _, isIdle in
            if isIdle {
                dismissWindow(id: MacWindowID.sshApproval)
            }
        }
        .onDisappear {
            if model.sshAgent.pendingApproval != nil {
                model.sshAgent.answerApproval(false)
            }
        }
    }

    private func approvalBody(_ request: SSHAgentCoordinator.PendingApproval) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.md) {
            HStack(spacing: VKSpace.sm) {
                VaultShieldEmblem(symbol: request.purpose.symbolName, size: 44)
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text("Approve SSH signature?")
                        .font(.title3.bold())
                    Text(request.purpose.displayTitle)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(accent.accentTextColor)
                }
            }

            VStack(alignment: .leading, spacing: VKSpace.xs) {
                Text("CALLING PROCESS")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                HStack(spacing: VKSpace.xs) {
                    Text(request.peer.processName)
                        .font(.callout.weight(.semibold))
                    Text("PID \(request.peer.pid)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, VKSpace.xs)
                        .padding(.vertical, VKSpace.xxs / 2)
                        .background(VKSurface.subtle, in: Capsule())
                }
                if let path = request.peer.executablePath {
                    Text(path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .vkCard(padding: VKSpace.sm)

            VStack(alignment: .leading, spacing: VKSpace.xs) {
                Text("SSH KEY")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                Text(request.keyTitle)
                    .font(.callout.weight(.semibold))
                Text(request.fingerprintSHA256)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .vkCard(padding: VKSpace.sm)

            Text("Approve only if you just initiated \(request.purpose.displayTitle.lowercased()) on this Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("Deny", role: .cancel) {
                    model.sshAgent.answerApproval(false)
                }
                .keyboardShortcut(.cancelAction)

                Button("Approve") {
                    model.sshAgent.answerApproval(true)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(VKSpace.xl)
    }
}
#endif
