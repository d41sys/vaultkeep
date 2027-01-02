#if os(macOS)
import SwiftUI
import VaultCore
import VaultPlatform

extension UserDefaults {
    /// The groups the user said are no doubles, each by the ids of its logins.
    var notDoubles: [Set<UUID>] {
        get {
            (array(forKey: "VaultKeepNotDoubles") as? [[String]] ?? []).map { Set($0.compactMap(UUID.init)) }
        }
        set { set(newValue.map { $0.map(\.uuidString).sorted() }, forKey: "VaultKeepNotDoubles") }
    }
}

extension [DoubleLogins] {
    /// Without those the user hid. A group that got another login since is shown again.
    func without(_ hidden: [Set<UUID>]) -> [DoubleLogins] {
        filter { group in !hidden.contains { group.ids.isSubset(of: $0) } }
    }
}

/// The accounts that are saved more than once, to join each into one login.
struct DoubleLoginsView: View {
    let model: AppModel
    let status: VKStatus
    let onBack: () -> Void
    let onShow: (UUID) -> Void
    let isCovered: Bool

    @State private var hidden: [Set<UUID>]
    @State private var selection: UUID?
    @State private var compared: Comparison?
    @State private var problem: String?
    @State private var isSaving = false
    @FocusState private var isFocused: Bool

    private struct Comparison: Identifiable {
        let group: DoubleLogins
        let kept: UUID
        var id: String { group.id }
    }

    init(model: AppModel, status: VKStatus, onBack: @escaping () -> Void, onShow: @escaping (UUID) -> Void, isCovered: Bool) {
        self.model = model
        self.status = status
        self.onBack = onBack
        self.onShow = onShow
        self.isCovered = isCovered
        _hidden = State(initialValue: model.defaults.notDoubles)
    }

    var body: some View {
        let all = DoubleLogins.groups(of: model.credentials)
        let groups = all.without(hidden)
        let logins = groups.flatMap(\.logins)
        let current = logins.first { $0.id == selection }
        VStack(spacing: 0) {
            VKPageHeader(title: VaultTool.doubles.title, onBack: onBack) {
                if groups.count < all.count {
                    Button("Show Hidden") { setHidden([]) }
                        .buttonStyle(.vkSecondary)
                        .help("Show the groups you marked as not double")
                }
            }
            Group {
                if groups.isEmpty {
                    VKMessage(title: "No double logins",
                              message: "No two logins have the same username and website.",
                              systemImage: VaultTool.doubles.systemImage)
                } else {
                    VKSelectableList(rows: rows(groups), isPage: true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .vkBelowHeader()
            VKActionBar(actions: current.map { actions($0, in: groups) } ?? []) {
                VKStatusSwitcher(status: status) {
                    VKBarTitle(title: groups.count == 1 ? "1 account is saved more than once"
                                   : "\(groups.count) accounts are saved more than once",
                               systemImage: VaultTool.doubles.systemImage)
                }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .focusedOnAppear($isFocused)
        .vkMovesSelection(from: selection, in: logins.map(\.id)) {
            selection = $0
            model.session.noteActivity()
        }
        .onChange(of: isCovered || compared != nil) { _, isCovered in if !isCovered { isFocused = true } }
        .onAppear { selection = selection ?? logins.first?.id }
        .sheet(item: $compared) { comparison in
            JoinLoginsView(group: comparison.group, kept: comparison.kept, onActivity: model.session.noteActivity,
                           onHide: { hide(comparison.group) }, onJoin: join)
                .privacyCover()
        }
        .errorAlert($problem)
    }

    private func rows(_ groups: [DoubleLogins]) -> VKSelectableRows<Credential, some View, some View> {
        VKSelectableRows(sections: groups.map { VKRowSection(title: Self.title($0), items: $0.logins) },
                         selection: selection, onSelect: { select($0, in: groups) }) { login, _ in
            LoginRow(credential: login, accountAlignment: .leading) {} trailing: {
                Text("Changed \(login.lastModified.date.formatted(date: .abbreviated, time: .omitted))")
                    .font(.callout)
                    .fontWeight(.regular)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        } menu: { login in
            VKActionMenuItems(actions: actions(login, in: groups))
        }
    }

    /// "ada on github.com". The website is one that they all are for, or the first of them.
    static func title(_ group: DoubleLogins) -> String {
        let hosts = group.logins.flatMap(\.urls.value).compactMap { URLMatcher.site($0)?.host }
        let host = hosts.min { $0.count < $1.count } ?? ""
        let user = group.logins.first?.username.value.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return user.isEmpty ? host : "\(user) on \(host)"
    }

    private func actions(_ login: Credential, in groups: [DoubleLogins]) -> [VKAction] {
        guard let group = groups.first(where: { $0.ids.contains(login.id) }) else { return [] }
        return [
            VKAction(title: "Compare and Join…", systemImage: VaultTool.doubles.systemImage,
                     shortcut: .init(.return, modifiers: [])) { select(login, in: groups) },
            VKAction(title: "Show Login", systemImage: "key", shortcut: .init(.return, modifiers: .command)) { onShow(login.id) },
            VKAction(title: "Not a Double", systemImage: "eye.slash", group: 1) { hide(group) },
        ]
    }

    private func select(_ login: Credential, in groups: [DoubleLogins]) {
        model.session.noteActivity()
        selection = login.id
        guard !isSaving, let group = groups.first(where: { $0.ids.contains(login.id) }) else { return }
        compared = Comparison(group: group, kept: login.id)
    }

    private func setHidden(_ new: [Set<UUID>]) {
        hidden = new
        model.defaults.notDoubles = new
    }

    private func hide(_ group: DoubleLogins) {
        let before = hidden
        setHidden(hidden + [group.ids])
        status.show("Hidden: \(Self.title(group))") { setHidden(before) }
    }

    private func join(_ others: [UUID], into kept: UUID, joiningCodes: Bool) {
        save {
            guard let join = try await model.session.join(others, into: kept, joiningCodes: joiningCodes) else {
                problem = "Nothing was changed: one of these logins is not as it was shown. Compare them again."
                return
            }
            offerUndo(join)
        }
    }

    private func offerUndo(_ join: LoginJoin) {
        status.show("Made \(join.others.count + 1) logins one") {
            save { try await model.session.undo(join) } failed: { offerUndo(join) }
        }
    }

    private func save(_ change: @escaping @MainActor () async throws -> Void, failed: @escaping @MainActor () -> Void = {}) {
        isSaving = true
        Task {
            defer { isSaving = false }
            do { try await change() } catch {
                problem = "Nothing was changed. \(ErrorText.message(for: error))"
                failed()
            }
        }
    }
}

/// The logins of one account side by side, to choose the one that stays.
struct JoinLoginsView: View {
    let group: DoubleLogins
    let onActivity: () -> Void
    let onHide: () -> Void
    let onJoin: (_ others: [UUID], _ kept: UUID, _ joiningCodes: Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var kept: UUID
    @State private var areSecretsShown = false
    @State private var asksAboutCodes = false

    init(group: DoubleLogins, kept: UUID, onActivity: @escaping () -> Void, onHide: @escaping () -> Void,
         onJoin: @escaping (_ others: [UUID], _ kept: UUID, _ joiningCodes: Bool) -> Void) {
        self.group = group
        self.onActivity = onActivity
        self.onHide = onHide
        self.onJoin = onJoin
        _kept = State(initialValue: kept)
    }

    private var others: [Credential] { group.logins.filter { $0.id != kept } }

    var body: some View {
        let rows = ComparedValue.differences(between: group.logins.map(CredentialDraft.init))
        let joined = group.logins.first { $0.id == kept }.map { JoinedLogin(keeping: $0, with: others) }
        VStack(spacing: 0) {
            HStack(spacing: VKSpace.xs) {
                VStack(alignment: .leading, spacing: VKSpace.hair) {
                    Text("Which login stays?")
                        .font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(DoubleLoginsView.title(group))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if rows.contains(where: \.isSecret) {
                    RevealButton(label: "secrets", isRevealed: $areSecretsShown)
                }
            }
            .padding(.leading, VKSpace.lg)
            .padding(.trailing, VKSpace.sm)
            .padding(.vertical, VKSpace.sm)
            Divider()
            ScrollView(group.logins.count > 3 ? [.horizontal, .vertical] : .vertical) {
                VStack(alignment: .leading, spacing: VKSpace.md) {
                    ComparisonTable(columnCount: group.logins.count, rows: rows, areSecretsShown: areSecretsShown,
                                    selection: group.logins.firstIndex { $0.id == kept }) { index in
                        choice(group.logins[index])
                    } accessory: { _ in }
                    if rows.isEmpty {
                        Text("They have the same values.")
                            .foregroundStyle(.secondary)
                    }
                    if let joined { Text(Self.explanation(joined)).foregroundStyle(.secondary) }
                }
                .padding(VKSpace.lg)
            }
            VKActionBar(actions: [
                VKAction(title: "Make One Login", systemImage: VaultTool.doubles.systemImage,
                         shortcut: .init(.return, modifiers: .command)) {
                    if joined?.hasSeveralCodes == true { asksAboutCodes = true } else { join(joiningCodes: false) }
                },
                VKAction(title: "Not a Double", systemImage: "eye.slash") {
                    onHide()
                    dismiss()
                },
                VKAction(title: "Cancel", systemImage: "xmark", shortcut: .cancelAction) { dismiss() },
            ]) {
                VKBarTitle(title: "\(group.logins.count) logins", systemImage: VaultTool.doubles.systemImage)
            }
        }
        .frame(width: VKLayout.comparisonWidth, height: VKLayout.comparisonHeight)
        .onChange(of: areSecretsShown, onActivity)
        .confirmationDialog("These logins have different one-time codes", isPresented: $asksAboutCodes,
                            titleVisibility: .visible) {
            Button("Make One Login") { join(joiningCodes: true) }
        } message: {
            Text("They may be two accounts. If you go on, the code of the login that stays is used, and the secret of the other is kept in a hidden field.")
        }
    }

    private func choice(_ login: Credential) -> some View {
        let isKept = login.id == kept
        return Button {
            onActivity()
            kept = login.id
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: VKSpace.xs) {
                Image(systemName: isKept ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isKept ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                VStack(alignment: .leading, spacing: VKSpace.hair) {
                    Text(login.displayTitle)
                        .fontWeight(.semibold)
                        .lineLimit(2)
                    Text("Changed \(login.lastModified.date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, VKSpace.sm)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Keep \(login.displayTitle)")
        .accessibilityAddTraits(isKept ? .isSelected : [])
    }

    static func explanation(_ joined: JoinedLogin) -> String {
        var sentences = ["It gets the websites, tags, notes and fields of the others, and their passwords as old passwords. The others move to Recently Deleted."]
        for what in joined.leftOut {
            switch what {
            case .address(let url):
                sentences.append("“\(url)” is not added: it is not encrypted, and the login has an encrypted website.")
            case .fields(let count):
                sentences.append("It has no room for \(count == 1 ? "1 field" : "\(count) fields").")
            case .oldPasswords(let count):
                sentences.append("It has no room for \(count == 1 ? "1 password" : "\(count) passwords").")
            default: break
            }
        }
        return sentences.joined(separator: " ")
    }

    private func join(joiningCodes: Bool) {
        onJoin(others.map(\.id), kept, joiningCodes)
        dismiss()
    }
}
#endif
