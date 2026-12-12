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
                Text("Set up VaultKeep to start saving passwords.")
                Button("Open VaultKeep") { showMainWindow(openWindow) }
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            Divider()
            HStack {
                Button("Open VaultKeep") { showMainWindow(openWindow) }
                Spacer()
                if model.session.vault != nil {
                    Button("Lock") { model.session.lock() }
                }
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless)
        }
        .padding(12)
        .frame(width: 360)
    }

    private var results: [Credential] {
        let all = model.credentials
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = trimmed.isEmpty ? all.filter(\.favorite.value) : all.filter { $0.matches(trimmed) }
        return Array(matches.prefix(10))
    }

    @ViewBuilder
    private var unlocked: some View {
        TextField("Search logins", text: $query)
            .textFieldStyle(.roundedBorder)
            .focused($searchFocused)
            .onAppear { searchFocused = true }
            .onChange(of: query) { model.session.noteActivity() }
            .onSubmit {
                if let first = self.results.first, !first.password.value.isEmpty {
                    copy(first.password.value, what: "password")
                }
            }
        let results = results
        if results.isEmpty {
            Text(query.isEmpty ? "Type to search, or mark logins as favorites to list them here." : "No matching logins.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if results.count <= 6 {
            VStack(spacing: 6) {
                ForEach(results) { credential in
                    quickRow(credential)
                }
            }
        } else {
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(results) { credential in
                        quickRow(credential)
                    }
                }
            }
            .frame(height: 320)
        }
        if let copied {
            Label("Copied \(copied)", systemImage: "checkmark")
                .font(.caption)
                .foregroundStyle(.green)
        }
    }

    private func quickRow(_ credential: Credential) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(credential.displayTitle).lineLimit(1)
                if !credential.username.value.isEmpty {
                    Text(credential.username.value)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if !credential.username.value.isEmpty {
                Button {
                    copy(credential.username.value, what: "username")
                } label: {
                    Image(systemName: "person")
                }
                .help("Copy username")
            }
            if !credential.password.value.isEmpty {
                Button {
                    copy(credential.password.value, what: "password")
                } label: {
                    Image(systemName: "key")
                }
                .help("Copy password")
            }
            if let totp = credential.totp {
                Button {
                    copy(totp.code(), what: "one-time code")
                } label: {
                    Image(systemName: "clock")
                }
                .help("Copy one-time code")
            }
        }
        .buttonStyle(.borderless)
        .padding(6)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private var locked: some View {
        Label("VaultKeep is locked", systemImage: "lock.fill")
            .font(.headline)
        if model.session.isBiometricUnlockEnabled {
            Button {
                unlockWithBiometrics()
            } label: {
                Label("Unlock with \(Biometry.name)", systemImage: Biometry.symbol)
            }
            .disabled(isUnlocking)
        }
        Button("Unlock with master password…") { showMainWindow(openWindow) }
    }

    private func copy(_ value: String, what: String) {
        model.copy(value)
        copied = what
    }

    private func unlockWithBiometrics() {
        isUnlocking = true
        errorMessage = nil
        Task {
            defer { isUnlocking = false }
            do {
                try await model.session.unlockWithBiometrics(reason: "Unlock your passwords")
            } catch BiometricError.cancelled {
                // The user closed the prompt; nothing to report.
            } catch {
                errorMessage = ErrorText.message(for: error)
            }
        }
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
                AssociationPrompt(request: association.request) { approved in
                    model.browser.answerAssociation(approved)
                    model.session.noteActivity()
                }
            } else if let save = model.browser.pendingSave {
                SavePrompt(request: save.request) { decision in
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
            if model.browser.pendingAssociation != nil { model.browser.answerAssociation(false) }
            if model.browser.pendingSave != nil { model.browser.answerSave(.decline) }
        }
    }
}

struct AssociationPrompt: View {
    let request: BrowserAssociationRequest
    let answer: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Connect a browser extension?", systemImage: "puzzlepiece.extension.fill")
                .font(.title2.bold())
            Text("“\(request.name)” wants to fill and save passwords from VaultKeep.")
            Text("Approve only if you just clicked Connect in the VaultKeep extension. Extension ID: \(request.clientID)")
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            HStack {
                Spacer()
                Button("Deny", role: .cancel) { answer(false) }
                    .keyboardShortcut(.cancelAction)
                Button("Approve") { answer(true) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }
}

struct SavePrompt: View {
    let request: BrowserSaveRequest
    let answer: (BrowserSaveDecision) -> Void
    @State private var draft: CredentialDraft
    @State private var updateTarget: UUID?
    @State private var errorMessage: String?

    init(request: BrowserSaveRequest, answer: @escaping (BrowserSaveDecision) -> Void) {
        self.request = request
        self.answer = answer
        _draft = State(initialValue: request.draft)
        _updateTarget = State(initialValue: request.duplicates.first?.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Save this login?", systemImage: "key.fill")
                .font(.title2.bold())
            Text(request.url)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .textSelection(.enabled)
            Form {
                TextField("Title", text: $draft.title)
                TextField("Username", text: $draft.username)
                    .autocorrectionDisabled()
                RevealableField(title: "Password", text: $draft.password)
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            if !request.duplicates.isEmpty {
                Picker("Or update", selection: $updateTarget) {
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
            HStack {
                Button("Not now", role: .cancel) { answer(.decline) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if let updateTarget, !request.duplicates.isEmpty {
                    Button("Update") { answer(.update(updateTarget, username: draft.username, password: draft.password)) }
                }
                Button("Save as new") {
                    reportingErrors(to: $errorMessage) { answer(.save(try draft.cleaned())) }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .errorAlert($errorMessage)
    }
}
#endif
