#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers
import VaultCore
import VaultPlatform

/// The unlocked main window. One search field finds logins and tools, the arrow keys and Return work without leaving
/// it, and the bar along the bottom says what Return does.
struct MainView: View {
    let model: AppModel

    private enum EditorTarget: Identifiable {
        case new
        /// A new login from a generated password. Unlike after `new`, the page it was chosen on stays.
        case generated(CredentialDraft)
        case edit(Credential)

        var id: String {
            switch self {
            case .new: "new"
            case .generated: "generated"
            case .edit(let credential): credential.id.uuidString
            }
        }
    }

    /// The tool that fills the window; nil shows the search.
    @State private var tool: VaultTool?
    @State private var filter = VaultFilter.all
    @State private var search = ""
    @State private var selection: VaultItem.ID?
    @State private var editor: EditorTarget?
    @State private var isPairing = false
    @State private var isPickingImport = false
    @State private var pendingDelete: Credential?
    @State private var showsActions = false
    @State private var errorMessage: String?
    @State private var status = VKStatus()
    /// Here and not in the page, so that going back to the search does not lose what was pasted.
    @State private var pasteConversation = PasteConversation()
    @FocusState private var searchFocused: Bool
    @Environment(\.openURL) private var openURL
    @Environment(\.openSettings) private var openSettings
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        page
            .ignoresSafeArea(.container, edges: .top)
            .navigationTitle(tool?.title ?? filter.title)
            .onChange(of: tool) { model.session.noteActivity() }
            .onChange(of: selection) { model.session.noteActivity() }
            .onChange(of: search) { model.session.noteActivity() }
            // Chosen here or in the View menu. The first row of the new list is selected by name: by date, a save from
            // Chrome or a sync moves rows, and Return must not move with them.
            .onChange(of: model.loginOrder) {
                selection = VaultItem.sections(model.credentials, filter: filter, order: model.loginOrder, search: search)
                    .first?.items.first?.id
                // Its actions are those of the login that was selected before.
                if showsActions { closeActions() }
                model.session.noteActivity()
            }
            .onChange(of: showsActions) { model.session.noteActivity() }
            .onChange(of: editor?.id) { model.session.noteActivity() }
            // Here, not on the menu: sync can remove a tag while a tool is open. That is not the user's activity.
            .onChange(of: tags) {
                if case .tag(let tag) = filter, !tags.contains(tag) { filter = .all }
            }
            .sheet(item: $editor, onDismiss: focusSearch) { target in
                Group {
                    switch target {
                    case .new: CredentialEditorView(model: model, existing: nil, onSaved: show)
                    case .generated(let draft): CredentialEditorView(model: model, existing: nil, prefill: draft) { _ in }
                    case .edit(let credential): CredentialEditorView(model: model, existing: credential) {
                        // A page it was opened from stays.
                        if tool == nil { show($0) }
                    }
                    }
                }
                .privacyCover()
            }
            .modifier(ImportPicker(isPresented: $isPickingImport, onPick: openImport))
            .sheet(isPresented: isImporting, onDismiss: focusSearch) {
                LoginImportView(importer: model.loginImport, session: model.session)
            }
            .sheet(isPresented: isExporting, onDismiss: focusSearch) {
                CSVExportView(exporter: model.csvExport)
                    .privacyCover()
            }
            .confirmationDialog("Delete “\(pendingDelete?.displayTitle ?? "")”?",
                                isPresented: isConfirmingDelete,
                                titleVisibility: .visible, presenting: pendingDelete) { credential in
                Button("Delete", role: .destructive) { delete(credential) }
            } message: { _ in
                Text("The login is also removed from your paired devices.")
            }
            .errorAlert($errorMessage)
    }

    private func openImport(_ result: Result<URL, any Error>) {
        switch result {
        case .success(let url):
            model.session.noteActivity()
            Task { await model.loginImport.open(url) }
        case .failure(let error):
            errorMessage = ErrorText.message(for: error)
        }
    }

    private var hasOpenSheet: Bool { editor != nil || isPairing || isPickingImport || isImporting.wrappedValue
        || isExporting.wrappedValue || model.copySaver.isChoosing }

    private var isImporting: Binding<Bool> {
        Binding(get: {
            if case .idle = model.loginImport.phase { false } else { true }
        }, set: { if !$0 { model.loginImport.close() } })
    }

    private var isExporting: Binding<Bool> {
        Binding(get: {
            if case .idle = model.csvExport.phase { false } else { true }
        }, set: { if !$0 { model.csvExport.close() } })
    }

    /// The menu bar stays usable while a sheet is open: nothing chosen there may close it or take its place.
    private var page: some View {
        Group {
            switch tool {
            case nil: searchPage
            case .paste: PasteChatView(model: model, conversation: pasteConversation, onBack: goBack)
            case .generated: GeneratedPasswordsView(model: model, onBack: goBack, onSave: { editor = .generated($0) })
            case .check: PasswordCheckView(model: model, status: status, onBack: goBack, onShow: show, action: action,
                                           isCovered: hasOpenSheet || pendingDelete != nil)
            case .devices: DevicesView(model: model, onBack: goBack, isPairing: $isPairing)
            }
        }
        // `initial`: a menu command chosen with no window open waits for this view.
        .onChange(of: model.windowRequests.count, initial: true, carryOutMenuRequest)
    }

    /// Taken even while a sheet is open, so that it does not come back once the sheet closes.
    private func carryOutMenuRequest() {
        guard let request = model.windowRequests.take(), !hasOpenSheet else { return }
        switch request {
        case .newLogin:
            showsActions = false
            editor = .new
        case .findLogins:
            goBack()
            focusSearch()
        case .importFile:
            showsActions = false
            isPickingImport = true
        case .exportFile:
            showsActions = false
            model.csvExport.start()
        case .saveCopy:
            showsActions = false
            // Where the bar says that it is saved.
            goBack()
            saveEncryptedCopy()
        case .paste:
            open(.paste)
        }
    }

    private func saveEncryptedCopy() {
        Task {
            do {
                if try await model.copySaver.save() != nil { status.show("Saved an encrypted copy") }
            } catch {
                errorMessage = "No copy was saved. \(ErrorText.message(for: error))"
            }
            focusSearch()
        }
    }

    private var isConfirmingDelete: Binding<Bool> {
        Binding(get: { pendingDelete != nil }, set: {
            guard !$0 else { return }
            pendingDelete = nil
            focusSearch()
        })
    }

    // MARK: Search

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var tags: [String] {
        Set(model.credentials.flatMap(\.tags.value)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var searchPage: some View {
        let credentials = model.credentials
        let sections = VaultItem.sections(credentials, filter: filter, order: model.loginOrder, search: search)
        let items = sections.flatMap(\.items)
        let current = current(in: items)
        let actions = current.map(actions) ?? []
        // Where no section says it.
        let marksFavorites = filter != .favorites && (filter != .all || !query.isEmpty)
        return VStack(spacing: 0) {
            searchHeader(items: items, current: current)
            Group {
                if let current {
                    HStack(spacing: 0) {
                        VKSelectableList(rows: VKSelectableRows(sections: sections, selection: current.id, onSelect: select,
                                                                onOpen: { self.actions(for: $0).first?.perform() }) { item, _ in
                            VaultItemRow(item: item, marksFavorite: marksFavorites)
                        } menu: { item in
                            VKActionMenuItems(actions: self.actions(for: item))
                        }, order: model.loginOrder)
                        .frame(width: VKLayout.listWidth)
                        Divider()
                        detail(current, isVaultEmpty: credentials.isEmpty)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    emptyMessage
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .vkBelowHeader()
            VKActionBar(actions: barActions(actions), bindsShortcuts: false) {
                VKStatusSwitcher(status: status) { appMenu }
            }
        }
        .overlay(alignment: .bottomTrailing) { actionPanel(title: current?.title ?? "", actions: actions) }
        .focusedOnAppear($searchFocused)
        .onChange(of: model.loginCommandRequest) { _, request in
            // Every window sees the request; it is meant for the one in front, and not while a sheet covers it.
            guard let request, controlActiveState == .key, !hasOpenSheet else { return }
            run(request.command, on: current)
        }
    }

    /// The first match until the user moves, so that Return always has a target. A selected login stays when a change
    /// takes it out of the list, so that the next key does not work on another one.
    private func current(in items: [VaultItem]) -> VaultItem? {
        if let selected = items.first(where: { $0.id == selection }) { return selected }
        if case .login(let id) = selection, let credential = model.credential(id) { return .login(credential) }
        return items.first
    }

    private func searchHeader(items: [VaultItem], current: VaultItem?) -> some View {
        VKHeader {
            TextField("Search logins and tools…", text: Binding(get: { search }, set: {
                guard $0 != search else { return }
                search = $0
                selection = nil
            }))
            .accessibilityLabel("Search logins and tools")
            .textFieldStyle(.plain)
            .font(.title3)
            .focused($searchFocused)
            .onSubmit {
                // Computed again: the field may keep this closure from before the selection moved.
                let items = VaultItem.sections(model.credentials, filter: filter, order: model.loginOrder, search: search)
                    .flatMap(\.items)
                if let current = self.current(in: items) { self.actions(for: current).first?.perform() }
            }
            .vkMovesSelection(from: current?.id, in: items.map(\.id)) { selection = $0 }
            .onKeyPress(.escape) {
                guard !search.isEmpty else { return .ignored }
                search = ""
                selection = nil
                return .handled
            }
            if !search.isEmpty {
                VKIconButton(title: "Clear search", systemImage: "xmark.circle.fill", shortcut: .cancelAction) {
                    search = ""
                    selection = nil
                    focusSearch()
                }
            }
            filterMenu
            VKIconButton(title: "New login", systemImage: "plus", shortcut: .init("n", modifiers: .command)) { editor = .new }
            VKIconButton(title: "Lock the vault", systemImage: "lock", shortcut: .init("l", modifiers: [.control, .command]),
                         action: model.lockVault)
        }
    }

    private var filterMenu: some View {
        let tags = tags
        let chosen = Binding(get: { filter }, set: {
            filter = $0
            selection = nil
            model.session.noteActivity()
        })
        return Menu {
            Picker("Show", selection: chosen) {
                Label("All Logins", systemImage: "key").tag(VaultFilter.all)
                Label("Favorites", systemImage: "star").tag(VaultFilter.favorites)
            }
            .pickerStyle(.inline)
            .labelsHidden()
            if !tags.isEmpty {
                Picker("Tags", selection: chosen) {
                    ForEach(tags, id: \.self) { Label($0, systemImage: "tag").tag(VaultFilter.tag($0)) }
                }
                .pickerStyle(.inline)
            }
            Divider()
            LoginOrderPicker(order: Bindable(model).loginOrder)
                .pickerStyle(.inline)
        } label: {
            HStack(spacing: VKSpace.xxs) {
                Text(filter.title)
                Image(systemName: "chevron.down").font(.caption2.weight(.bold))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, VKSpace.xs)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(VKBarButtonStyle())
        .fixedSize()
        .help("Choose which logins to show and how to sort them")
        .accessibilityLabel("Showing \(filter.title), sorted by \(model.loginOrder.title)")
    }

    private var appMenu: some View {
        Menu {
            Section("Tools") {
                ForEach(VaultTool.allCases) { tool in
                    Button(tool.title, systemImage: tool.systemImage) { open(tool) }
                }
            }
            Divider()
            Button("Import…", systemImage: "square.and.arrow.down", action: model.requestImport)
            Button("Export…", systemImage: "square.and.arrow.up", action: model.requestExport)
            Button("Save an Encrypted Copy…", systemImage: "lock.doc", action: model.requestEncryptedCopy)
            Button("Settings…", systemImage: "gearshape") { openSettings() }
            Button("Lock Vault", systemImage: "lock", action: model.lockVault)
        } label: {
            VKBarTitle(title: "VaultKeep", systemImage: "lock.shield.fill")
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(VKBarButtonStyle())
        .fixedSize()
        .help("Tools and settings")
    }

    @ViewBuilder
    private func detail(_ item: VaultItem, isVaultEmpty: Bool) -> some View {
        switch item {
        case .login(let credential):
            CredentialDetailView(model: model, id: credential.id, onEdit: { editor = .edit(credential) },
                                 onToggleFavorite: { setFavorite(!credential.favorite.value, for: credential.id) }, onCopy: confirmCopy)
                .id(credential.id)
        case .tool(let tool):
            VStack(spacing: VKSpace.xs) {
                VKMessage(title: tool.title,
                          message: isVaultEmpty ? "Add your first login with ⌘N, or open this tool. \(tool.summary)"
                              : tool.summary, systemImage: tool.systemImage)
                if isVaultEmpty {
                    Button("Import a 1Password or CSV File…", action: model.requestImport)
                        .buttonStyle(.vkSecondary)
                }
            }
        }
    }

    @ViewBuilder
    private var emptyMessage: some View {
        if !query.isEmpty {
            VKMessage(title: "No matches", message: "Nothing in \(filter.title) matches “\(query)”.",
                      systemImage: "magnifyingglass")
        } else {
            VKMessage(title: "No favorites yet", message: "Press ⇧⌘F on a login to pin it here and in the menu bar.",
                      systemImage: "star")
        }
    }

    // MARK: Actions

    private func barActions(_ actions: [VKAction]) -> [VKAction] {
        guard let primary = actions.first else { return [] }
        return [primary, VKAction(title: "Actions", systemImage: "command",
                                  shortcut: LoginCommand.showActions.shortcut, perform: toggleActions)]
    }

    @ViewBuilder
    private func actionPanel(title: String, actions: [VKAction]) -> some View {
        ZStack(alignment: .bottomTrailing) {
            if showsActions {
                // A button: the window moves by its background and takes a click there before a tap gesture sees it.
                Button(action: closeActions) { Color.clear.contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .accessibilityHidden(true)
                VKActionPanel(title: title, actions: actions, onActivity: model.session.noteActivity, onClose: closeActions)
                    .padding(.trailing, VKSpace.inset)
                    .padding(.bottom, VKLayout.actionBarHeight + VKSpace.inset)
                    .transition(.scale(scale: 0.96, anchor: .bottomTrailing).combined(with: .opacity))
            }
        }
        .animation(VKMotion.quick(reduceMotion: reduceMotion), value: showsActions)
    }

    private func toggleActions() {
        if showsActions { closeActions() } else { showsActions = true }
    }

    private func closeActions() {
        showsActions = false
        focusSearch()
    }

    /// Gives the keyboard back to the search field. In two steps, because a click or a sheet can take it without
    /// `searchFocused` noticing, and setting it to true again would then do nothing.
    private func focusSearch() {
        searchFocused = false
        Task { searchFocused = true }
    }

    private func actions(for item: VaultItem) -> [VKAction] {
        var actions = switch item {
        case .tool(let tool):
            [VKAction(title: "Open \(tool.title)", systemImage: tool.systemImage) { open(tool) }]
        case .login(let credential):
            LoginCommand.allCases.compactMap { action($0, for: credential) }
        }
        // Return runs whichever comes first.
        actions[0].shortcut = .init(.return, modifiers: [])
        return actions
    }

    /// Nil when the login has nothing for the command to work on. `credential` may be older than what the vault has: when
    /// the action runs, it takes the login as it is then, and does nothing if it is gone.
    private func action(_ command: LoginCommand, for credential: Credential) -> VKAction? {
        var title = command.title, systemImage = command.systemImage
        let group: Int
        let perform: @MainActor (Credential) -> Void
        switch command {
        case .copyPassword, .copyUsername, .copyCode:
            guard command.source(in: credential) != nil else { return nil }
            (group, perform) = (0, { if let source = command.source(in: $0) { copy(source.value(), source.name) } })
        case .openWebsite:
            func url(_ login: Credential) -> URL? { login.urls.value.lazy.compactMap(openableURL).first }
            guard url(credential) != nil else { return nil }
            (group, perform) = (0, {
                guard let url = url($0) else { return }
                model.session.noteActivity()
                openURL(url)
            })
        case .edit:
            (group, perform) = (1, { editor = .edit($0) })
        case .toggleFavorite:
            let isFavorite = credential.favorite.value
            if isFavorite {
                (title, systemImage) = ("Remove from Favorites", "star.slash")
            } else {
                title = "Add to Favorites"
            }
            (group, perform) = (1, { setFavorite(!isFavorite, for: $0.id) })
        case .delete:
            (group, perform) = (2, { pendingDelete = $0 })
        case .showActions:
            return nil
        }
        return VKAction(title: title, systemImage: systemImage, shortcut: command.shortcut, group: group,
                        isDestructive: command == .delete) {
            if let login = model.credential(credential.id) { perform(login) }
        }
    }

    private func run(_ command: LoginCommand, on item: VaultItem?) {
        if command == .showActions, item != nil {
            toggleActions()
        } else if case .login(let credential) = item, let action = action(command, for: credential) {
            if showsActions { closeActions() }
            action.perform()
        } else {
            NSSound.beep()
        }
    }

    private func select(_ item: VaultItem) {
        model.session.noteActivity()
        selection = item.id
        focusSearch()
        if case .tool(let tool) = item { open(tool) }
    }

    private func open(_ tool: VaultTool) {
        showsActions = false
        self.tool = tool
    }

    private func goBack() {
        tool = nil
        showsActions = false
    }

    /// Shows a login that was just saved, whatever the search and filter were.
    private func show(_ id: UUID) {
        goBack()
        if let credential = model.credential(id) {
            if !credential.matches(search) { search = "" }
            if !filter.includes(credential) { filter = .all }
        }
        selection = .login(id)
    }

    private func copy(_ value: String, _ name: String) {
        confirmCopy(model.copy(value) ? name : nil)
    }

    /// Without a name the copy failed, which an alert says; an earlier "Copied" is no longer true then.
    private func confirmCopy(_ name: String?) {
        if let name { status.show("Copied \(name)") } else { status.clear() }
    }

    private func setFavorite(_ isFavorite: Bool, for id: UUID) {
        selection = .login(id)
        reportingErrors(to: $errorMessage) { try model.session.setFavorite(isFavorite, for: id) }
    }

    private func delete(_ credential: Credential) {
        reportingErrors(to: $errorMessage) { try model.session.delete(credential.id) }
    }
}

/// The system's file picker for an import. Any file can be picked: one that cannot be imported is refused with what is
/// supported.
private struct ImportPicker: ViewModifier {
    @Binding var isPresented: Bool
    let onPick: (Result<URL, any Error>) -> Void

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $isPresented, allowedContentTypes: [.data, .directory], onCompletion: onPick)
            .fileDialogMessage("Choose a 1Password .1pux file, a 1Password 7 .1pif file or folder, or a CSV file.")
    }
}
#endif
