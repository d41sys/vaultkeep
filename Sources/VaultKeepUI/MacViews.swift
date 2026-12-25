#if os(macOS)
import AppKit
import SwiftUI
import VaultBrowser
import VaultCore
import VaultPlatform

/// Scene ids the Mac app and these views share.
public enum MacWindowID {
    public static let main = "main"
    public static let browserRequest = "browser-request"
}

/// Brings the main window forward, opening one if none is on screen.
@MainActor
public func showMainWindow(_ openWindow: OpenWindowAction) {
    if let window = NSApp.windows.first(where: {
        $0.identifier?.rawValue.hasPrefix(MacWindowID.main) == true && ($0.isVisible || $0.isMiniaturized)
    }) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    } else {
        openWindow(id: MacWindowID.main)
    }
    NSApp.activate()
}

extension View {
    /// Opens the browser request window whenever the Chrome extension asks for something.
    public func presentsBrowserRequests(_ model: AppModel) -> some View {
        modifier(BrowserRequestPresenter(model: model))
    }

    /// Brings the main window and its warning forward when a login from Chrome could not be saved: Chrome is in front
    /// then, and there may be no window.
    public func presentsFailedBrowserSaves(_ model: AppModel) -> some View {
        modifier(FailedBrowserSavePresenter(model: model))
    }
}

struct FailedBrowserSavePresenter: ViewModifier {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onChange(of: model.browser.failedSaveCount) { showMainWindow(openWindow) }
    }
}

struct BrowserRequestPresenter: ViewModifier {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content
            .onChange(of: model.browser.pendingAssociation?.id, initial: true) { _, id in
                if id != nil { present() }
            }
            .onChange(of: model.browser.pendingSave?.id, initial: true) { _, id in
                if id != nil { present() }
            }
    }

    private func present() {
        openWindow(id: MacWindowID.browserRequest)
        NSApp.activate()
    }
}

// MARK: Menu bar

/// The menu bar window: search and copy while unlocked, unlock while locked.
public struct QuickSearchView: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var query = ""
    @State private var copied: String?
    @State private var copiedResetTask: Task<Void, Never>?
    @State private var isUnlocking = false
    @State private var errorMessage: String?
    @FocusState private var searchFocused: Bool

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch model.session.state {
            case .unlocked: unlocked
            case .locked: locked
            case .noVault:
                openApp("Set up VaultKeep to start saving passwords.", symbol: "lock.shield.fill")
            case .recovery:
                openApp("Your vault file needs recovery.", symbol: "exclamationmark.shield.fill")
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if model.hasSaveNotice || model.session.keptDamagedCopy != nil {
                SaveNotices(model: model, isCompact: true)
            }
            Divider()
            HStack(spacing: 12) {
                Button {
                    showMainWindow(openWindow)
                } label: {
                    Label("Open VaultKeep", systemImage: "macwindow")
                        .font(.callout)
                }
                Spacer()
                if model.session.vault != nil {
                    Button("Lock", action: model.lockVault)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Button("Quit") { NSApp.terminate(nil) }
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
        }
        .padding(VKSpace.md - 2)
        .frame(width: VKLayout.menuBarWidth)
    }

    /// What the menu bar shows when only the main window can help.
    private func openApp(_ message: String, symbol: String) -> some View {
        VStack(spacing: 10) {
            VaultShieldEmblem(symbol: symbol, size: 42)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Open VaultKeep") { showMainWindow(openWindow) }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    private var results: [Credential] {
        let all = model.credentials
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = trimmed.isEmpty ? all.filter(\.favorite.value) : all.filter { $0.matches(trimmed) }
        return Array(matches.prefix(10))
    }

    @ViewBuilder
    private var unlocked: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.callout)
                .foregroundStyle(.secondary)
            TextField("Search logins…", text: $query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onAppear { searchFocused = true }
                .onChange(of: query) { model.session.noteActivity() }
                .onSubmit {
                    if let first = self.results.first, !first.password.value.isEmpty {
                        copy(first.password.value, what: "password")
                    }
                }
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, VKSpace.sm - 2)
        .padding(.vertical, VKSpace.xs - 1)
        .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
        .overlay {
            RoundedRectangle(cornerRadius: VKRadius.sm)
                .strokeBorder(VKSurface.hairline, lineWidth: 1)
        }

        let results = results
        if results.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: query.isEmpty ? "star" : "magnifyingglass")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
                Text(query.isEmpty ? "Type to search, or star logins to pin favorites here." : "No matching logins.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
        } else if results.count <= 6 {
            VStack(spacing: 5) {
                ForEach(results) { credential in
                    quickRow(credential)
                }
            }
        } else {
            ScrollView {
                VStack(spacing: 5) {
                    ForEach(results) { credential in
                        quickRow(credential)
                    }
                }
            }
            .frame(height: 320)
        }

        if let copied {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("Copied \(copied)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VKSurface.successFill, in: RoundedRectangle(cornerRadius: VKRadius.xs))
        }
    }

    private func quickRow(_ credential: Credential) -> some View {
        HStack(spacing: 10) {
            MonogramAvatar(title: credential.displayTitle, seed: credential.avatarSeed, size: .small)

            VStack(alignment: .leading, spacing: 1) {
                Text(credential.displayTitle)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                let subtitle = !credential.username.value.isEmpty ? credential.username.value : (credential.primaryHost ?? "")
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                if !credential.username.value.isEmpty {
                    Button {
                        copy(credential.username.value, what: "username")
                    } label: {
                        Label("Copy username", systemImage: "person")
                            .labelStyle(.iconOnly)
                            .font(.callout)
                            .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                            .contentShape(Rectangle())
                    }
                    .vkHoverFill(cornerRadius: VKRadius.xs)
                    .help("Copy username")
                }
                if !credential.password.value.isEmpty {
                    Button {
                        copy(credential.password.value, what: "password")
                    } label: {
                        Label("Copy password", systemImage: "key")
                            .labelStyle(.iconOnly)
                            .font(.callout)
                            .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                            .contentShape(Rectangle())
                    }
                    .vkHoverFill(cornerRadius: VKRadius.xs)
                    .help("Copy password")
                }
                if let totp = credential.totp {
                    Button {
                        copy(totp.code(), what: "one-time code")
                    } label: {
                        Label("Copy one-time code", systemImage: "clock")
                            .labelStyle(.iconOnly)
                            .font(.callout)
                            .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                            .contentShape(Rectangle())
                    }
                    .vkHoverFill(cornerRadius: VKRadius.xs)
                    .help("Copy one-time code")
                }
            }
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, VKSpace.xs)
        .padding(.vertical, VKSpace.xs - 2)
        .background(VKSurface.card, in: RoundedRectangle(cornerRadius: VKRadius.row))
        .overlay {
            RoundedRectangle(cornerRadius: VKRadius.row)
                .strokeBorder(VKSurface.hairline, lineWidth: 0.75)
        }
    }

    @ViewBuilder
    private var locked: some View {
        VStack(spacing: 10) {
            VaultShieldEmblem(symbol: "lock.fill", size: 42)
            Text("VaultKeep is locked")
                .font(.headline)
            VStack(spacing: 8) {
                if model.session.isBiometricUnlockEnabled {
                    Button {
                        unlockWithBiometrics()
                    } label: {
                        Label("Unlock with \(Biometry.name)", systemImage: Biometry.symbol)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isUnlocking)
                }
                Button {
                    showMainWindow(openWindow)
                } label: {
                    Text("Unlock with master password…")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(model.session.isBiometricUnlockEnabled ? AnyPrimitiveButtonStyle(.bordered) : AnyPrimitiveButtonStyle(.borderedProminent))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    private func copy(_ value: String, what: String) {
        model.copy(value)
        copied = what
        copiedResetTask?.cancel()
        copiedResetTask = Task {
            try? await Task.sleep(for: .seconds(2.2))
            if !Task.isCancelled { copied = nil }
        }
    }

    private func unlockWithBiometrics() {
        isUnlocking = true
        errorMessage = nil
        Task {
            defer { isUnlocking = false }
            do {
                try await model.session.unlockWithBiometrics(reason: "Unlock your passwords")
            } catch BiometricError.cancelled, VaultSession.SessionError.locked {
                // The user closed the prompt or locked the vault meanwhile; nothing to report.
            } catch {
                errorMessage = ErrorText.message(for: error)
            }
        }
    }
}

private struct AnyPrimitiveButtonStyle: PrimitiveButtonStyle {
    private let _makeBody: (Configuration) -> AnyView

    init<S: PrimitiveButtonStyle>(_ style: S) {
        _makeBody = { configuration in AnyView(style.makeBody(configuration: configuration)) }
    }

    func makeBody(configuration: Configuration) -> some View {
        _makeBody(configuration)
    }
}

// MARK: Browser requests

/// Asks the user about the Chrome extension's pending association or save request. Closing the window
/// without answering denies or declines it.
public struct BrowserRequestView: View {
    let model: AppModel
    @Environment(\.dismissWindow) private var dismissWindow

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        Group {
            if let association = model.browser.pendingAssociation {
                AssociationPrompt(request: association.request,
                                  isAuthenticating: association.isAuthenticating) { approved in
                    model.browser.answerAssociation(association.id, allow: approved)
                    model.session.noteActivity()
                }
                // By ID, so that closing the window cannot answer a prompt other than the one it showed.
                .id(association.id)
                .onDisappear { model.browser.answerAssociation(association.id, allow: false) }
            } else if let save = model.browser.pendingSave {
                SavePrompt(request: save.request, onCopy: { model.copy($0) }) { decision in
                    model.browser.answerSave(decision)
                    model.session.noteActivity()
                }
                .id(save.id)
            } else {
                Text("No browser requests are waiting.")
                    .foregroundStyle(.secondary)
                    .padding(40)
            }
        }
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        // Closes after an answer and also when a request goes away by itself (e.g. declined because the vault locked).
        .onChange(of: model.browser.pendingAssociation == nil && model.browser.pendingSave == nil,
                  initial: true) { _, idle in
            if idle { dismissWindow(id: MacWindowID.browserRequest) }
        }
        .onDisappear {
            if model.browser.pendingSave != nil { model.browser.answerSave(.decline) }
        }
    }
}

struct AssociationPrompt: View {
    let request: BrowserAssociationRequest
    let isAuthenticating: Bool
    let answer: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                VaultShieldEmblem(symbol: "puzzlepiece.extension.fill", size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Connect browser extension?")
                        .font(.title3.bold())
                    Text("“\(request.name)” wants to fill and save passwords.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Text(verbatim: "\(request.code.prefix(3)) \(request.code.suffix(3))")
                .font(.system(.largeTitle, design: .monospaced, weight: .semibold))
                .frame(maxWidth: .infinity)
                // Read as digits, not as two numbers.
                .accessibilityLabel(Text(verbatim: request.code.map(String.init).joined(separator: " ")))

            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text("Client ID")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text(request.clientID)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .vkCard(padding: 12)

            Text("Approve only if you just clicked Connect in the VaultKeep browser extension, and its window shows this code.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Deny", role: .cancel) { answer(false) }
                    .keyboardShortcut(.cancelAction)
                // No default button: this window comes to the front while the user may be typing elsewhere.
                Button("Approve") { answer(true) }
                    .buttonStyle(.borderedProminent)
                    .disabled(isAuthenticating)
            }
        }
        .padding(22)
    }
}

struct SavePrompt: View {
    let request: BrowserSaveRequest
    let onCopy: (String) -> Void
    let answer: (BrowserSaveDecision) -> Void
    @State private var draft: CredentialDraft
    @State private var updateTarget: UUID?
    @State private var errorMessage: String?

    init(request: BrowserSaveRequest, onCopy: @escaping (String) -> Void,
         answer: @escaping (BrowserSaveDecision) -> Void) {
        self.request = request
        self.onCopy = onCopy
        self.answer = answer
        _draft = State(initialValue: request.draft)
        _updateTarget = State(initialValue: request.preselected)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                MonogramAvatar(title: draft.title.isEmpty ? request.url : draft.title, size: .medium)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Save this login?")
                        .font(.title3.bold())
                    Text(request.url)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                TextField("Title", text: $draft.title)
                    .textFieldStyle(.roundedBorder)
                TextField("Username", text: $draft.username)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                RevealableField(title: "Password", text: $draft.password, onCopy: onCopy)
                    .textFieldStyle(.roundedBorder)
            }
            .vkCard(padding: 14)

            if !request.duplicates.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Picker("Or update", selection: $updateTarget) {
                        if request.preselected == nil {
                            Text("Choose a login").tag(UUID?.none)
                        }
                        ForEach(request.duplicates) { credential in
                            Text(credential.username.value.isEmpty ? credential.displayTitle
                                                                   : "\(credential.displayTitle) · \(credential.username.value)")
                                .tag(UUID?.some(credential.id))
                        }
                    }
                    Text("The submitted username and password replace the selected login's; its old password stays in its history.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Button("Not now", role: .cancel) { answer(.decline) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if let updateTarget, !request.duplicates.isEmpty {
                    Button("Update") { answer(.update(updateTarget, username: draft.username, password: draft.password)) }
                }
                // No default button: a page decides when this window appears, and a Return already on its way must
                // not save anything.
                Button("Save as new") {
                    reportingErrors(to: $errorMessage) { answer(.save(try draft.cleaned())) }
                }
            }
        }
        .padding(22)
        .errorAlert($errorMessage)
    }
}
#endif
