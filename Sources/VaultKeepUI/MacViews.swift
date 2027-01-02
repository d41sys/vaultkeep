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
    public static let codeLink = "code-link"
    public static let passwordGenerator = "password-generator"
}

/// The main window's sizes.
public enum MacWindowSize {
    public static let initial = CGSize(width: 900, height: 580)
    public static let minimum = CGSize(width: 760, height: 500)
}

/// Brings the main window forward, opening one if there is none. There is never a second one: two would share the
/// import sheet and both listen to the menu bar.
@MainActor
public func showMainWindow(_ openWindow: OpenWindowAction) {
    guard NSApp.isHidden else { return showUnhiddenMainWindow(openWindow) }
    NSApp.unhideWithoutActivation()
    Task {
        // A hidden window looks like a closed one until the app is shown again, which takes a moment.
        for _ in 0..<50 where NSApp.isHidden { try? await Task.sleep(for: .milliseconds(20)) }
        showUnhiddenMainWindow(openWindow)
    }
}

@MainActor
private func showUnhiddenMainWindow(_ openWindow: OpenWindowAction) {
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

    /// Opens or brings forward the main window for a menu command that it carries out.
    public func presentsMainWindowRequests(_ model: AppModel) -> some View {
        modifier(MainWindowRequestPresenter(model: model))
    }

    /// Brings the main window and its warning forward when a login from Chrome could not be saved: Chrome is in front
    /// then, and there may be no window.
    public func presentsFailedBrowserSaves(_ model: AppModel) -> some View {
        modifier(FailedBrowserSavePresenter(model: model))
    }
}

struct MainWindowRequestPresenter: ViewModifier {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onChange(of: model.windowRequests.count) { showMainWindow(openWindow) }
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
            .onChange(of: model.browser.pendingAddSite?.id, initial: true) { _, id in
                if id != nil { present() }
            }
            .onChange(of: model.browser.pendingProvider?.id, initial: true) { _, id in
                if id != nil { present() }
            }
            .onChange(of: model.browser.pendingCard?.id, initial: true) { _, id in
                if id != nil { present() }
            }
            .onChange(of: model.browser.pendingSignIn?.id, initial: true) { _, id in
                if id != nil { present() }
            }
            .onChange(of: model.browser.askedAgainCount) { present() }
    }

    private func present() {
        openWindow(id: MacWindowID.browserRequest)
        NSApp.activate()
    }
}

// MARK: Menu bar

/// The menu bar window, and the one over other apps: search and copy while unlocked, unlock while locked. The same rows,
/// highlight and action bar as the main window.
public struct QuickSearchView: View {
    let model: AppModel
    private let isPanel: Bool
    private let givenOpenWindow: OpenWindowAction?
    @Environment(\.openWindow) private var ownOpenWindow
    @State private var query = ""
    @State private var selection: UUID?
    @State private var status = VKStatus()
    @State private var isUnlocking = false
    @State private var errorMessage: String?
    /// As it was when the search opened: a copy must not move the row under the pointer.
    @State private var recent: [UUID] = []
    @FocusState private var searchFocused: Bool

    public init(model: AppModel) {
        self.model = model
        isPanel = false
        givenOpenWindow = nil
    }

    /// For `QuickSearchPanel`, a window of AppKit, where the environment can open no other.
    init(model: AppModel, over openWindow: OpenWindowAction) {
        self.model = model
        isPanel = true
        givenOpenWindow = openWindow
    }

    private var openWindow: OpenWindowAction { givenOpenWindow ?? ownOpenWindow }

    private func openMainWindow() {
        if isPanel { model.quickSearch.close() }
        showMainWindow(openWindow)
    }

    public var body: some View {
        let sections = sections
        let current = current
        VStack(spacing: 0) {
            switch model.session.state {
            case .unlocked: unlocked(sections, current: current)
            case .locked: locked
            case .noVault:
                openApp("Set up VaultKeep to start saving passwords.", symbol: "lock.shield.fill")
            case .unreachable:
                openApp("VaultKeep cannot reach its folder.", symbol: "exclamationmark.shield.fill")
            case .recovery:
                openApp("Your vault file needs recovery.", symbol: "exclamationmark.shield.fill")
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(VKTextColor.danger)
                    .padding(VKSpace.sm)
            }
            SaveNotices(model: model, inset: VKSpace.inset, isCompact: true)
            VKActionBar(actions: current.map(barActions) ?? [], bindsShortcuts: false) {
                VKStatusSwitcher(status: status) { appMenu }
            }
        }
        .frame(width: VKLayout.menuBarWidth)
        // What was searched for says something about the vault too.
        .onChange(of: model.session.vault == nil) {
            query = ""
            errorMessage = nil
            recent = model.recentItems.ids
        }
        .onAppear { recent = model.recentItems.ids }
    }

    private var appMenu: some View {
        Menu {
            Button("Open VaultKeep", systemImage: "macwindow", action: openMainWindow)
            if model.session.vault != nil {
                Button("Lock Vault", systemImage: "lock", action: model.lockVault)
            }
            PasswordGeneratorButton(openWindow)
            Divider()
            Button("Quit VaultKeep", systemImage: "power") { NSApp.terminate(nil) }
        } label: {
            VKBarTitle(title: "VaultKeep", systemImage: "lock.shield.fill")
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(VKBarButtonStyle())
        .fixedSize()
        .help("Open, lock or quit VaultKeep")
    }

    /// What the menu bar shows when only the main window can help.
    private func openApp(_ message: String, symbol: String) -> some View {
        prompt(message, symbol: symbol) {
            Button("Open VaultKeep", action: openMainWindow)
                .buttonStyle(.vk(isPrimary: true, fillsWidth: true))
        }
    }

    private var locked: some View {
        prompt("VaultKeep is locked", symbol: "lock.fill") {
            if model.session.isBiometricUnlockEnabled {
                Button("Unlock with \(Biometry.name)", systemImage: Biometry.symbol, action: unlockWithBiometrics)
                    .buttonStyle(.vk(isPrimary: true, fillsWidth: true))
                    .disabled(isUnlocking)
            }
            Button("Unlock with Master Password…", action: openMainWindow)
                .buttonStyle(.vk(isPrimary: !model.session.isBiometricUnlockEnabled, fillsWidth: true))
        }
    }

    private func prompt(_ message: String, symbol: String, @ViewBuilder buttons: () -> some View) -> some View {
        VStack(spacing: VKSpace.md) {
            VaultShieldEmblem(symbol: symbol, size: 48)
            Text(message)
                .font(.headline)
                .multilineTextAlignment(.center)
            VStack(spacing: VKSpace.xs, content: buttons)
        }
        .padding(VKSpace.lg)
        .frame(maxWidth: .infinity)
    }

    private var current: Credential? {
        let results = sections.flatMap(\.items)
        return results.first { $0.id == selection } ?? results.first
    }

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// At most ten logins, none of them twice.
    private var sections: [VKRowSection<Credential>] {
        let logins = model.credentials
        guard trimmed.isEmpty else {
            return [VKRowSection(title: "Results", items: Array(logins.matching(ItemSearch(trimmed)).prefix(10)))]
        }
        let used = Array(recent.lazy.compactMap { id in logins.first { $0.id == id } }.prefix(5))
        let favorites = logins.filter { login in login.favorite.value && !used.contains { $0.id == login.id } }
        return [VKRowSection(title: "Used Lately", button: ("Clear", "Forget what was used lately", clearRecent), items: used),
                VKRowSection(title: "Favorites", items: Array(favorites.prefix(10 - used.count)))].filter { !$0.items.isEmpty }
    }

    private func clearRecent() {
        model.recentItems.clear()
        recent = []
        selection = nil
        model.session.noteActivity()
    }

    @ViewBuilder
    private func unlocked(_ sections: [VKRowSection<Credential>], current: Credential?) -> some View {
        let results = sections.flatMap(\.items)
        HStack(spacing: VKSpace.xxs) {
            TextField("Search logins…", text: $query)
                .accessibilityLabel("Search logins")
                .textFieldStyle(.plain)
                .font(.title3)
                .focused($searchFocused)
                .focusedOnAppear($searchFocused)
                .onChange(of: query) {
                    selection = nil
                    model.session.noteActivity()
                }
                // `self.current`: the field may keep this closure from before the selection moved.
                .onSubmit { if let current = self.current { barActions(current).first?.perform() } }
                .vkMovesSelection(from: current?.id, in: results.map(\.id)) {
                    selection = $0
                    model.session.noteActivity()
                }
            if !query.isEmpty {
                VKIconButton(title: "Clear search", systemImage: "xmark.circle.fill") { query = "" }
            }
        }
        .padding(.leading, VKSpace.sm)
        .padding(.trailing, VKSpace.inset)
        .frame(height: VKLayout.metadataRowHeight)

        Divider()

        if results.isEmpty {
            VKMessage(title: trimmed.isEmpty ? (model.recentItems.isOn ? "Nothing here yet" : "No favorites yet") : "No matches",
                      message: trimmed.isEmpty ? (model.recentItems.isOn ? "Type to search. Logins you use and your favorites show up here."
                                                                         : "Type to search, or star logins to keep them here.")
                                               : "No login matches “\(trimmed)”.",
                      systemImage: trimmed.isEmpty ? "star" : "magnifyingglass")
        } else {
            let rows = VKSelectableRows(sections: sections,
                                        selection: current?.id, onSelect: {
                                            selection = $0.id
                                            model.session.noteActivity()
                                        }) { credential, isHighlighted in
                LoginRow(credential: credential, accountAlignment: .leading) {} trailing: {
                    // On the highlighted row only; every row has them in its context menu.
                    if isHighlighted { copyButtons(credential) }
                }
            } menu: { credential in
                VKActionMenuItems(actions: copyActions(credential))
            }
            // A scroll view without a fixed height gets none in a menu bar window.
            if results.count <= 6 {
                rows.padding(VKSpace.inset)
            } else {
                VKSelectableList(rows: rows)
                    .frame(height: VKLayout.menuBarScrollHeight)
            }
        }
    }

    private func copyButtons(_ credential: Credential) -> some View {
        HStack(spacing: 0) {
            ForEach(copyActions(credential)) { action in
                VKIconButton(title: action.title, systemImage: action.systemImage, action: action.perform)
            }
        }
        // As far from the end of the row as from its top and bottom.
        .padding(.trailing, VKLayout.rowEndPadding(for: VKLayout.iconButton))
    }

    private func copyActions(_ credential: Credential) -> [VKAction] {
        [LoginCommand.copyMain, .copyName, .copyCode].compactMap { command in
            command.source(in: credential).map { source in
                VKAction(title: command.title(for: credential), systemImage: command.systemImage(for: credential)) {
                    copy(source.value(), source.name, of: credential.id)
                }
            }
        }
    }

    /// Return copies the password, and nothing when there is none.
    private func barActions(_ credential: Credential) -> [VKAction] {
        guard var primary = copyActions(credential).first, !credential.password.value.isEmpty else { return [] }
        primary.shortcut = .init(.return, modifiers: [])
        return [primary]
    }

    private func copy(_ value: String, _ name: String, of id: UUID) {
        if model.copy(value) {
            model.noteUse(of: id)
            guard isPanel else { return status.show("Copied \(name)") }
            announce("Copied \(name)")
            model.quickSearch.close()
        } else {
            // Said here, so the main window must not bring it up later.
            model.errorMessage = nil
            status.show("Could not copy", isFailure: true)
        }
    }

    private func unlockWithBiometrics() {
        isUnlocking = true
        errorMessage = nil
        if isPanel { model.quickSearch.staysOpen = true }
        Task {
            defer {
                isUnlocking = false
                if isPanel { model.quickSearch.staysOpen = false }
            }
            do {
                try await model.session.unlockWithBiometrics(reason: "Unlock your passwords")
            } catch BiometricError.cancelled, VaultSession.SessionError.locked {
                // The user closed the prompt or locked the vault meanwhile; nothing to report.
            } catch {
                let message = ErrorText.message(for: error)
                errorMessage = message
                announce(message)
            }
        }
    }
}

// MARK: Browser requests

/// Asks the user about the Chrome extension's pending association, save, add-site, provider, card or sign-in request. Closing the window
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
                SavePrompt(request: save.request, onCopy: { model.copy($0) },
                           onActivity: { model.session.noteActivity() }) { decision in
                    model.browser.answerSave(save.id, decision)
                    model.session.noteActivity()
                }
                .id(save.window)
                // "Not now", never an answer that lasts.
                .onDisappear { model.browser.answerSave(save.id, .decline) }
            } else if let add = model.browser.pendingAddSite {
                AddSitePrompt(request: add.request, logins: model.credentials,
                              onActivity: { model.session.noteActivity() }) { login in
                    model.browser.answerAddSite(add.id, login: login)
                    model.session.noteActivity()
                }
                .id(add.id)
                .onDisappear { model.browser.answerAddSite(add.id, login: nil) }
            } else if let provider = model.browser.pendingProvider {
                ProviderPrompt(request: provider.request) { answer in
                    model.browser.answerProvider(provider.id, answer)
                    model.session.noteActivity()
                }
                .id(provider.id)
                .onDisappear { model.browser.answerProvider(provider.id, nil) }
            } else if let card = model.browser.pendingCard {
                FillCardPrompt(request: card.request) { decision in
                    model.browser.answerCard(card.id, decision)
                    model.session.noteActivity()
                }
                .id(card.id)
                .onDisappear { model.browser.answerCard(card.id, .decline) }
            } else if let signIn = model.browser.pendingSignIn {
                SignInPrompt(request: signIn.request, onActivity: { model.session.noteActivity() }) { login in
                    model.browser.answerSignIn(signIn.id, login: login)
                    model.session.noteActivity()
                }
                .id(signIn.id)
                .onDisappear { model.browser.answerSignIn(signIn.id, login: nil) }
            } else {
                Text("No browser requests are waiting.")
                    .foregroundStyle(.secondary)
                    .padding(VKSpace.xxl)
            }
        }
        .frame(width: VKLayout.promptWidth)
        .fixedSize(horizontal: false, vertical: true)
        // Closes after an answer and also when a request goes away by itself (e.g. declined because the vault locked).
        .onChange(of: model.browser.pendingAssociation == nil && model.browser.pendingSave == nil
                  && model.browser.pendingAddSite == nil && model.browser.pendingProvider == nil && model.browser.pendingCard == nil
                  && model.browser.pendingSignIn == nil, initial: true) { _, idle in
            if idle { dismissWindow(id: MacWindowID.browserRequest) }
        }
    }
}

struct AssociationPrompt: View {
    let request: BrowserAssociationRequest
    let isAuthenticating: Bool
    let answer: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.md) {
            VKTitleRow(pictureSize: 48) {
                VaultShieldEmblem(symbol: "puzzlepiece.extension.fill", size: 48)
            } words: {
                Text("Connect browser extension?")
                    .font(.title3.bold())
                Text("“\(request.name)” wants to fill and save passwords.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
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
            .padding(VKSpace.sm)
            .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.md))

            Text("Approve only if you just clicked Connect in the VaultKeep browser extension, and its window shows this code.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: VKSpace.xs) {
                Spacer()
                Button("Deny", role: .cancel) { answer(false) }
                    .buttonStyle(.vkSecondary)
                    .keyboardShortcut(.cancelAction)
                // No default button: this window comes to the front while the user may be typing elsewhere.
                Button("Approve") { answer(true) }
                    .buttonStyle(.vkPrimary)
                    .disabled(isAuthenticating)
            }
        }
        .padding(VKSpace.lg)
    }
}

struct SavePrompt: View {
    /// Another one while the prompt is open is the same login, submitted again.
    let request: BrowserSaveRequest
    let onCopy: (String) -> Bool
    let onActivity: () -> Void
    let answer: (BrowserSaveDecision) -> Void
    @State private var form: BrowserSaveForm
    @State private var errorMessage: String?

    init(request: BrowserSaveRequest, onCopy: @escaping (String) -> Bool, onActivity: @escaping () -> Void,
         answer: @escaping (BrowserSaveDecision) -> Void) {
        self.request = request
        self.onCopy = onCopy
        self.onActivity = onActivity
        self.answer = answer
        _form = State(initialValue: BrowserSaveForm(request))
    }

    var body: some View {
        let draft = form.draft
        VStack(alignment: .leading, spacing: VKSpace.md) {
            VKTitleRow(pictureSize: MonogramAvatar.Size.medium.dimension) {
                MonogramAvatar(title: draft.title.isEmpty ? request.url : draft.title,
                               seed: draft.avatarSeed(title: draft.title), size: .medium)
            } words: {
                Text("Save this login?")
                    .font(.title3.bold())
                Text(request.url)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }

            VStack(alignment: .leading, spacing: VKSpace.xs) {
                TextField("Title", text: $form.draft.title)
                    .vkField("Title")
                TextField("Username", text: $form.draft.username)
                    .autocorrectionDisabled()
                    .vkField("Username")
                RevealableField(title: "Password", text: $form.draft.password, onCopy: onCopy)
            }

            if form.hasNewerPassword {
                VKNotice(title: "The page has submitted another password",
                         message: "The field above still holds the one you typed.",
                         actionTitle: "Use the Page's Password", isCompact: true) { form.useNewerPassword() }
            }

            if !form.request.duplicates.isEmpty {
                VStack(alignment: .leading, spacing: VKSpace.inset) {
                    Picker("Or update", selection: $form.updateTarget) {
                        if form.request.preselected == nil {
                            Text("Choose a login").tag(UUID?.none)
                        }
                        ForEach(form.request.duplicates) { credential in
                            Text(label(credential)).tag(UUID?.some(credential.id))
                        }
                    }
                    Text(draft.username.isEmpty
                         ? "The submitted password replaces the selected login's; its old password stays in its history."
                         : "The submitted username and password replace the selected login's; its old password stays in its history.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            // One row, or where it does not hold them all, the ways to save above the ways not to.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: VKSpace.xs) {
                    refusals(fillsWidth: false)
                    Spacer()
                    saves(fillsWidth: false)
                }
                VStack(spacing: VKSpace.xs) {
                    HStack(spacing: VKSpace.xs) { saves(fillsWidth: true) }
                    HStack(spacing: VKSpace.xs) { refusals(fillsWidth: true) }
                }
            }
        }
        .padding(VKSpace.lg)
        .onChange(of: request.id) { form.take(request) }
        .onChange(of: form.draft, onActivity)
        .onChange(of: form.updateTarget, onActivity)
        .errorAlert($errorMessage)
    }

    /// With the address of a login of another host or port, which can have the same title and username.
    private func label(_ credential: Credential) -> String {
        guard credential.belongs(to: form.request.url) != .exact,
              let place = credential.urls.value.lazy.compactMap({ URLMatcher.site($0)?.place }).first
        else { return credential.choiceLabel }
        return "\(credential.choiceLabel) · \(place)"
    }

    @ViewBuilder private func refusals(fillsWidth: Bool) -> some View {
        Group {
            Button("Not now", role: .cancel) { answer(.decline) }
                .keyboardShortcut(.cancelAction)
            if request.offersNever {
                Button("Never for this site") { answer(.never) }
            }
        }
        .buttonStyle(.vk(isPrimary: false, fillsWidth: fillsWidth))
    }

    @ViewBuilder private func saves(fillsWidth: Bool) -> some View {
        Group {
            if let updateTarget = form.updateTarget, !form.request.duplicates.isEmpty {
                Button("Update") {
                    answer(.update(updateTarget, username: form.draft.username, password: form.draft.password))
                }
            }
            // No default button: a page decides when this window appears, and a Return already on its way must
            // not save anything.
            Button("Save as new") {
                reportingErrors(to: $errorMessage) { answer(.save(try form.draft.cleaned())) }
            }
        }
        .buttonStyle(.vk(isPrimary: false, fillsWidth: fillsWidth))
    }
}
#endif
