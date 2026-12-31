#if os(macOS)
import SwiftUI
import VaultCore
import VaultPlatform

extension View {
    /// Opens the window for a set-up link: when one arrives, and again when the vault it waits for unlocks. Apply to
    /// views that are alive whenever the app runs, such as the menu bar label.
    public func presentsCodeLinks(_ model: AppModel) -> some View {
        modifier(CodeLinkPresenter(model: model))
    }
}

private struct CodeLinkPresenter: ViewModifier {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    private struct Wanted: Equatable {
        let link: UUID?
        let isUnlocked: Bool
    }

    func body(content: Content) -> some View {
        let wanted = Wanted(link: model.codeLinks.showsWindow ? model.codeLinks.pending?.id : nil,
                            isUnlocked: model.session.vault != nil)
        content.onChange(of: wanted, initial: true) { _, wanted in
            guard wanted.link != nil else { return }
            openWindow(id: MacWindowID.codeLink)
            NSApp.activate()
        }
    }
}

/// The window for the set-up link the user clicked. Closing it drops the link.
public struct CodeLinkView: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        let links = model.codeLinks
        Group {
            if let pending = links.pending {
                // In a stack, so that unlocking, which swaps what the window shows, is not taken for closing it.
                VStack(spacing: 0) { content(pending) }
                    .id(pending.id)
                    // A lock closes the window too, and keeps the link.
                    .onDisappear { if links.showsWindow { links.cancel(pending.id) } }
            } else {
                Text("No set-up link is waiting.")
                    .foregroundStyle(.secondary)
                    .padding(VKSpace.xxl)
            }
        }
        .frame(width: VKLayout.promptWidth)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: links.showsWindow, initial: true) { _, shows in
            if !shows { dismissWindow(id: MacWindowID.codeLink) }
        }
    }

    @ViewBuilder private func content(_ pending: CodeLinkRequests.Pending) -> some View {
        let cancel = { model.codeLinks.cancel(pending.id) }
        switch pending.content {
        case .failure(let refusal):
            CodeLinkRefusal(refusal: refusal, close: cancel)
        case .success(let code):
            if model.session.vault == nil {
                CodeLinkLocked(cancel: cancel) { showMainWindow(openWindow) }
            } else {
                CodeLinkChoice(model: model, id: pending.id, code: code)
            }
        }
    }
}

/// Carries out what the user chooses in `CodeLinkPrompt`.
private struct CodeLinkChoice: View {
    let model: AppModel
    let id: UUID
    let code: CodeSetup
    @Environment(\.openWindow) private var openWindow
    @State private var replacement: Replacement?
    @State private var errorMessage: String?

    private struct Replacement {
        let login: UUID
        let title: String
        /// The code the question speaks of. Another may arrive by sync while it is open.
        let over: String
    }

    var body: some View {
        CodeLinkPrompt(code: code, logins: model.credentials, onActivity: { model.session.noteActivity() }) { answer in
            switch answer {
            case .cancel: model.codeLinks.cancel(id)
            case .add(let login): carryOut(login) { try model.codeLinks.add(id, to: login) }
            case .addNewLogin: carryOut(nil) { try model.codeLinks.addNewLogin(id) }
            }
        }
        .asksToReplaceACode($replacement) { replacement in
            "“\(replacement.title)” has a one-time code already. If you go on, the old one is lost."
        } replace: { replacement in
            // Once this question is closed: another may follow.
            Task {
                carryOut(replacement.login) {
                    try model.codeLinks.add(id, to: replacement.login, replacing: replacement.over)
                }
            }
        } extra: { _ in }
        .errorAlert($errorMessage)
    }

    private func carryOut(_ login: UUID?, _ save: () throws -> CodeLinkRequests.Outcome) {
        model.session.noteActivity()
        reportingErrors(to: $errorMessage) {
            switch try save() {
            case .saved(_, let isOnDisk):
                // The warning that the file was not written is in the main window.
                if !isOnDisk { showMainWindow(openWindow) }
            case .asksToReplace(let over):
                guard let login = login.flatMap(model.credential) else { return }
                replacement = Replacement(login: login.id, title: login.displayTitle, over: over)
            case .gone:
                break
            }
        }
    }
}
/// The link arrived while the vault is locked, or before there is one.
struct CodeLinkLocked: View {
    let cancel: () -> Void
    let unlock: () -> Void

    var body: some View {
        CodeLinkNotice(symbol: "lock.fill", title: "VaultKeep is locked",
                       message: "Unlock it to set up the one-time code of the link you clicked.") {
            Button("Cancel", role: .cancel, action: cancel)
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.vkSecondary)
            Spacer()
            Button("Unlock VaultKeep…", action: unlock)
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.vkPrimary)
        }
    }
}

struct CodeLinkRefusal: View {
    let refusal: CodeSetup.Refusal
    let close: () -> Void

    var body: some View {
        CodeLinkNotice(symbol: "exclamationmark.triangle.fill", title: "VaultKeep cannot use this link",
                       message: message) {
            Spacer()
            Button("Close", role: .cancel, action: close)
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.vkSecondary)
        }
    }

    private var message: String {
        switch refusal {
        case .notACode: "It does not set up a one-time code."
        case .unreadable: "It is damaged or incomplete."
        case .unsupported: "It asks for an algorithm or a number of digits that VaultKeep cannot make codes with."
        case .counterBased: "It is for counter-based codes. VaultKeep makes only codes that change with time."
        case .transfer:
            "It is a transfer code from Google Authenticator. Use the setup link or QR code from the website instead."
        }
    }
}

/// What the window says when there is no login to choose.
private struct CodeLinkNotice<Buttons: View>: View {
    let symbol: String
    let title: String
    let message: String
    @ViewBuilder let buttons: Buttons

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.md) {
            VKTitleRow(pictureSize: 48) {
                VaultShieldEmblem(symbol: symbol, size: 48)
            } words: {
                Text(title)
                    .font(.title3.bold())
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: VKSpace.xs) { buttons }
        }
        .padding(VKSpace.lg)
    }
}

/// Asks which login gets the code of a set-up link, or whether to make one for it. Nothing is chosen for the user, and
/// no button saves on a bare Return: a web page can open this at any moment.
struct CodeLinkPrompt: View {
    enum Answer {
        case cancel
        case add(UUID)
        case addNewLogin
    }

    let code: CodeSetup
    let logins: [Credential]
    let onActivity: () -> Void
    let answer: (Answer) -> Void
    @State private var query = ""
    @State private var selection: UUID?
    @State private var isNew = false
    @FocusState private var searchFocused: Bool

    /// The list keeps the height of all the logins, up to this many rows, so the window does not move while one types.
    private static let visibleRows = 7

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.md) {
            VKTitleRow(pictureSize: MonogramAvatar.Size.medium.dimension) {
                MonogramAvatar(title: code.newLogin.title, seed: code.newLogin.title, size: .medium)
            } words: {
                Text(isNew ? "Add a new login" : "Set up a one-time code")
                    .font(.title3.bold())
                named("Service", code.shownIssuer)
                named("Account", code.shownAccount)
            }
            if isNew {
                newLogin
            } else {
                choice
            }
        }
        .padding(VKSpace.lg)
    }

    /// One line of what the link says about itself, as plain text.
    private func named(_ label: String, _ name: String?) -> some View {
        Text(verbatim: "\(label): \(name ?? "not named")")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var choice: some View {
        let suggested = logins.suggested(for: code)
        let sections = sections(suggested)
        let chosen = sections.lazy.flatMap(\.items).first { $0.id == selection }

        TextField("Search logins…", text: $query)
            .autocorrectionDisabled()
            .focused($searchFocused)
            .vkField("Search logins")
            .focusedOnAppear($searchFocused)
            // A login that the search hides must not stay chosen.
            .onChange(of: query) {
                selection = nil
                onActivity()
            }
            .vkMovesSelection(from: selection, in: sections.flatMap(\.items).map(\.id)) { select($0) }

        list(sections)
            .frame(height: listHeight(hasSuggestions: !suggested.isEmpty))
            .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.md + VKSpace.inset))

        Text(explanation(chosen: chosen, hasSuggestions: !suggested.isEmpty))
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        HStack(spacing: VKSpace.xs) {
            Button("Cancel", role: .cancel) { answer(.cancel) }
                .keyboardShortcut(.cancelAction)
            Spacer()
            Button("New Login…") { isNew = true }
            // Not a bare Return: one already on its way must not save anything.
            Button("Add Code") { if let chosen { answer(.add(chosen.id)) } }
                .keyboardShortcut(.return, modifiers: .command)
                .help("Add the code to the chosen login (⌘↵)")
                .disabled(chosen == nil)
        }
        .buttonStyle(.vkSecondary)
    }

    @ViewBuilder private var newLogin: some View {
        let login = code.newLogin
        VStack(spacing: 0) {
            VKMetadataRow(label: "Title") { Text(verbatim: login.title) }
            VKRowDivider()
            VKMetadataRow(label: "Username") {
                Text(verbatim: login.username.isEmpty ? "None" : login.username)
                    .foregroundStyle(login.username.isEmpty ? .secondary : .primary)
            }
        }
        .padding(VKSpace.inset)
        .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.md + VKSpace.inset))

        Text("The new login gets the one-time code. You can edit it afterwards.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        HStack(spacing: VKSpace.xs) {
            Button("Back", role: .cancel) { isNew = false }
                .keyboardShortcut(.cancelAction)
            Spacer()
            Button("Add Login") { answer(.addNewLogin) }
                .keyboardShortcut(.return, modifiers: .command)
                .help("Save the new login (⌘↵)")
        }
        .buttonStyle(.vkSecondary)
    }

    /// The logins the code may belong to stand first, until something is searched for.
    private func sections(_ suggested: [Credential]) -> [VKRowSection<Credential>] {
        guard query.isEmpty, !suggested.isEmpty else {
            return [VKRowSection(title: nil, items: logins.matching(SearchQuery(query)))]
        }
        let ids = Set(suggested.map(\.id))
        let others = logins.filter { !ids.contains($0.id) }
        return [VKRowSection(title: "Suggested", items: suggested),
                VKRowSection(title: "Other Logins", items: others)].filter { !$0.items.isEmpty }
    }

    private func listHeight(hasSuggestions: Bool) -> CGFloat {
        let full = CGFloat(Self.visibleRows) * VKLayout.rowHeight
        var height = CGFloat(max(logins.count, 1)) * VKLayout.rowHeight
        if hasSuggestions { height += 2 * VKLayout.sectionTitleHeight + VKSpace.xs }
        return min(height, full) + 2 * VKSpace.inset
    }

    private func explanation(chosen: Credential?, hasSuggestions: Bool) -> String {
        if let chosen, code.newLogin.isOtherCode(than: chosen.totpSecret.value) {
            return "This login has a one-time code already. You will be asked before it is replaced."
        }
        let warning = "Add the code only if you asked a website for it just now."
        if !hasSuggestions && !logins.isEmpty { return "No login matches this link. " + warning }
        return warning
    }

    private func select(_ id: UUID) {
        selection = id
        onActivity()
    }

    @ViewBuilder private func list(_ sections: [VKRowSection<Credential>]) -> some View {
        if sections.allSatisfy(\.items.isEmpty) {
            Text(logins.isEmpty ? "VaultKeep has no logins yet." : "No login matches your search.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VKSelectableList(rows: VKSelectableRows(
                sections: sections, selection: selection, onSelect: { select($0.id) }
            ) { credential, _ in
                LoginRow(credential: credential, accountAlignment: .trailing) {} trailing: {}
            } menu: { _ in EmptyView() })
        }
    }
}
#endif
