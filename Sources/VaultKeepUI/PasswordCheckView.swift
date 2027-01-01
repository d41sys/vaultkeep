#if os(macOS)
import SwiftUI
import VaultCore
import VaultPlatform

/// The logins whose password is exposed, reused or weak or whose website is saved with http, and the check for exposed
/// passwords, which only starts here.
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
    @FocusState private var isFocused: Bool
    @Environment(\.controlActiveState) private var controlActiveState

    private struct Websites: Identifiable {
        let id = UUID()
        let all: [InsecureWebsite]
    }

    var body: some View {
        // Its progress changes often, and is only read where it is shown.
        let checker = model.passwordChecker
        let sections = checker.findings.map(PasswordFinding.sections) ?? []
        let items = sections.flatMap(\.items)
        let current = items.first { $0.id == selection }
        VStack(spacing: 0) {
            let changeable = checker.findings?.insecure.map(\.website).filter { !$0.hasPort } ?? []
            VKPageHeader(title: VaultTool.check.title, onBack: onBack) {
                if changeable.count > 1 {
                    Button("Use HTTPS for All…") { securing = Websites(all: changeable) }
                        .buttonStyle(.vkSecondary)
                        .help("Shows every address before it is changed")
                }
            }
            Group {
                if let findings = checker.findings {
                    if findings.total == 0 {
                        VKMessage(title: "No passwords to check", message: "None of your logins has a password yet.",
                                  systemImage: VaultTool.check.systemImage)
                    } else {
                        PasswordFindingsPage(checker: checker, findings: findings, sections: sections,
                                             selection: selection, onShow: { onShow($0.login.id) }, action: action,
                                             onSecure: { secure([$0]) })
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .vkBelowHeader()
            VKActionBar(actions: current.map(barActions) ?? []) {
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
        .sheet(item: $securing, onDismiss: { isFocused = true }) { websites in
            SecureWebsitesView(websites: websites.all) { secure(websites.all) }
        }
        .errorAlert($errorMessage)
        .onAppear(perform: checker.open)
        .onDisappear(perform: checker.close)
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
        let login = finding.login
        if let website = finding.website {
            return [VKAction(title: "Show Login", systemImage: "key", shortcut: .init(.return, modifiers: [])) { onShow(login.id) },
                    PasswordFindingRow.secureAction(website) { secure([website]) }, action(.edit, login)].compactMap(\.self)
        }
        return [VKAction(title: "Show Login", systemImage: "key", shortcut: .init(.return, modifiers: [])) { onShow(login.id) },
         action(.edit, login), action(.changePassword, login)].compactMap(\.self)
    }
}

/// A login in one of the lists. One with several problems is in several lists.
struct PasswordFinding: Identifiable {
    enum Problem: Hashable {
        case exposed, reused, weak, insecure
    }

    struct ID: Hashable {
        let problem: Problem
        let login: UUID
        /// A login can have several.
        var address: String?
    }

    let problem: Problem
    let login: Credential
    /// What is known of the password, at the end of the row, or the address.
    let detail: String
    var website: InsecureWebsite?

    var id: ID { ID(problem: problem, login: login.id, address: website?.address) }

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
                PasswordFinding(problem: .insecure, login: $0.login, detail: $0.website.address, website: $0.website)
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
    let onSecure: (InsecureWebsite) -> Void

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
                            PasswordFindingRow(finding: finding, main: finding.website.map { website in
                                PasswordFindingRow.secureAction(website) { onSecure(website) }
                            } ?? action(.changePassword, finding.login), edit: action(.edit, finding.login))
                        } menu: { finding in
                            Button("Show Login", systemImage: "key") { onShow(finding) }
                            if let website = finding.website {
                                Button("Use HTTPS", systemImage: "lock") { onSecure(website) }
                            }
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
    /// What solves the problem.
    let main: VKAction?
    let edit: VKAction?

    static func secureAction(_ website: InsecureWebsite, _ perform: @escaping () -> Void) -> VKAction {
        VKAction(title: "Use HTTPS", systemImage: "lock", perform: perform)
    }

    var body: some View {
        LoginRow(credential: finding.login, accountAlignment: .leading) {} trailing: {
            HStack(spacing: VKSpace.xs) {
                Text(finding.detail)
                    .font(.callout)
                    .fontWeight(.regular)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: finding.website == nil ? nil : VKLayout.addressWidth, alignment: .trailing)
                    .fixedSize(horizontal: finding.website == nil, vertical: true)
                    .help(finding.website?.address ?? "")
                HStack(spacing: 0) {
                    if let main {
                        button(main)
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

/// Every address that would change, before it does.
struct SecureWebsitesView: View {
    let websites: [InsecureWebsite]
    let onChange: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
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
