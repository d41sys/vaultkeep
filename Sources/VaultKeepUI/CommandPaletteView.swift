#if os(macOS)
import SwiftUI
import VaultCore
import VaultPlatform

/// Quick actions surfaced in the macOS `⌘K` Command Palette alongside matching logins.
enum CommandPaletteAction: String, CaseIterable, Identifiable {
    case newLogin
    case pasteAndParse
    case devicesAndSync
    case allLogins
    case favorites
    case lockVault

    var id: String { rawValue }

    var title: String {
        switch self {
        case .newLogin: "New Login"
        case .pasteAndParse: "Paste & Parse"
        case .devicesAndSync: "Devices & Sync"
        case .allLogins: "All Logins"
        case .favorites: "Favorites"
        case .lockVault: "Lock Vault"
        }
    }

    var systemImage: String {
        switch self {
        case .newLogin: "plus"
        case .pasteAndParse: "text.bubble"
        case .devicesAndSync: "laptopcomputer.and.iphone"
        case .allLogins: "key.fill"
        case .favorites: "star.fill"
        case .lockVault: "lock"
        }
    }

    var shortcutHint: String? {
        switch self {
        case .newLogin: "⌘N"
        case .pasteAndParse: "⇧⌘P"
        case .lockVault: "⌃⌘L"
        case .devicesAndSync, .allLogins, .favorites: nil
        }
    }

    var keywords: [String] {
        switch self {
        case .newLogin: ["add", "create", "password", "entry"]
        case .pasteAndParse: ["import", "smart", "clipboard", "text"]
        case .devicesAndSync: ["pair", "peer", "sync", "diagnostics"]
        case .allLogins: ["vault", "passwords", "list"]
        case .favorites: ["starred", "pinned"]
        case .lockVault: ["close", "secure", "sign out"]
        }
    }
}

/// Fast keyboard-driven command palette (`⌘K`) for jumping to logins, copying fields, and running vault actions.
///
/// Indexes only non-secret metadata (`displayTitle`, `username`, `urls`/hosts, and `tags`) and never animates
/// search result updates.
struct CommandPaletteView: View {
    private enum Entry: Identifiable {
        case credential(Credential)
        case action(CommandPaletteAction)

        var id: String {
            switch self {
            case .credential(let credential): "credential-\(credential.id.uuidString)"
            case .action(let action): "action-\(action.id)"
            }
        }
    }

    let model: AppModel
    let onSelectCredential: (UUID) -> Void
    let onAction: (CommandPaletteAction) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.vkAccent) private var accent
    @State private var query = ""
    @State private var selectedIndex = 0
    @FocusState private var searchFocused: Bool

    private var matchedCredentials: [Credential] {
        guard model.session.vault != nil else { return [] }
        return QuickCommandMatcher.rank(
            model.credentials,
            query: query,
            primary: \.displayTitle,
            secondary: Self.searchableMetadata(for:),
            boost: { $0.favorite.value ? 120 : 0 }
        )
    }

    private var matchedActions: [CommandPaletteAction] {
        QuickCommandMatcher.rank(
            Array(CommandPaletteAction.allCases),
            query: query,
            primary: \.title,
            secondary: \.keywords
        )
    }

    var body: some View {
        Group {
            if model.session.vault != nil {
                paletteContent
            }
        }
        .privacyCover()
        .onChange(of: model.session.vault == nil, initial: true) { _, isLocked in
            if isLocked { dismiss() }
        }
    }

    private var paletteContent: some View {
        let currentCredentials = matchedCredentials
        let currentActions = matchedActions
        let allEntries = currentCredentials.map(Entry.credential) + currentActions.map(Entry.action)

        return VStack(spacing: 0) {
            searchBar(entries: allEntries)
            Divider()
            resultsList(credentials: currentCredentials, actions: currentActions, entries: allEntries)
            Divider()
            footerBar
        }
        .frame(width: VKLayout.settingsWidth)
        .background(VKSurface.card)
        .onAppear {
            searchFocused = true
            model.session.noteActivity()
        }
        .onChange(of: query) {
            model.session.noteActivity()
            selectedIndex = 0
        }
        .onChange(of: allEntries.count) { _, newCount in
            if newCount == 0 {
                selectedIndex = 0
            } else if selectedIndex >= newCount {
                selectedIndex = newCount - 1
            }
        }
        .onKeyPress(.upArrow) {
            guard !allEntries.isEmpty else { return .ignored }
            selectedIndex = max(0, selectedIndex - 1)
            model.session.noteActivity()
            return .handled
        }
        .onKeyPress(.downArrow) {
            guard !allEntries.isEmpty else { return .ignored }
            selectedIndex = min(allEntries.count - 1, selectedIndex + 1)
            model.session.noteActivity()
            return .handled
        }
        .onKeyPress(.return) {
            activateSelected(in: allEntries)
            return .handled
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
    }

    private func searchBar(entries: [Entry]) -> some View {
        HStack(spacing: VKSpace.xs) {
            Image(systemName: "magnifyingglass")
                .font(.title3)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            TextField("Search logins or actions…", text: $query)
                .textFieldStyle(.plain)
                .font(.title3)
                .focused($searchFocused)
                .onSubmit {
                    activateSelected(in: entries)
                }
                .accessibilityLabel("Command palette search")

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Label("Clear search", systemImage: "xmark.circle.fill")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.secondary)
                        .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .vkHoverFill(cornerRadius: VKRadius.xs)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }

            Button {
                dismiss()
            } label: {
                Text("Esc")
                    .font(.caption.monospaced().weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, VKSpace.xs)
                    .padding(.vertical, VKSpace.xxs)
                    .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.xs))
            }
            .buttonStyle(.plain)
            .help("Close Command Palette (Esc)")
            .accessibilityLabel("Close Command Palette")
        }
        .padding(.horizontal, VKSpace.md)
        .padding(.vertical, VKSpace.sm)
    }

    private func resultsList(
        credentials: [Credential],
        actions: [CommandPaletteAction],
        entries: [Entry]
    ) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                if entries.isEmpty {
                    VStack(spacing: VKSpace.xs) {
                        Image(systemName: "magnifyingglass")
                            .font(.title2)
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                        Text("No matches for “\(query)”")
                            .font(.headline)
                        Text("Search by title, username, website, tag, or action name.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, VKSpace.xxl)
                } else {
                    LazyVStack(alignment: .leading, spacing: VKSpace.xxs) {
                        if !credentials.isEmpty {
                            VKSectionHeader(title: "Logins", systemImage: "key.fill")
                                .padding(.horizontal, VKSpace.xs)
                                .padding(.top, VKSpace.xxs)
                                .padding(.bottom, VKSpace.xxs)

                            ForEach(Array(credentials.enumerated()), id: \.element.id) { index, credential in
                                let entryID = Entry.credential(credential).id
                                credentialRow(credential, index: index)
                                    .id(entryID)
                            }
                        }

                        if !actions.isEmpty {
                            VKSectionHeader(title: "Actions", systemImage: "command")
                                .padding(.horizontal, VKSpace.xs)
                                .padding(.top, credentials.isEmpty ? VKSpace.xxs : VKSpace.sm)
                                .padding(.bottom, VKSpace.xxs)

                            ForEach(Array(actions.enumerated()), id: \.element.id) { offset, action in
                                let entryIndex = credentials.count + offset
                                let entryID = Entry.action(action).id
                                actionRow(action, index: entryIndex)
                                    .id(entryID)
                            }
                        }
                    }
                    .padding(VKSpace.xs)
                }
            }
            .frame(height: VKLayout.menuBarScrollHeight)
            .onChange(of: selectedIndex) { _, newIndex in
                guard entries.indices.contains(newIndex) else { return }
                proxy.scrollTo(entries[newIndex].id)
            }
        }
    }

    private func credentialRow(_ credential: Credential, index: Int) -> some View {
        let isSelected = index == selectedIndex
        let subtitle = credential.username.value.isEmpty ? credential.primaryHost : credential.username.value

        return HStack(spacing: VKSpace.xs) {
            Button {
                selectCredential(credential.id)
            } label: {
                HStack(spacing: VKSpace.sm) {
                    MonogramAvatar(title: credential.displayTitle, seed: credential.avatarSeed, size: .small)

                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        HStack(spacing: VKSpace.xxs) {
                            Text(credential.displayTitle)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if credential.favorite.value {
                                Image(systemName: "star.fill")
                                    .font(.caption2)
                                    .foregroundStyle(accent.accentTextColor)
                                    .accessibilityHidden(true)
                            }
                        }
                        if let subtitle {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: VKSpace.xs)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(credentialAccessibilityLabel(credential, subtitle: subtitle))
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            HStack(spacing: VKSpace.xxs) {
                if !credential.username.value.isEmpty {
                    PaletteCopyButton(label: "username", systemImage: "person") {
                        model.copy(credential.username.value)
                    }
                }
                if !credential.password.value.isEmpty {
                    PaletteCopyButton(label: "password", systemImage: "key") {
                        model.copy(credential.password.value)
                    }
                }
                if let totp = credential.totp {
                    PaletteCopyButton(label: "one-time code", systemImage: "clock") {
                        model.copy(totp.code())
                    }
                }
            }
        }
        .padding(.horizontal, VKSpace.sm)
        .padding(.vertical, VKSpace.xs)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: VKRadius.sm)
                    .fill(VKSurface.subtle)
                    .overlay {
                        RoundedRectangle(cornerRadius: VKRadius.sm)
                            .strokeBorder(VKSurface.hairline, lineWidth: 1)
                    }
            }
        }
        .vkHoverFill(cornerRadius: VKRadius.sm, isInteractive: !isSelected)
    }

    private func actionRow(_ action: CommandPaletteAction, index: Int) -> some View {
        let isSelected = index == selectedIndex

        return Button {
            runAction(action)
        } label: {
            HStack(spacing: VKSpace.sm) {
                Image(systemName: action.systemImage)
                    .font(.callout)
                    .foregroundStyle(isSelected ? accent.accentTextColor : .secondary)
                    .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                    .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.xs))
                    .accessibilityHidden(true)

                Text(action.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)

                Spacer(minLength: VKSpace.xs)

                if let shortcut = action.shortcutHint {
                    Text(shortcut)
                        .font(.caption.monospaced().weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, VKSpace.xs)
                        .padding(.vertical, VKSpace.xxs)
                        .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.xs))
                }
            }
            .padding(.horizontal, VKSpace.sm)
            .padding(.vertical, VKSpace.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: VKRadius.sm)
                    .fill(VKSurface.subtle)
                    .overlay {
                        RoundedRectangle(cornerRadius: VKRadius.sm)
                            .strokeBorder(VKSurface.hairline, lineWidth: 1)
                    }
            }
        }
        .vkHoverFill(cornerRadius: VKRadius.sm, isInteractive: !isSelected)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(action.shortcutHint.map { "\(action.title), \($0)" } ?? action.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var footerBar: some View {
        HStack(spacing: VKSpace.md) {
            Text("↑↓ Navigate")
            Text("↩ Open")
            Text("Esc Close")
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, VKSpace.md)
        .padding(.vertical, VKSpace.xs)
    }

    private func activateSelected(in entries: [Entry]) {
        guard entries.indices.contains(selectedIndex) else { return }
        switch entries[selectedIndex] {
        case .credential(let credential):
            selectCredential(credential.id)
        case .action(let action):
            runAction(action)
        }
    }

    private func selectCredential(_ id: UUID) {
        model.session.noteActivity()
        dismiss()
        onSelectCredential(id)
    }

    private func runAction(_ action: CommandPaletteAction) {
        model.session.noteActivity()
        dismiss()
        onAction(action)
    }

    private func credentialAccessibilityLabel(_ credential: Credential, subtitle: String?) -> String {
        var parts = [credential.displayTitle]
        if let subtitle { parts.append(subtitle) }
        if credential.totp != nil { parts.append("has one-time code") }
        if credential.favorite.value { parts.append("favorite") }
        return parts.joined(separator: ", ")
    }

    /// Returns strictly non-secret metadata for command palette indexing: username, URLs/hosts, and tags.
    private static func searchableMetadata(for credential: Credential) -> [String] {
        var fields: [String] = []
        if !credential.username.value.isEmpty {
            fields.append(credential.username.value)
        }
        for url in credential.urls.value {
            fields.append(url)
            if let host = URLMatcher.site(url)?.host, host != url {
                fields.append(host)
            }
        }
        fields.append(contentsOf: credential.tags.value)
        return fields
    }
}

/// Compact macOS icon copy button styled strictly with DesignSystem tokens.
private struct PaletteCopyButton: View {
    let label: String
    let systemImage: String
    let action: () -> Void

    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.vkAccent) private var accent

    var body: some View {
        Button {
            action()
            withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                copied = true
            }
            resetTask?.cancel()
            resetTask = Task {
                try? await Task.sleep(for: .seconds(1.5))
                if !Task.isCancelled {
                    withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                        copied = false
                    }
                }
            }
        } label: {
            Label(copied ? "Copied \(label)" : "Copy \(label)",
                  systemImage: copied ? "checkmark" : systemImage)
                .labelStyle(.iconOnly)
                .font(.callout)
                .foregroundStyle(copied ? accent.accentTextColor : .secondary)
                .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                .background {
                    if copied {
                        RoundedRectangle(cornerRadius: VKRadius.xs)
                            .fill(VKSurface.successFill)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .vkHoverFill(cornerRadius: VKRadius.xs)
        .help(copied ? "Copied \(label)" : "Copy \(label)")
        .accessibilityLabel("Copy \(label)")
        .onDisappear { resetTask?.cancel() }
    }
}
#endif
