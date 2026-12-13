import SwiftUI
import VaultCore
import VaultPlatform

// MARK: - Main Window Architecture

struct MainView: View {
    let model: AppModel

    #if os(macOS)
    private enum SidebarItem: Hashable {
        case allLogins
        case favorites
        case paste
        case devices
        case tag(String)
    }

    private enum EditorTarget: Identifiable {
        case new
        case edit(Credential)

        var id: String {
            switch self {
            case .new: "new"
            case .edit(let credential): credential.id.uuidString
            }
        }
    }

    @State private var sidebarSelection: SidebarItem? = .allLogins
    @State private var selectedCredentialID: UUID?
    @State private var search = ""
    @State private var editor: EditorTarget?
    @State private var showCommandPalette = false
    @State private var pendingDelete: Credential?
    @State private var errorMessage: String?
    @FocusState private var searchFocused: Bool

    private var activeSelectedCredential: Credential? {
        guard model.session.vault != nil else { return nil }
        guard sidebarSelection != .paste && sidebarSelection != .devices else { return nil }
        guard let selectedCredentialID else { return nil }
        return model.credential(selectedCredentialID)
    }

    private var allTags: [String] {
        Set(model.credentials.flatMap(\.tags.value))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var favoritesCount: Int {
        model.credentials.filter(\.favorite.value).count
    }

    private func tagCount(_ tag: String) -> Int {
        model.credentials.filter { $0.tags.value.contains(tag) }.count
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $sidebarSelection) {
                Section("Vault") {
                    sidebarRow("All Logins", systemImage: "key.fill", count: model.credentials.count)
                        .tag(SidebarItem.allLogins)
                    sidebarRow("Favorites", systemImage: "star.fill", iconColor: .yellow, count: favoritesCount)
                        .tag(SidebarItem.favorites)
                }

                Section("Tools") {
                    sidebarRow("Paste & Parse", systemImage: "text.bubble.fill")
                        .tag(SidebarItem.paste)
                    sidebarRow("Devices & Sync", systemImage: "laptopcomputer.and.iphone",
                               count: model.sync.pairedDevices.isEmpty ? nil : model.sync.pairedDevices.count)
                        .tag(SidebarItem.devices)
                }

                if !allTags.isEmpty {
                    Section("Tags") {
                        ForEach(allTags, id: \.self) { tag in
                            sidebarRow(tag, systemImage: "tag", count: tagCount(tag))
                                .tag(SidebarItem.tag(tag))
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: VKLayout.sidebarMin, ideal: VKLayout.sidebarIdeal, max: VKLayout.sidebarMax)
        } detail: {
            Group {
                switch sidebarSelection ?? .allLogins {
                case .allLogins:
                    macVaultWorkspace(filterTitle: "All Logins", filter: .all)
                case .favorites:
                    macVaultWorkspace(filterTitle: "Favorites", filter: .favorites)
                case .tag(let tag):
                    macVaultWorkspace(filterTitle: tag, filter: .tag(tag))
                case .paste:
                    PasteChatView(model: model)
                case .devices:
                    DevicesView(model: model)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New Login", systemImage: "plus") {
                    editor = .new
                }
                .help("Create a new login (⌘N)")
            }
            ToolbarItem(placement: .automatic) {
                Button("Lock Vault", systemImage: "lock") {
                    model.session.lock()
                }
                .help("Lock the vault (⌃⌘L)")
            }
        }
        .onChange(of: model.newLoginRequestCount) {
            editor = .new
        }
        .onChange(of: model.focusSearchRequestCount) {
            if sidebarSelection == .paste || sidebarSelection == .devices {
                sidebarSelection = .allLogins
            }
            searchFocused = true
        }
        .onChange(of: model.openPasteRequestCount) {
            sidebarSelection = .paste
        }
        .onChange(of: model.commandPaletteRequestCount) {
            guard model.session.vault != nil else { return }
            showCommandPalette = true
        }
        .onChange(of: model.copyPasswordRequestCount) {
            guard let credential = activeSelectedCredential, !credential.password.value.isEmpty else { return }
            model.copy(credential.password.value)
        }
        .onChange(of: model.copyUsernameRequestCount) {
            guard let credential = activeSelectedCredential, !credential.username.value.isEmpty else { return }
            model.copy(credential.username.value)
        }
        .onChange(of: model.copyTOTPRequestCount) {
            guard let credential = activeSelectedCredential, let totp = credential.totp else { return }
            model.copy(totp.code())
        }
        .onChange(of: model.session.vault == nil) { _, isLocked in
            if isLocked { showCommandPalette = false }
        }
        .onChange(of: sidebarSelection) { _, newValue in
            model.session.noteActivity()
            if case .tag(let tag) = newValue, !allTags.contains(tag) {
                sidebarSelection = .allLogins
            }
        }
        .onChange(of: allTags) { _, tags in
            if case .tag(let tag) = sidebarSelection, !tags.contains(tag) {
                sidebarSelection = .allLogins
            }
        }
        .sheet(item: $editor) { target in
            Group {
                switch target {
                case .new:
                    CredentialEditorView(model: model, existing: nil) { id in
                        selectedCredentialID = id
                        if sidebarSelection == .paste || sidebarSelection == .devices {
                            sidebarSelection = .allLogins
                        }
                    }
                case .edit(let credential):
                    CredentialEditorView(model: model, existing: credential) { id in
                        selectedCredentialID = id
                    }
                }
            }
            .privacyCover()
        }
        .sheet(isPresented: $showCommandPalette) {
            CommandPaletteView(model: model, onSelectCredential: { id in
                if sidebarSelection == .paste || sidebarSelection == .devices {
                    sidebarSelection = .allLogins
                } else if case .favorites = sidebarSelection, model.credential(id)?.favorite.value != true {
                    sidebarSelection = .allLogins
                } else if case .tag(let tag) = sidebarSelection, model.credential(id)?.tags.value.contains(tag) != true {
                    sidebarSelection = .allLogins
                }
                search = ""
                selectedCredentialID = id
            }, onAction: { action in
                switch action {
                case .newLogin:
                    editor = .new
                case .pasteAndParse:
                    sidebarSelection = .paste
                case .devicesAndSync:
                    sidebarSelection = .devices
                case .allLogins:
                    sidebarSelection = .allLogins
                case .favorites:
                    sidebarSelection = .favorites
                case .lockVault:
                    model.session.lock()
                }
            })
            .privacyCover()
        }
        .confirmationDialog("Delete “\(pendingDelete?.displayTitle ?? "")”?",
                            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible, presenting: pendingDelete) { credential in
            Button("Delete", role: .destructive) { delete(credential) }
        } message: { _ in
            Text("The login is also removed from your paired devices.")
        }
        .errorAlert($errorMessage)
    }

    private enum VaultFilter {
        case all
        case favorites
        case tag(String)
    }

    private func filteredCredentials(for filter: VaultFilter) -> [Credential] {
        model.credentials.filter { credential in
            let matchesFilter: Bool
            switch filter {
            case .all: matchesFilter = true
            case .favorites: matchesFilter = credential.favorite.value
            case .tag(let tag): matchesFilter = credential.tags.value.contains(tag)
            }
            return matchesFilter && credential.matches(search)
        }
    }

    private func sidebarRow(_ title: String, systemImage: String, iconColor: Color? = nil, count: Int? = nil) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(iconColor ?? .secondary)
                .frame(width: 18)
            Text(title)
                .lineLimit(1)
            Spacer()
            if let count {
                Text("\(count)")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(VKSurface.subtle, in: Capsule())
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(count.map { "\(title), \($0)" } ?? title)
    }

    private func macVaultWorkspace(filterTitle: String, filter: VaultFilter) -> some View {
        let items = filteredCredentials(for: filter)
        return HStack(spacing: 0) {
            // Middle column: searchable credentials list
            VStack(spacing: 0) {
                HStack(spacing: VKSpace.xs - 2) {
                    Image(systemName: "magnifyingglass")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    TextField("Search logins…", text: $search)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .onChange(of: search) { model.session.noteActivity() }
                    if !search.isEmpty {
                        Button("Clear search", systemImage: "xmark.circle.fill") {
                            search = ""
                        }
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.secondary)
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.horizontal, VKSpace.sm - 2)
                .padding(.vertical, VKSpace.xs - 2)
                .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                .overlay {
                    RoundedRectangle(cornerRadius: VKRadius.sm)
                        .strokeBorder(VKSurface.hairline, lineWidth: 1)
                }
                .padding(.horizontal, VKSpace.md - 2)
                .padding(.vertical, VKSpace.sm)

                Divider()

                if items.isEmpty {
                    listEmptyState(filter: filter)
                } else {
                    let favorites = items.filter(\.favorite.value)
                    let others = items.filter { !$0.favorite.value }
                    List(selection: $selectedCredentialID) {
                        if case .all = filter, !favorites.isEmpty {
                            Section("Favorites") {
                                ForEach(favorites) { macCredentialRow($0) }
                            }
                            if !others.isEmpty {
                                Section("Logins") {
                                    ForEach(others) { macCredentialRow($0) }
                                }
                            }
                        } else {
                            ForEach(items) { macCredentialRow($0) }
                        }
                    }
                    .listStyle(.inset)
                    .onChange(of: selectedCredentialID) { model.session.noteActivity() }
                }
            }
            .frame(minWidth: VKLayout.listMin, idealWidth: VKLayout.listIdeal, maxWidth: VKLayout.listMax)
            .layoutPriority(1)

            Divider()

            // Right column: credential detail
            Group {
                if let selectedCredentialID, model.credential(selectedCredentialID) != nil {
                    CredentialDetailView(model: model, id: selectedCredentialID) {
                        self.selectedCredentialID = nil
                    }
                    .id(selectedCredentialID)
                } else {
                    VStack(spacing: 14) {
                        Image(systemName: "key.viewfinder")
                            .font(.system(size: 40, weight: .light))
                            .foregroundStyle(.tertiary)
                        VStack(spacing: 4) {
                            Text("No login selected")
                                .font(.title3.weight(.semibold))
                            Text("Select a login from the list, or press ⌘N to add a new one.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        if model.credentials.isEmpty {
                            HStack(spacing: 10) {
                                Button {
                                    editor = .new
                                } label: {
                                    Label("Add login", systemImage: "plus")
                                }
                                .buttonStyle(.borderedProminent)
                                Button {
                                    sidebarSelection = .paste
                                } label: {
                                    Label("Paste & Parse", systemImage: "text.bubble")
                                }
                                .buttonStyle(.bordered)
                            }
                            .padding(.top, 4)
                        }
                    }
                    .padding(32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(filterTitle)
        .navigationSubtitle("\(items.count) \(items.count == 1 ? "login" : "logins")")
    }

    @ViewBuilder
    private func listEmptyState(filter: VaultFilter) -> some View {
        VStack(spacing: 12) {
            if model.credentials.isEmpty {
                Image(systemName: "key.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.tertiary)
                Text("No logins yet")
                    .font(.headline)
                Text("Add your first login or paste text in Paste & Parse.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Add login") { editor = .new }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            } else if !search.isEmpty {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 26))
                    .foregroundStyle(.tertiary)
                Text("No matches for “\(search)”")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Button("Clear search") { search = "" }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            } else if case .favorites = filter {
                Image(systemName: "star")
                    .font(.system(size: 26))
                    .foregroundStyle(.tertiary)
                Text("No favorites yet")
                    .font(.headline)
                Text("Star a login to pin it here and in the menu bar.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else {
                Text("No logins in this category")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func macCredentialRow(_ credential: Credential) -> some View {
        CredentialRow(credential: credential)
            .tag(credential.id)
            .padding(.vertical, 3)
            .contextMenu {
                if !credential.username.value.isEmpty {
                    Button("Copy username", systemImage: "person") { model.copy(credential.username.value) }
                }
                if !credential.password.value.isEmpty {
                    Button("Copy password", systemImage: "key") { model.copy(credential.password.value) }
                }
                if let totp = credential.totp {
                    Button("Copy one-time code", systemImage: "clock") { model.copy(totp.code()) }
                }
                Divider()
                Button(credential.favorite.value ? "Remove from favorites" : "Add to favorites",
                       systemImage: credential.favorite.value ? "star.slash" : "star") { toggleFavorite(credential) }
                Button("Edit", systemImage: "pencil") { editor = .edit(credential) }
                Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = credential }
            }
    }

    private func toggleFavorite(_ credential: Credential) {
        var draft = CredentialDraft(credential)
        draft.favorite.toggle()
        reportingErrors(to: $errorMessage) { try model.session.update(credential.id, to: draft) }
    }

    private func delete(_ credential: Credential) {
        reportingErrors(to: $errorMessage) {
            try model.session.delete(credential.id)
            if selectedCredentialID == credential.id { selectedCredentialID = nil }
        }
    }
    #else
    private enum Screen: Hashable { case passwords, paste, devices, settings }

    @State private var screen = Screen.passwords

    var body: some View {
        TabView(selection: $screen) {
            Tab("Passwords", systemImage: "key.fill", value: Screen.passwords) {
                VaultListView(model: model)
            }
            Tab("Paste", systemImage: "text.bubble.fill", value: Screen.paste) {
                PasteChatView(model: model)
            }
            Tab("Devices", systemImage: "laptopcomputer.and.iphone", value: Screen.devices) {
                DevicesView(model: model)
            }
            Tab("Settings", systemImage: "gearshape.fill", value: Screen.settings) {
                NavigationStack { SettingsView(model: model) }
            }
        }
        .onChange(of: screen) { model.session.noteActivity() }
    }
    #endif
}

// MARK: - iOS Vault List

#if os(iOS)
struct VaultListView: View {
    let model: AppModel

    private enum EditorTarget: Identifiable {
        case new
        case edit(Credential)

        var id: String {
            switch self {
            case .new: "new"
            case .edit(let credential): credential.id.uuidString
            }
        }
    }

    @State private var search = ""
    @State private var tagFilter: String?
    @State private var selection: UUID?
    @State private var editor: EditorTarget?
    @State private var pendingDelete: Credential?
    @State private var errorMessage: String?

    private var allTags: [String] {
        Set(model.credentials.flatMap(\.tags.value)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var filtered: [Credential] {
        model.credentials.filter { credential in
            (tagFilter.map { credential.tags.value.contains($0) } ?? true) && credential.matches(search)
        }
    }

    var body: some View {
        NavigationSplitView {
            list
                .searchable(text: $search, prompt: "Title, username, website or tag")
                .navigationTitle("Passwords")
                .toolbar { toolbar }
        } detail: {
            if let selection, model.credential(selection) != nil {
                CredentialDetailView(model: model, id: selection) {
                    self.selection = nil
                }
                .id(selection)
            } else {
                ContentUnavailableView("No login selected", systemImage: "key",
                                       description: Text("Choose a login to see its details."))
            }
        }
        .onChange(of: search) { model.session.noteActivity() }
        .onChange(of: selection) { model.session.noteActivity() }
        .onChange(of: allTags) { _, tags in
            if let tagFilter, !tags.contains(tagFilter) { self.tagFilter = nil }
        }
        .sheet(item: $editor) { target in
            Group {
                switch target {
                case .new:
                    CredentialEditorView(model: model, existing: nil) { selection = $0 }
                case .edit(let credential):
                    CredentialEditorView(model: model, existing: credential) { selection = $0 }
                }
            }
            .privacyCover()
        }
        .sheet(isPresented: $showCommandPalette) {
            CommandPaletteView(model: model, onSelectCredential: { id in
                if sidebarSelection == .paste || sidebarSelection == .devices {
                    sidebarSelection = .allLogins
                } else if case .favorites = sidebarSelection, model.credential(id)?.favorite.value != true {
                    sidebarSelection = .allLogins
                } else if case .tag(let tag) = sidebarSelection, model.credential(id)?.tags.value.contains(tag) != true {
                    sidebarSelection = .allLogins
                }
                search = ""
                selectedCredentialID = id
            }, onAction: { action in
                switch action {
                case .newLogin:
                    editor = .new
                case .pasteAndParse:
                    sidebarSelection = .paste
                case .devicesAndSync:
                    sidebarSelection = .devices
                case .allLogins:
                    sidebarSelection = .allLogins
                case .favorites:
                    sidebarSelection = .favorites
                case .lockVault:
                    model.session.lock()
                }
            })
            .privacyCover()
        }
        .confirmationDialog("Delete “\(pendingDelete?.displayTitle ?? "")”?",
                            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible, presenting: pendingDelete) { credential in
            Button("Delete", role: .destructive) { delete(credential) }
        } message: { _ in
            Text("The login is also removed from your paired devices.")
        }
        .errorAlert($errorMessage)
    }

    @ViewBuilder
    private var list: some View {
        let items = filtered
        let favorites = items.filter(\.favorite.value)
        let others = items.filter { !$0.favorite.value }
        List(selection: $selection) {
            if !favorites.isEmpty {
                Section("Favorites") {
                    ForEach(favorites) { row($0) }
                }
            }
            if !others.isEmpty {
                Section(favorites.isEmpty ? "Logins" : "Other logins") {
                    ForEach(others) { row($0) }
                }
            }
        }
        .overlay {
            if model.credentials.isEmpty {
                ContentUnavailableView {
                    Label("No passwords yet", systemImage: "key")
                } description: {
                    Text("Add a login, or paste one in the Paste tab.")
                } actions: {
                    Button("Add login") { editor = .new }
                }
            } else if items.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
    }

    private func row(_ credential: Credential) -> some View {
        NavigationLink(value: credential.id) {
            CredentialRow(credential: credential)
        }
        .swipeActions(edge: .trailing) {
            Button {
                pendingDelete = credential
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .tint(.red)
            Button {
                toggleFavorite(credential)
            } label: {
                Label(credential.favorite.value ? "Unfavorite" : "Favorite",
                      systemImage: credential.favorite.value ? "star.slash" : "star")
            }
            .tint(.yellow)
        }
        .swipeActions(edge: .leading) {
            if !credential.password.value.isEmpty {
                Button {
                    model.copy(credential.password.value)
                } label: {
                    Label("Copy password", systemImage: "key")
                }
                .tint(.blue)
            }
            if !credential.username.value.isEmpty {
                Button {
                    model.copy(credential.username.value)
                } label: {
                    Label("Copy username", systemImage: "person")
                }
                .tint(.indigo)
            }
        }
        .contextMenu {
            if !credential.username.value.isEmpty {
                Button("Copy username", systemImage: "person") { model.copy(credential.username.value) }
            }
            if !credential.password.value.isEmpty {
                Button("Copy password", systemImage: "key") { model.copy(credential.password.value) }
            }
            if let totp = credential.totp {
                Button("Copy one-time code", systemImage: "clock") { model.copy(totp.code()) }
            }
            Divider()
            Button(credential.favorite.value ? "Remove from favorites" : "Add to favorites",
                   systemImage: credential.favorite.value ? "star.slash" : "star") { toggleFavorite(credential) }
            Button("Edit", systemImage: "pencil") { editor = .edit(credential) }
            Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = credential }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                editor = .new
            } label: {
                Label("Add login", systemImage: "plus")
            }
            .keyboardShortcut("n", modifiers: .command)
        }
        ToolbarItem {
            Menu {
                Picker("Tag", selection: $tagFilter) {
                    Text("All logins").tag(String?.none)
                    ForEach(allTags, id: \.self) { tag in
                        Text(tag).tag(String?.some(tag))
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Label(tagFilter ?? "Filter by tag",
                      systemImage: tagFilter == nil ? "line.3.horizontal.decrease.circle"
                                                    : "line.3.horizontal.decrease.circle.fill")
            }
            .disabled(allTags.isEmpty)
        }
        ToolbarItem {
            Button {
                model.session.lock()
            } label: {
                Label("Lock", systemImage: "lock")
            }
        }
    }

    private func toggleFavorite(_ credential: Credential) {
        var draft = CredentialDraft(credential)
        draft.favorite.toggle()
        reportingErrors(to: $errorMessage) { try model.session.update(credential.id, to: draft) }
    }

    private func delete(_ credential: Credential) {
        reportingErrors(to: $errorMessage) {
            try model.session.delete(credential.id)
            if selection == credential.id { selection = nil }
        }
    }
}
#endif

// MARK: - Credential Row

struct CredentialRow: View {
    let credential: Credential

    private var subtitle: String? {
        if !credential.username.value.isEmpty { return credential.username.value }
        return credential.primaryHost
    }

    private var accessibilitySummary: String {
        var parts = [credential.displayTitle]
        if let subtitle { parts.append(subtitle) }
        if credential.totp != nil { parts.append("has one-time code") }
        if credential.favorite.value { parts.append("favorite") }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: 11) {
            MonogramAvatar(title: credential.displayTitle, seed: credential.avatarSeed, size: .medium)
            VStack(alignment: .leading, spacing: 2) {
                Text(credential.displayTitle)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            HStack(spacing: 6) {
                if credential.totp != nil {
                    Image(systemName: "clock")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .help("Has one-time code")
                        .accessibilityLabel("Has one-time code")
                }
                if credential.favorite.value {
                    Image(systemName: "star.fill")
                        .font(.caption)
                        .foregroundStyle(.yellow)
                        .accessibilityLabel("Favorite")
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
    }
}
