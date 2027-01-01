#if os(macOS)
import SwiftUI
import VaultCore
import VaultPlatform

extension UserDefaults {
    /// Logins that Password Check does not list for two-factor sign-in: the user keeps their codes elsewhere.
    var codesElsewhere: Set<UUID> {
        get { Set((stringArray(forKey: "VaultKeepCodesElsewhere") ?? []).compactMap(UUID.init)) }
        set { set(newValue.map(\.uuidString).sorted(), forKey: "VaultKeepCodesElsewhere") }
    }
}

/// The logins whose password is exposed, reused or weak, whose website is saved with http, or whose site takes one-time
/// codes that are not used, and the check for exposed passwords, which only starts here.
struct PasswordCheckView: View {
    let model: AppModel
    let status: VKStatus
    let onBack: () -> Void
    /// Shows the login in the search.
    let onShow: (UUID) -> Void
    /// What the main window does with a login. Nil when the login has nothing for the command to work on.
    let action: (LoginCommand, Credential) -> VKAction?
    /// While a sheet covers the page, the keys are not for it.
    let isCovered: Bool

    @State private var selection: PasswordFinding.ID?
    /// Shown before they are changed together.
    @State private var securing: Websites?
    @State private var errorMessage: String?
    @State private var codesElsewhere: Set<UUID> = []
    @Environment(\.openURL) private var openURL
    @FocusState private var isFocused: Bool
    @Environment(\.controlActiveState) private var controlActiveState

    private struct Websites: Identifiable {
        let id = UUID()
        let all: [InsecureWebsite]
    }

    var body: some View {
        // Its progress changes often, and is only read where it is shown.
        let checker = model.passwordChecker
        let all = checker.findings, found = all?.hiding(codesOf: codesElsewhere)
        let sections = found.map(PasswordFinding.sections) ?? []
        let items = sections.flatMap(\.items)
        let current = items.first { $0.id == selection }
        VStack(spacing: 0) {
            let changeable = found?.insecure.map(\.website).filter { !$0.hasPort } ?? []
            VKPageHeader(title: VaultTool.check.title, onBack: onBack) {
                if found?.withoutCode.count != all?.withoutCode.count {
                    Button("Show Hidden") { setCodesElsewhere([]) }
                        .buttonStyle(.vkSecondary)
                        .help("List the logins again whose codes you keep elsewhere")
                }
                if changeable.count > 1 {
                    Button("Use HTTPS for All…") { securing = Websites(all: changeable) }
                        .buttonStyle(.vkSecondary)
                        .help("Shows every address before it is changed")
                }
            }
            Group {
                if let findings = found {
                    if findings.total == 0 {
                        VKMessage(title: "No passwords to check", message: "None of your logins has a password yet.",
                                  systemImage: VaultTool.check.systemImage)
                    } else {
                        PasswordFindingsPage(checker: checker, findings: findings, sections: sections,
                                             selection: selection, onShow: { onShow($0.login.id) }, action: action,
                                             solutions: solutions)
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .vkBelowHeader()
            VKActionBar(actions: current.map(barActions) ?? []) {
                VKStatusSwitcher(status: status) {
                    VKBarTitle(title: "Everything but exposed passwords is found on this Mac",
                               systemImage: VaultTool.check.systemImage)
                }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .focusedOnAppear($isFocused)
        .vkMovesSelection(from: selection, in: items.map(\.id)) {
            selection = $0
            model.session.noteActivity()
        }
        .onChange(of: isCovered) { if !isCovered { isFocused = true } }
        .onChange(of: model.loginCommandRequest) { _, request in
            guard let request, controlActiveState == .key, !isCovered else { return }
            if let current, let action = action(request.command, current.login) { action.perform() } else { NSSound.beep() }
        }
        .sheet(item: $securing, onDismiss: { isFocused = true }) { websites in
            SecureWebsitesView(websites: websites.all) { secure(websites.all) }
                .privacyCover()
        }
        .errorAlert($errorMessage)
        .onAppear {
            codesElsewhere = model.defaults.codesElsewhere
            checker.open()
        }
        .onDisappear(perform: checker.close)
    }

    private func setCodesElsewhere(_ new: Set<UUID>) {
        codesElsewhere = new
        model.defaults.codesElsewhere = new
        model.session.noteActivity()
    }

    private func secure(_ websites: [InsecureWebsite]) {
        save {
            let done = try await model.session.secure(websites)
            if done.count > 0 { offerUndo(done) }
        }
    }

    private func offerUndo(_ done: SecuredWebsites) {
        status.show(done.count == 1 ? "Changed 1 website to HTTPS" : "Changed \(done.count.formatted()) websites to HTTPS") {
            save { try await model.session.undo(done) } failed: { offerUndo(done) }
        }
    }

    private func save(_ change: @escaping @MainActor () async throws -> Void, failed: @escaping @MainActor () -> Void = {}) {
        Task {
            do { try await change() } catch {
                errorMessage = ErrorText.message(for: error)
                failed()
            }
        }
    }

    private func barActions(_ finding: PasswordFinding) -> [VKAction] {
        [VKAction(title: "Show Login", systemImage: "key", shortcut: .init(.return, modifiers: [])) { onShow(finding.login.id) }]
            + finding.buttons(solutions(finding), action).reversed()
    }

    /// What solves the problem of a row, apart from the commands that every login has.
    private func solutions(_ finding: PasswordFinding) -> [VKAction] {
        let login = finding.login
        switch finding.problem {
        case .exposed, .reused, .weak:
            return []
        case .insecure(let website):
            return [VKAction(title: "Use HTTPS", systemImage: "lock") { secure([website]) }]
        case .withoutCode(let site):
            var found: [VKAction] = []
            if let page = site.instructions {
                found.append(VKAction(title: "Open Instructions", systemImage: "questionmark.circle") {
                    model.session.noteActivity()
                    openURL(page)
                })
            }
            found.append(VKAction(title: "I Have It Elsewhere", systemImage: "eye.slash") {
                let before = codesElsewhere
                setCodesElsewhere(before.union([login.id]))
                status.show("Hidden: \(login.title.value)") { setCodesElsewhere(before) }
            })
            return found
        }
    }
}

/// A login in one of the lists. One with several problems is in several lists.
struct PasswordFinding: Identifiable {
    enum Problem: Hashable {
        case exposed, reused, weak
        /// A login can have several.
        case insecure(InsecureWebsite)
        case withoutCode(TwoFactorSite)
    }

    struct ID: Hashable {
        let problem: Problem
        let login: UUID
    }

    let problem: Problem
    let login: Credential
    /// What is known of the password, or the address, at the end of the row.
    let detail: String

    var id: ID { ID(problem: problem, login: login.id) }

    /// The detail of a password is short; an address can have any length.
    var hasAddress: Bool {
        switch problem {
        case .exposed, .reused, .weak: false
        case .insecure, .withoutCode: true
        }
    }

    /// Those at the end of the row: a new password solves what nothing else does.
    func buttons(_ solutions: [VKAction], _ action: (LoginCommand, Credential) -> VKAction?) -> [VKAction] {
        let first = solutions.isEmpty ? [action(.changePassword, login)].compactMap(\.self) : solutions
        return first + [action(.edit, login)].compactMap(\.self)
    }

    /// Logins that share a password stand together, with a line before the next ones.
    static func sections(_ findings: PasswordCheck) -> [VKRowSection<PasswordFinding>] {
        var sections: [VKRowSection<PasswordFinding>] = []
        if !findings.exposed.isEmpty {
            sections.append(VKRowSection(title: "Exposed in known breaches", items: findings.exposed.map {
                PasswordFinding(problem: .exposed, login: $0.login,
                                detail: $0.count == 1 ? "Seen once" : "Seen \($0.count.formatted()) times")
            }))
        }
        for (index, group) in findings.reused.enumerated() {
            sections.append(VKRowSection(title: index == 0 ? "Reused" : nil, items: group.map {
                PasswordFinding(problem: .reused, login: $0, detail: "Same password in \(group.count.formatted()) logins")
            }))
        }
        if !findings.weak.isEmpty {
            sections.append(VKRowSection(title: "Weak", items: findings.weak.map {
                let detail = switch $0.strength.guess {
                case .commonPassword: "Common password"
                case .ownName: "Username or site name"
                case nil: "Too short or simple"
                }
                return PasswordFinding(problem: .weak, login: $0.login, detail: detail)
            }))
        }
        if !findings.insecure.isEmpty {
            sections.append(VKRowSection(title: "Website without a secure connection", items: findings.insecure.map {
                PasswordFinding(problem: .insecure($0.website), login: $0.login, detail: $0.website.address)
            }))
        }
        if !findings.withoutCode.isEmpty {
            sections.append(VKRowSection(title: "Two-factor sign-in available", items: findings.withoutCode.map {
                PasswordFinding(problem: .withoutCode($0.site), login: $0.login, detail: $0.site.domain)
            }))
        }
        return sections
    }
}

private struct PasswordFindingsPage: View {
    let checker: PasswordChecker
    let findings: PasswordCheck
    let sections: [VKRowSection<PasswordFinding>]
    let selection: PasswordFinding.ID?
    let onShow: (PasswordFinding) -> Void
    let action: (LoginCommand, Credential) -> VKAction?
    let solutions: (PasswordFinding) -> [VKAction]

    var body: some View {
        ScrollViewReader { proxy in
            VKPageScroll {
                VStack(spacing: 0) {
                    PasswordCheckStatusView(checker: checker, findings: findings)
                        .id(Edge.top)
                    if !sections.isEmpty {
                        Divider()
                            .padding(VKSpace.inset)
                        VKSelectableRows(sections: sections, selection: selection, onSelect: onShow) { finding, _ in
                            PasswordFindingRow(finding: finding, buttons: finding.buttons(solutions(finding), action))
                        } menu: { finding in
                            Button("Show Login", systemImage: "key") { onShow(finding) }
                            VKActionMenuItems(actions: solutions(finding))
                            VKActionMenuItems(actions: LoginCommand.allCases.compactMap { action($0, finding.login) })
                        }
                    }
                }
                .padding(VKSpace.inset)
                .vkPageWidth()
            }
            .onChange(of: selection) {
                guard let selection else { return }
                if selection == sections.first?.items.first?.id {
                    proxy.scrollTo(Edge.top, anchor: .top)
                } else {
                    proxy.scrollTo(selection)
                }
            }
        }
    }
}

/// How far the check for exposed passwords is, what it sends, and its button; and a message where there is nothing to
/// list. The symbol and the words stand over those of the rows.
private struct PasswordCheckStatusView: View {
    let checker: PasswordChecker
    let findings: PasswordCheck
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let status = PasswordCheckStatus(findings: findings, outdated: checker.outdated, progress: checker.progress,
                                         problem: checker.problem, checkedAt: checker.checkedAt)
        VStack(spacing: 0) {
            question(status)
            if let nothing = status.nothingFound {
                Divider()
                    .padding(VKSpace.inset)
                VKMessage(title: nothing.title, message: nothing.message,
                          systemImage: status.kind == .done ? "checkmark.shield.fill" : VaultTool.check.systemImage)
                    .padding(.top, VKSpace.xxl)
            }
        }
        .onChange(of: status.kind) { announce("\(status.title). \(status.message)") }
    }

    private func question(_ status: PasswordCheckStatus) -> some View {
        HStack(alignment: .top, spacing: VKSpace.xs) {
            symbol(status.kind)
                .frame(width: VKLayout.rowIcon, height: VKLayout.rowIcon)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: VKSpace.sm) {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text(status.title)
                        .font(.headline.monospacedDigit())
                        .contentTransition(.numericText())
                        .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: checker.progress?.checked)
                        .frame(minHeight: VKLayout.rowIcon)
                        .accessibilityAddTraits(.isHeader)
                    Text(status.message)
                    Text(PasswordCheckStatus.disclosure)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                if let progress = checker.progress {
                    ProgressView(value: Double(progress.checked), total: Double(progress.total))
                        // Without the empty space around its line.
                        .frame(height: VKSpace.xs)
                        .accessibilityLabel("Checking passwords")
                }
                if let title = status.buttonTitle {
                    Button(title, action: checker.startCheck)
                        .buttonStyle(.vk(isPrimary: status.kind != .done, fillsWidth: false))
                        .keyboardShortcut("r", modifiers: .command)
                        .help("\(title) (⌘R)")
                } else {
                    Button("Cancel", action: checker.cancel)
                        .buttonStyle(.vkSecondary)
                        .keyboardShortcut(".", modifiers: .command)
                        .help("Cancel the check (⌘.)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(VKSpace.inset)
    }

    @ViewBuilder private func symbol(_ kind: PasswordCheckStatus.Kind) -> some View {
        switch kind {
        case .notChecked, .checking: Image(systemName: VaultTool.check.systemImage).foregroundStyle(.tint)
        case .done where findings.exposed.isEmpty: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .done, .incomplete: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }
}

private struct PasswordFindingRow: View {
    let finding: PasswordFinding
    let buttons: [VKAction]

    var body: some View {
        LoginRow(credential: finding.login, accountAlignment: .leading) {} trailing: {
            HStack(spacing: VKSpace.xs) {
                Text(finding.detail)
                    .font(.callout)
                    .fontWeight(.regular)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: finding.hasAddress ? VKLayout.addressWidth : nil, alignment: .trailing)
                    .fixedSize(horizontal: !finding.hasAddress, vertical: true)
                    .help(finding.hasAddress ? finding.detail : "")
                HStack(spacing: 0) {
                    if buttons.count < 2 {
                        // So that the words before them end at one edge.
                        Color.clear.frame(width: VKLayout.iconButton, height: VKLayout.iconButton)
                    }
                    ForEach(buttons) { action in
                        VKIconButton(title: action.title, systemImage: action.systemImage, shortcut: action.shortcut,
                                     action: action.perform)
                    }
                }
            }
            .padding(.trailing, VKLayout.rowEndPadding(for: VKLayout.iconButton))
        }
    }
}

/// Every address that would change, before it does.
struct SecureWebsitesView: View {
    let websites: [InsecureWebsite]
    let onChange: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            // A list cuts a long footer off after one line.
            Form {
                Section {
                    ForEach(websites, id: \.self) { website in
                        LabeledContent {
                            Text(verbatim: website.secure)
                                .textSelection(.enabled)
                        } label: {
                            Text(verbatim: website.address)
                                .foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        .truncationMode(.middle)
                    }
                } footer: {
                    Text("VaultKeep does not ask the websites whether they support it. If one does not open any more, choose Undo, or edit the login. Chrome does not fill a login with an https address on an http page.")
                        .vkFooter()
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Use HTTPS")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Change \(websites.count.formatted()) Websites") {
                        onChange()
                        dismiss()
                    }
                }
            }
        }
        .frame(width: VKLayout.editorWidth, height: VKLayout.tagsHeight)
    }
}
#endif
