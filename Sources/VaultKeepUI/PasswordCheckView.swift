#if os(macOS)
import SwiftUI
import VaultCore
import VaultPlatform

/// The logins whose password is exposed, reused or weak, and the check for exposed ones, which only starts here.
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
    @FocusState private var isFocused: Bool
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        // Its progress changes often, and is only read where it is shown.
        let checker = model.passwordChecker
        let sections = checker.findings.map(PasswordFinding.sections) ?? []
        let items = sections.flatMap(\.items)
        let current = items.first { $0.id == selection }
        VStack(spacing: 0) {
            VKPageHeader(title: VaultTool.check.title, onBack: onBack) {}
            Group {
                if let findings = checker.findings {
                    if findings.total == 0 {
                        VKMessage(title: "No passwords to check", message: "None of your logins has a password yet.",
                                  systemImage: VaultTool.check.systemImage)
                    } else {
                        PasswordFindingsPage(checker: checker, findings: findings, sections: sections,
                                             selection: selection, onShow: { onShow($0.login.id) }, action: action)
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .vkBelowHeader()
            VKActionBar(actions: current.map { barActions($0.login) } ?? []) {
                VKStatusSwitcher(status: status) {
                    VKBarTitle(title: "Weak and reused passwords are found on this Mac",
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
        .onAppear(perform: checker.open)
        .onDisappear(perform: checker.close)
    }

    private func barActions(_ login: Credential) -> [VKAction] {
        [VKAction(title: "Show Login", systemImage: "key", shortcut: .init(.return, modifiers: [])) { onShow(login.id) },
         action(.edit, login), action(.changePassword, login)].compactMap(\.self)
    }
}

/// A login in one of the lists. One with several problems is in several lists.
struct PasswordFinding: Identifiable {
    enum Problem: Hashable {
        case exposed, reused, weak
    }

    struct ID: Hashable {
        let problem: Problem
        let login: UUID
    }

    let problem: Problem
    let login: Credential
    /// What is known of the password, at the end of the row.
    let detail: String

    var id: ID { ID(problem: problem, login: login.id) }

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
                            PasswordFindingRow(finding: finding, changePassword: action(.changePassword, finding.login),
                                               edit: action(.edit, finding.login))
                        } menu: { finding in
                            Button("Show Login", systemImage: "key") { onShow(finding) }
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
    let changePassword: VKAction?
    let edit: VKAction?

    var body: some View {
        LoginRow(credential: finding.login, accountAlignment: .leading) {} trailing: {
            HStack(spacing: VKSpace.xs) {
                Text(finding.detail)
                    .font(.callout)
                    .fontWeight(.regular)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                HStack(spacing: 0) {
                    if let changePassword {
                        button(changePassword)
                    } else {
                        // So that the words before it end at one edge in all rows.
                        Color.clear.frame(width: VKLayout.iconButton, height: VKLayout.iconButton)
                    }
                    if let edit { button(edit) }
                }
            }
            .padding(.trailing, VKLayout.rowEndPadding(for: VKLayout.iconButton))
        }
    }

    private func button(_ action: VKAction) -> some View {
        VKIconButton(title: action.title, systemImage: action.systemImage, shortcut: action.shortcut, action: action.perform)
    }
}
#endif
