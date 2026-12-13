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
    @Environment(\.openURL) private var openURL
    @Environment(\.vkAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var query = ""
    @State private var selectedID: UUID?
    @State private var arrowNavigationTick = 0
    @State private var copied: String?
    @State private var copiedResetTask: Task<Void, Never>?
    @State private var isUnlocking = false
    @State private var errorMessage: String?
    @FocusState private var searchFocused: Bool

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            switch model.session.state {
            case .unlocked: unlocked
            case .locked: locked
            case .noVault:
                VStack(spacing: VKSpace.sm) {
                    VaultShieldEmblem(symbol: "lock.shield.fill", size: 42)
                    Text("Set up VaultKeep to start saving passwords.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Open VaultKeep") { showMainWindow(openWindow) }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, VKSpace.xs)
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            Divider()
            HStack(spacing: VKSpace.sm) {
                Button {
                    showMainWindow(openWindow)
                } label: {
                    Label("Open VaultKeep", systemImage: "macwindow")
                        .font(.callout)
                }
                Spacer()
                if model.session.vault != nil {
                    Button("Lock") { model.session.lock() }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Button("Quit") { NSApp.terminate(nil) }
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
        }
        .padding(VKSpace.md)
        .frame(width: VKLayout.menuBarWidth)
        .onAppear {
            model.session.clipboard.refreshOwnership()
            if model.session.clipboard.expiresAt == nil {
                copied = nil
            }
        }
        .onDisappear {
            copiedResetTask?.cancel()
            copiedResetTask = nil
        }
        .onChange(of: model.session.vault == nil) { _, isLocked in
            if isLocked {
                query = ""
                selectedID = nil
                copied = nil
                copiedResetTask?.cancel()
                copiedResetTask = nil
            }
        }
        .onChange(of: model.session.clipboard.expiresAt == nil) { _, cleared in
            if cleared && copiedResetTask == nil {
                copied = nil
            }
        }
    }

    private var results: [Credential] {
        let all = model.credentials
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = trimmed.isEmpty ? all.filter(\.favorite.value) : all.filter { $0.matches(trimmed) }
        return Array(matches.prefix(10))
    }

    private func activeCredential(in currentResults: [Credential]) -> Credential? {
        currentResults.first { $0.id == selectedID } ?? currentResults.first
    }

    @ViewBuilder
    private var unlocked: some View {
        let currentResults = results
        let currentIDs = currentResults.map(\.id)

        VStack(alignment: .leading, spacing: VKSpace.sm) {
            HStack(spacing: VKSpace.xs) {
                Image(systemName: "magnifyingglass")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                TextField("Search logins…", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onAppear { searchFocused = true }
                    .onChange(of: query) { model.session.noteActivity() }
                    .onSubmit { copyActivePassword() }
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
            .padding(.horizontal, VKSpace.sm)
            .padding(.vertical, VKSpace.xs)
            .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
            .overlay {
                RoundedRectangle(cornerRadius: VKRadius.sm)
                    .strokeBorder(VKSurface.hairline, lineWidth: 1)
            }

            if currentResults.isEmpty {
                VStack(spacing: VKSpace.xs) {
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
                .padding(.vertical, VKSpace.md)
            } else if currentResults.count <= 6 {
                VStack(spacing: VKSpace.xxs) {
                    ForEach(currentResults) { credential in
                        quickRow(credential, isSelected: credential.id == selectedID)
                    }
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: VKSpace.xxs) {
                            ForEach(currentResults) { credential in
                                quickRow(credential, isSelected: credential.id == selectedID)
                                    .id(credential.id)
                            }
                        }
                    }
                    .frame(height: VKLayout.menuBarScrollHeight)
                    .onChange(of: arrowNavigationTick) { _, _ in
                        guard let id = selectedID else { return }
                        withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                            proxy.scrollTo(id)
                        }
                    }
                }
            }

            clipboardStatusStrip
        }
        .background { keyboardShortcuts }
        .onChange(of: currentIDs, initial: true) { _, ids in
            selectedID = QuickSearchNavigation.reconcileSelection(current: selectedID, in: ids)
        }
        .onKeyPress(.upArrow) {
            moveSelection(by: -1)
        }
        .onKeyPress(.downArrow) {
            moveSelection(by: 1)
        }
        .onKeyPress(.escape) {
            guard !query.isEmpty else { return .ignored }
            query = ""
            model.session.noteActivity()
            return .handled
        }
    }

    @ViewBuilder
    private var clipboardStatusStrip: some View {
        if model.session.clipboard.expiresAt != nil {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if let remaining = model.session.clipboard.remainingSeconds(at: context.date) {
                    clipboardBanner(
                        title: copied.map { "Copied \($0)" } ?? "Secret on clipboard",
                        remainingSeconds: remaining,
                        showClear: true
                    )
                }
            }
        } else if let copied {
            clipboardBanner(
                title: "Copied \(copied)",
                remainingSeconds: nil,
                showClear: model.session.clipboard.hasOwnedContent
            )
        }
    }

    private func clipboardBanner(title: String, remainingSeconds: Int?, showClear: Bool) -> some View {
        HStack(spacing: VKSpace.xs) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.green)
                .lineLimit(1)
            if let remainingSeconds {
                Text("· \(remainingSeconds)s")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText(countsDown: true))
            }
            Spacer(minLength: VKSpace.xxs)
            if showClear {
                Button("Clear") {
                    clearClipboard()
                }
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .foregroundStyle(accent.accentTextColor)
                .help("Clear clipboard now")
            }
        }
        .padding(.horizontal, VKSpace.sm)
        .padding(.vertical, VKSpace.xxs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VKSurface.successFill, in: RoundedRectangle(cornerRadius: VKRadius.xs))
    }

    @ViewBuilder
    private var keyboardShortcuts: some View {
        Group {
            Button("Copy Password") { copyActivePassword() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
            Button("Copy Username") { copyActiveUsername() }
                .keyboardShortcut("c", modifiers: [.command, .option])
            Button("Copy One-Time Code") { copyActiveTOTP() }
                .keyboardShortcut("t", modifiers: .command)
            Button("Open Website") { openActiveWebsite() }
                .keyboardShortcut("o", modifiers: .command)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func quickRow(_ credential: Credential, isSelected: Bool) -> some View {
        HStack(spacing: VKSpace.sm) {
            MonogramAvatar(title: credential.displayTitle, seed: credential.avatarSeed, size: .small)

            VStack(alignment: .leading, spacing: 0) {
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

            Spacer(minLength: VKSpace.xxs)

            HStack(spacing: VKSpace.xxs) {
                if !credential.username.value.isEmpty {
                    Button {
                        selectedID = credential.id
                        copy(credential.username.value, what: "username")
                    } label: {
                        Label("Copy username", systemImage: "person")
                            .labelStyle(.iconOnly)
                            .font(.callout)
                            .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                            .contentShape(Rectangle())
                    }
                    .vkHoverFill(cornerRadius: VKRadius.xs)
                    .help("Copy username (⌥⌘C)")
                }
                if !credential.password.value.isEmpty {
                    Button {
                        selectedID = credential.id
                        copy(credential.password.value, what: "password")
                    } label: {
                        Label("Copy password", systemImage: "key")
                            .labelStyle(.iconOnly)
                            .font(.callout)
                            .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                            .contentShape(Rectangle())
                    }
                    .vkHoverFill(cornerRadius: VKRadius.xs)
                    .help("Copy password (⇧⌘C)")
                }
                if let totp = credential.totp {
                    Button {
                        selectedID = credential.id
                        copy(totp.code(), what: "one-time code")
                    } label: {
                        Label("Copy one-time code", systemImage: "clock")
                            .labelStyle(.iconOnly)
                            .font(.callout)
                            .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                            .contentShape(Rectangle())
                    }
                    .vkHoverFill(cornerRadius: VKRadius.xs)
                    .help("Copy one-time code (⌘T)")
                }
            }
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, VKSpace.xs)
        .padding(.vertical, VKSpace.xxs)
        .background(isSelected ? VKSurface.subtle : VKSurface.card, in: RoundedRectangle(cornerRadius: VKRadius.row))
        .overlay {
            RoundedRectangle(cornerRadius: VKRadius.row)
                .strokeBorder(isSelected ? accent.swatchColor : VKSurface.hairline, lineWidth: isSelected ? 1 : 0.75)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            selectedID = credential.id
            model.session.noteActivity()
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var locked: some View {
        VStack(spacing: VKSpace.sm) {
            VaultShieldEmblem(symbol: "lock.fill", size: 42)
            Text("VaultKeep is locked")
                .font(.headline)
            VStack(spacing: VKSpace.xs) {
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
        .padding(.vertical, VKSpace.xs)
    }

    private func moveSelection(by delta: Int) -> KeyPress.Result {
        let ids = results.map(\.id)
        guard !ids.isEmpty else { return .ignored }
        selectedID = QuickSearchNavigation.move(current: selectedID, in: ids, delta: delta)
        arrowNavigationTick &+= 1
        model.session.noteActivity()
        return .handled
    }

    private func copyActivePassword() {
        guard let active = activeCredential(in: results), !active.password.value.isEmpty else { return }
        copy(active.password.value, what: "password")
    }

    private func copyActiveUsername() {
        guard let active = activeCredential(in: results), !active.username.value.isEmpty else { return }
        copy(active.username.value, what: "username")
    }

    private func copyActiveTOTP() {
        guard let active = activeCredential(in: results), let totp = active.totp else { return }
        copy(totp.code(), what: "one-time code")
    }

    private func openActiveWebsite() {
        guard let active = activeCredential(in: results),
              let url = QuickSearchNavigation.primaryOpenableURL(in: active.urls.value) else { return }
        model.session.noteActivity()
        openURL(url)
    }

    private func clearClipboard() {
        model.session.clipboard.clearIfUnchanged()
        copied = nil
        copiedResetTask?.cancel()
        copiedResetTask = nil
        model.session.noteActivity()
    }

    private func copy(_ value: String, what: String) {
        model.copy(value)
        copied = what
        copiedResetTask?.cancel()
        copiedResetTask = nil
        guard model.session.clipboard.expiresAt == nil else { return }
        copiedResetTask = Task {
            try? await Task.sleep(for: .seconds(2.2))
            if !Task.isCancelled {
                copied = nil
                copiedResetTask = nil
            }
        }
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
                    .padding(VKSpace.xxl)
            }
        }
        .frame(width: VKLayout.createVaultCardWidth)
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
        VStack(alignment: .leading, spacing: VKSpace.md) {
            HStack(spacing: VKSpace.sm) {
                VaultShieldEmblem(symbol: "puzzlepiece.extension.fill", size: 44)
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text("Connect browser extension?")
                        .font(.title3.bold())
                    Text("“\(request.name)” wants to fill and save passwords.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: VKSpace.xs) {
                Text("EXTENSION ID")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                Text(request.clientID)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .vkCard(padding: VKSpace.sm)

            Text("Approve only if you just clicked Connect in the VaultKeep browser extension.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("Deny", role: .cancel) { answer(false) }
                    .keyboardShortcut(.cancelAction)
                Button("Approve") { answer(true) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(VKSpace.lg)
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
        VStack(alignment: .leading, spacing: VKSpace.md) {
            HStack(spacing: VKSpace.sm) {
                MonogramAvatar(title: draft.title.isEmpty ? request.url : draft.title, size: .medium)
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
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

            VStack(alignment: .leading, spacing: VKSpace.sm) {
                TextField("Title", text: $draft.title)
                    .textFieldStyle(.roundedBorder)
                TextField("Username", text: $draft.username)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                RevealableField(title: "Password", text: $draft.password)
                    .textFieldStyle(.roundedBorder)
            }
            .vkCard(padding: VKSpace.md)

            if !request.duplicates.isEmpty {
                VStack(alignment: .leading, spacing: VKSpace.xs) {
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
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(VKSpace.lg)
        .errorAlert($errorMessage)
    }
}
#endif
