#if os(macOS)
import SwiftUI
import VaultCore

/// A login with a one-time code, or with a secret that no code can be made from.
struct LoginCode: Identifiable {
    let login: Credential
    /// Nil when the secret cannot be used.
    let totp: TOTP?

    var id: UUID { login.id }

    /// Favorites first, then the other logins, each by title. Logins whose secret cannot be used come last. A search
    /// gives one list with the best matches first.
    static func sections(_ items: [Credential], search: String) -> [VKRowSection<LoginCode>] {
        let query = ItemSearch(search)
        let codes = items.filter { !$0.totpSecret.value.isEmpty && !$0.archived.value }.matching(query)
            .map { LoginCode(login: $0, totp: $0.totp) }
        let usable = codes.filter { $0.totp != nil }
        let favorites = query.isEmpty ? usable.filter(\.login.favorite.value) : []
        let others = query.isEmpty ? usable.filter { !$0.login.favorite.value } : usable
        return [
            VKRowSection(title: "Favorites", items: favorites),
            VKRowSection(title: query.isEmpty ? favorites.isEmpty ? nil : "Other Logins" : "Results", items: others),
            VKRowSection(title: "No Code Can Be Made", items: codes.filter { $0.totp == nil }),
        ].filter { !$0.items.isEmpty }
    }
}

/// Every one-time code of the vault, running. Return or a click copies one.
struct CodesView: View {
    let model: AppModel
    let status: VKStatus
    let onBack: () -> Void
    /// Shows the login in the search.
    let onShow: (UUID) -> Void
    /// What the main window does with a login. Nil when the login has nothing for the command to work on.
    let action: (LoginCommand, Credential) -> VKAction?
    /// While a sheet covers the page, the keys are not for it.
    let isCovered: Bool

    @State private var search = ""
    @State private var selection: UUID?
    @FocusState private var isSearchFocused: Bool
    @Environment(\.controlActiveState) private var controlActiveState

    private var sections: [VKRowSection<LoginCode>] { LoginCode.sections(model.items, search: search) }

    var body: some View {
        let sections = sections
        let codes = sections.flatMap(\.items)
        let current = current(in: codes)
        VStack(spacing: 0) {
            header(codes, current: current)
            Group {
                if codes.isEmpty {
                    if search.isEmpty {
                        VKMessage(title: "No one-time codes",
                                  message: "When a website sets up two-factor authentication, edit its login and add the code there.",
                                  systemImage: VaultTool.codes.systemImage)
                    } else {
                        VKMessage(title: "No matches", message: "No login with a one-time code matches “\(search)”.",
                                  systemImage: "magnifyingglass")
                    }
                } else {
                    LoginCodeList(sections: sections, selection: current?.id, actions: actions) { code in
                        select(code.id)
                        if code.totp != nil { copy(code.id) }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .vkBelowHeader()
            VKActionBar(actions: current.map(actions) ?? [], bindsShortcuts: false) {
                VKStatusSwitcher(status: status) {
                    VKBarTitle(title: VaultTool.codes.title, systemImage: VaultTool.codes.systemImage)
                }
            }
        }
        .background { showButton }
        .focusedOnAppear($isSearchFocused)
        .onChange(of: isCovered) { if !isCovered { isSearchFocused = true } }
        .onChange(of: search) { model.session.noteActivity() }
        .onChange(of: model.loginCommandRequest) { _, request in
            guard let request, controlActiveState == .key, !isCovered else { return }
            if let current, let action = action(request.command, current.login) { action.perform() } else { NSSound.beep() }
        }
    }

    private func header(_ codes: [LoginCode], current: LoginCode?) -> some View {
        VKHeader {
            VKIconButton(title: "Back", systemImage: "chevron.left", shortcut: .cancelAction, action: onBack)
                .keyboardShortcut(search.isEmpty ? .cancelAction : nil)
            TextField("Search one-time codes…", text: Binding(get: { search }, set: {
                guard $0 != search else { return }
                search = $0
                selection = nil
            }))
            .accessibilityLabel("Search one-time codes")
            .textFieldStyle(.plain)
            .font(.title3)
            .focused($isSearchFocused)
            // Computed again: the field may keep this closure from before the selection moved.
            .onSubmit { if let current = self.current(in: self.sections.flatMap(\.items)) { actions(current).first?.perform() } }
            .vkMovesSelection(from: current?.id, in: codes.map(\.id), select: select)
            .onKeyPress(.escape) {
                guard !search.isEmpty else { return .ignored }
                clearSearch()
                return .handled
            }
            if !search.isEmpty {
                VKIconButton(title: "Clear search", systemImage: "xmark.circle.fill", shortcut: .cancelAction,
                             action: clearSearch)
            }
        }
    }

    /// Command-Return, also while the search field has the keyboard.
    private var showButton: some View {
        Button("Show Login") { if let current = current(in: sections.flatMap(\.items)) { onShow(current.id) } }
            .keyboardShortcut(.return, modifiers: .command)
            .opacity(0)
            .accessibilityHidden(true)
    }

    /// The first until the user moves. Once the selected one is gone nothing is, so that Return does not copy the code of
    /// another.
    private func current(in codes: [LoginCode]) -> LoginCode? {
        guard let selection else { return codes.first }
        return codes.first { $0.id == selection }
    }

    private func select(_ id: UUID) {
        model.session.noteActivity()
        selection = id
        isSearchFocused = true
    }

    private func clearSearch() {
        search = ""
        selection = nil
        isSearchFocused = true
    }

    /// The first is what Return does.
    private func actions(_ code: LoginCode) -> [VKAction] {
        let id = code.id
        let show = VKAction(title: "Show Login", systemImage: "key",
                            shortcut: .init(.return, modifiers: code.totp == nil ? [] : .command)) { onShow(id) }
        guard code.totp != nil else { return [show] }
        return [VKAction(title: LoginCommand.copyCode.title(for: code.login), systemImage: LoginCommand.copyCode.systemImage,
                         shortcut: .init(.return, modifiers: [])) { copy(id) }, show]
    }

    /// The code the login has now: the row may be older.
    private func copy(_ id: UUID) {
        guard let login = model.credential(id), !login.isInTrash, let totp = login.totp else { return }
        guard model.copy(totp.code()) else { return status.clear() }
        model.noteUse(of: id)
        status.show("Copied code of “\(login.displayTitle)”")
    }
}

/// The list itself, apart from the model, so that it only shows what it is given.
struct LoginCodeList: View {
    let sections: [VKRowSection<LoginCode>]
    let selection: UUID?
    let actions: (LoginCode) -> [VKAction]
    let onSelect: (LoginCode) -> Void
    /// Stops the clock, for a picture.
    var fixedDate: Date?

    var body: some View {
        VKSelectableList(rows: VKSelectableRows(sections: sections, selection: selection, onSelect: onSelect) { code, _ in
            LoginCodeRow(code: code)
        } menu: { code in
            VKActionMenuItems(actions: actions(code))
        }, isPage: true)
        .modifier(CodeClock(fixedDate: fixedDate))
    }
}

/// One clock for every row of a list.
private struct CodeClock: ViewModifier {
    let fixedDate: Date?

    func body(content: Content) -> some View {
        TimelineView(TOTP.clock) { context in
            content.environment(\.codeDate, fixedDate ?? context.date)
        }
    }
}

private struct CodeDateKey: EnvironmentKey {
    static let defaultValue = Date.distantPast
}

private extension EnvironmentValues {
    var codeDate: Date {
        get { self[CodeDateKey.self] }
        set { self[CodeDateKey.self] = newValue }
    }
}

private struct LoginCodeRow: View {
    let code: LoginCode
    @Environment(\.codeDate) private var date
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        LoginRow(credential: code.login, accountAlignment: .leading) {} trailing: {
            if let totp = code.totp {
                running(totp)
            } else {
                Label("The saved secret cannot be used", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(VKTextColor.warning)
                    .padding(.trailing, VKSpace.xs)
            }
        }
    }

    private func running(_ totp: TOTP) -> some View {
        let remaining = totp.remaining(at: date), now = totp.code(at: date)
        let isEnding = remaining <= TOTP.endingSeconds
        return HStack(spacing: VKSpace.sm) {
            if isEnding {
                HStack(spacing: VKSpace.xxs) {
                    Text("Next")
                    Text(groupedCode(totp.code(at: date.addingTimeInterval(Double(remaining)))))
                        .monospaced()
                }
                .font(.callout)
                .fontWeight(.regular)
                .foregroundStyle(.secondary)
                .transition(.opacity)
                .accessibilityHidden(true)
            }
            Text(groupedCode(now))
                .font(.body.monospaced().weight(.semibold))
                .foregroundStyle(isEnding ? VKTextColor.danger : Color.primary)
                .contentTransition(.numericText())
                .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: now)
                // Digit by digit, and without the seconds: those would be read all the time.
                .accessibilityLabel("Code \(now.map(String.init).joined(separator: " "))")
            TOTPCountdown(remaining: remaining, period: totp.period)
                .accessibilityHidden(true)
        }
        .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: isEnding)
        .fixedSize()
        .padding(.trailing, VKSpace.xs)
    }
}
#endif
