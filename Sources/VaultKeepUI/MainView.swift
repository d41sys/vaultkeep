#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers
import VaultCore
import VaultPlatform

/// The unlocked main window. One search field finds items and tools, the arrow keys and Return work without leaving
/// it, and the bar along the bottom says what Return does.
struct MainView: View {
    let model: AppModel

    private enum EditorTarget: Identifiable {
        case new(CredentialDraft)
        /// A new login from a generated password. Unlike after `new`, the page it was chosen on stays.
        case generated(CredentialDraft)
        case edit(Credential)
        case copy(Credential)
        /// A form that a lock closed.
        case unsaved(UnsavedForm.Contents)

        var id: String {
            switch self {
            case .new: "new"
            case .generated: "generated"
            case .edit(let credential): credential.id.uuidString
            case .copy: "copy"
            case .unsaved: "unsaved"
            }
        }
    }

    /// The tool that fills the window; nil shows the search.
    @State private var tool: VaultTool?
    @State private var filter = VaultFilter.all
    @State private var search = ""
    /// Change it with `choose`, unless `choice` stays.
    @State private var selection: VaultItem.ID?
    @State private var choice = ItemChoice()
    /// The change to several items that is being saved. The next one waits for it.
    @State private var change: Task<Void, Never>?
    @State private var managesTags = false
    @State private var kept = KeptSearchState()
    @State private var editor: EditorTarget?
    @State private var large: LargeSecret?
    @State private var wifi: WiFiItem?
    @State private var isPairing = false
    @State private var isPickingImport = false
    @State private var showsActions = false
    @State private var errorMessage: String?
    @State private var status = VKStatus()
    /// Asks a website for its page to change the password.
    @State private var passwordPageSearch: Task<Void, Never>?
    /// Here and not in the page, so that going back to the search does not lose what was pasted.
    @State private var pasteConversation = PasteConversation()
    @FocusState private var searchFocused: Bool
    @FocusState private var isTagFocused: Bool
    @Environment(\.openURL) private var openURL
    @Environment(\.openSettings) private var openSettings
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        watchedPage
            .sheet(item: $editor, onDismiss: editorDidClose) { editorView($0).privacyCover() }
            .sheet(item: $large, onDismiss: focusSearch) { secret in
                LargeSecretView(secret: secret, isLocked: model.session.vault == nil)
                    .privacyCover()
            }
            .sheet(item: $wifi, onDismiss: focusSearch) { item in
                WiFiCodeView(item: item, isLocked: model.session.vault == nil, onActivity: model.session.noteActivity) {
                    saveNetworkName($0, in: item.id)
                }
                    .privacyCover()
            }
            .sheet(isPresented: $managesTags, onDismiss: focusSearch) {
                ManageTagsView(items: model.items, status: status, onActivity: model.session.noteActivity,
                               onRename: renameTag, onRemove: removeTag)
            }
            .modifier(KeptSearchSheets(model: model, filter: $filter, state: $kept, status: status, onDismiss: focusSearch))
            .modifier(ImportPicker(isPresented: $isPickingImport, onPick: openImport))
            .sheet(isPresented: isImporting, onDismiss: focusSearch) {
                LoginImportView(importer: model.loginImport, session: model.session)
            }
            .sheet(isPresented: isMakingSheet, onDismiss: focusSearch) {
                EmergencySheetView(sheet: model.emergencySheet, items: model.items)
                    .privacyCover()
            }
            .sheet(isPresented: isTransferringCodes, onDismiss: focusSearch) {
                CodeTransferView(transfer: model.codeTransfer, session: model.session, logins: model.credentials)
            }
            .sheet(isPresented: isExporting, onDismiss: focusSearch) {
                ExportView(exporter: model.itemExport)
                    .privacyCover()
            }
            .errorAlert($errorMessage)
    }

    @ViewBuilder
    private func editorView(_ target: EditorTarget) -> some View {
        switch target {
        case .new(let draft): CredentialEditorView(model: model, existing: nil, prefill: draft, onSaved: show)
        case .generated(let draft): CredentialEditorView(model: model, existing: nil, prefill: draft) { _ in }
        case .edit(let credential): CredentialEditorView(model: model, existing: credential) {
            // A page it was opened from stays.
            if tool == nil { show($0) }
        }
        case .copy(let credential): CredentialEditorView(model: model, copying: credential, onSaved: show)
        case .unsaved(let form): CredentialEditorView(model: model, unsaved: form, onSaved: show)
        }
    }

    private func editorDidClose() {
        focusSearch()
        bringBackForm()
    }

    /// The form a lock closed. It waits while another one is open.
    private func bringBackForm() {
        if !hasOpenSheet { editor = model.unsavedForm.takeBack().map(EditorTarget.unsaved) }
    }

    /// Apart from the sheets: the compiler gives up on both in one expression.
    private var watchedPage: some View {
        page
            .ignoresSafeArea(.container, edges: .top)
            .navigationTitle(tool?.title ?? filter.title)
            .onAppear(perform: bringBackForm)
            .onChange(of: tool) { model.session.noteActivity() }
            .onChange(of: selection) { model.session.noteActivity() }
            .onChange(of: choice) { model.session.noteActivity() }
            .onChange(of: search) { model.session.noteActivity() }
            // Chosen here or in the View menu. The first row of the new list is selected by name: by date, a save from
            // Chrome or a sync moves rows, and Return must not move with them.
            .onChange(of: model.loginOrder) {
                choose(sections.first?.items.first?.id)
                // Its actions are those of the item that was selected before.
                if showsActions { closeActions() }
                model.session.noteActivity()
            }
            .onChange(of: showsActions) { model.session.noteActivity() }
            .onChange(of: editor?.id) { model.session.noteActivity() }
            .onChange(of: large?.id) { model.session.noteActivity() }
            .onChange(of: wifi?.id) { model.session.noteActivity() }
            // Here, not on the menu: sync can remove a tag while a tool is open. That is not the user's activity.
            .onChange(of: tags) {
                if case .tag(let tag) = filter, !tags.contains(tag) { filter = .all }
            }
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

    private var hasOpenSheet: Bool { editor != nil || large != nil || wifi != nil || managesTags || kept.isOpen || isPairing || isPickingImport || isImporting.wrappedValue
        || isExporting.wrappedValue || model.codeTransfer.isOpen || model.emergencySheet.isOpen
        || model.copySaver.isChoosing }

    private var isImporting: Binding<Bool> {
        Binding(get: {
            if case .idle = model.loginImport.phase { false } else { true }
        }, set: { if !$0 { model.loginImport.close() } })
    }

    private var isMakingSheet: Binding<Bool> {
        Binding(get: { model.emergencySheet.isOpen }, set: { if !$0 { model.emergencySheet.close() } })
    }

    private var isTransferringCodes: Binding<Bool> {
        Binding(get: { model.codeTransfer.isOpen }, set: { if !$0 { model.codeTransfer.close() } })
    }

    private var isExporting: Binding<Bool> {
        Binding(get: {
            if case .idle = model.itemExport.phase { false } else { true }
        }, set: { if !$0 { model.itemExport.close() } })
    }

    /// The menu bar stays usable while a sheet is open: nothing chosen there may close it or take its place.
    private var page: some View {
        Group {
            switch tool {
            case nil: searchPage
            case .codes: CodesView(model: model, status: status, onBack: goBack, onShow: show, action: action,
                                   isCovered: hasOpenSheet)
            case .paste: PasteChatView(model: model, conversation: pasteConversation, onBack: goBack)
            case .generated: GeneratedPasswordsView(model: model, onBack: goBack, onSave: { editor = .generated($0) })
            case .check: PasswordCheckView(model: model, status: status, onBack: goBack, onShow: show, action: action,
                                           isCovered: hasOpenSheet)
            case .files: FileSearchView(search: model.fileSearch, status: status, onActivity: model.session.noteActivity,
                                        onBack: goBack)
            case .doubles: DoubleLoginsView(model: model, status: status, onBack: goBack, onShow: show,
                                            isCovered: hasOpenSheet)
            case .devices: DevicesView(model: model, onBack: goBack, isPairing: $isPairing)
            case .deleted: RecentlyDeletedView(model: model, status: status, onBack: goBack, isCovered: hasOpenSheet)
            }
        }
        // `initial`: a menu command chosen with no window open waits for this view.
        .onChange(of: model.windowRequests.count, initial: true, carryOutMenuRequest)
    }

    /// Taken even while a sheet is open, so that it does not come back once the sheet closes.
    private func carryOutMenuRequest() {
        guard let request = model.windowRequests.take(), !hasOpenSheet else { return }
        switch request {
        case .newLogin: startNew(CredentialDraft(kind: .login))
        case .newNote: startNew(CredentialDraft(kind: .note))
        case .newCard: startNew(CredentialDraft(kind: .card))
        case .newWithFields(let template): startNew(CredentialDraft(template))
        case .findItems:
            goBack()
            focusSearch()
        case .importFile:
            showsActions = false
            isPickingImport = true
        case .importCodes:
            showsActions = false
            model.codeTransfer.open()
        case .exportFile(let format):
            showsActions = false
            model.itemExport.start(format)
        case .emergencySheet:
            showsActions = false
            model.emergencySheet.open(computer: model.sync.device.name, folder: model.folderBackup.state?.path,
                                      paper: NSPrintInfo.shared.paperSize)
        case .saveCopy:
            showsActions = false
            // Where the bar says that it is saved.
            goBack()
            saveEncryptedCopy()
        case .paste:
            open(.paste)
        case .manageTags:
            showsActions = false
            goBack()
            managesTags = true
        }
    }

    private func startNew(_ draft: CredentialDraft) {
        showsActions = false
        editor = .new(draft)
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

    // MARK: Search

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var tags: [String] { VaultFilter.tags(of: model.items) }

    private var sections: [VKRowSection<VaultItem>] {
        VaultItem.sections(model.items, filter: filter, order: model.loginOrder, search: search)
    }

    private var searchPage: some View {
        let sections = sections
        let items = sections.flatMap(\.items)
        let current = current(in: items)
        let chosen = chosen(in: items)
        let actions = chosen.isEmpty ? current.map(actions) ?? [] : self.actions(for: chosen)
        // Where no section says it.
        let marksFavorites = filter != .favorites && (filter != .all || !query.isEmpty)
        return VStack(spacing: 0) {
            searchHeader(items: items, current: current, hasChoice: !chosen.isEmpty)
            Group {
                if current != nil || !items.isEmpty {
                    HStack(spacing: 0) {
                        VStack(spacing: 0) {
                            expiringCards
                            VKSelectableList(rows: VKSelectableRows(sections: sections, selection: current?.id,
                                                                    chosen: Set(chosen.map { .login($0.id) }), onSelect: select,
                                                                    onOpen: open) { item, _ in
                                VaultItemRow(item: item, marksFavorite: marksFavorites)
                            } menu: { item in
                                VKActionMenuItems(actions: isChosen(item, in: chosen) ? actions : self.actions(for: item))
                            }, order: model.loginOrder)
                        }
                        .frame(width: VKLayout.listWidth)
                        Divider()
                        Group {
                            if !chosen.isEmpty {
                                ChosenItemsView(items: chosen, actions: actions.filter { $0.title != Self.tagsTitle },
                                                isTagFocused: $isTagFocused, onActivity: model.session.noteActivity,
                                                onAddTag: { addTag($0, to: chosen) },
                                                onRemoveTag: { make(.removeTag($0), of: chosen) }, onLeave: focusSearch)
                            } else if let current {
                                detail(current, isVaultEmpty: model.items.isEmpty)
                            } else {
                                VKMessage(title: "Nothing selected",
                                          message: model.items.isEmpty ? "Add an item with ⌘N, or choose a tool with ↓."
                                              : "Choose an item with ↓, or search for one.",
                                          systemImage: "square.stack")
                            }
                        }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    emptyMessage
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .vkBelowHeader()
            VKActionBar(actions: barActions(actions, hasChoice: !chosen.isEmpty), bindsShortcuts: false) {
                VKStatusSwitcher(status: status) { appMenu }
            }
        }
        .overlay(alignment: .bottomTrailing) { actionPanel(title: chosen.isEmpty ? current?.title ?? "" : "\(chosen.count) items",
                                                              actions: actions) }
        .background { selectAllButton }
        .focusedOnAppear($searchFocused)
        // Sync can take away the item whose actions are open.
        .onChange(of: current == nil && chosen.isEmpty) { if current == nil, chosen.isEmpty, showsActions { closeActions() } }
        // Whatever hides an item, the filter or a change, also takes it out of the choice.
        .onChange(of: items.map(\.id)) {
            if let left = choice.keep(Self.logins(in: items)) { selection = .login(left) }
        }
        .onChange(of: chosen.count) { if !chosen.isEmpty { announce("\(chosen.count) items selected") } }
        .onChange(of: model.loginCommandRequest) { _, request in
            // Every window sees the request; it is meant for the one in front, and not while a sheet covers it.
            guard let request, controlActiveState == .key, !hasOpenSheet else { return }
            run(request.command, on: current, chosen: chosen)
        }
    }

    @ViewBuilder private var expiringCards: some View {
        if filter == .kind(.card), query.isEmpty {
            ExpiringCardsLine(model: model, status: status) {
                search = "is:expiring"
                choose(nil)
                focusSearch()
            }
            .padding([.horizontal, .top], VKSpace.inset)
        }
    }

    private func current(in items: [VaultItem]) -> VaultItem? {
        VaultItem.current(selection, in: items, saved: model.credential)
    }

    private static func logins(in items: [VaultItem]) -> [UUID] {
        items.compactMap { if case .login(let credential) = $0 { credential.id } else { nil } }
    }

    /// The items selected together, in the order of the list. None while only one row is selected.
    private func chosen(in items: [VaultItem]) -> [Credential] {
        guard !choice.ids.isEmpty else { return [] }
        let chosen = items.compactMap { item -> Credential? in
            if case .login(let credential) = item, choice.ids.contains(credential.id) { credential } else { nil }
        }
        return chosen.count > 1 ? chosen : []
    }

    private func isChosen(_ item: VaultItem, in chosen: [Credential]) -> Bool {
        if case .login(let credential) = item { chosen.contains { $0.id == credential.id } } else { false }
    }

    /// Selects one row, or none, and lets go of a choice of several.
    private func choose(_ id: VaultItem.ID?) {
        selection = id
        choice = ItemChoice()
    }

    /// Takes the rows from where the choice began to `id` into it. Tools are never part of it.
    private func extendChoice(to id: VaultItem.ID) {
        let items = sections.flatMap(\.items)
        guard case .login(let id) = id else { return }
        choice.extend(to: id, selected: selectedLogin(in: items), in: Self.logins(in: items))
        selection = .login(id)
    }

    private func selectedLogin(in items: [VaultItem]) -> UUID? {
        guard case .login(let credential) = current(in: items), items.contains(where: { $0.id == .login(credential.id) })
        else { return nil }
        return credential.id
    }

    /// ⌘A, before the Edit menu's Select All. Text that is typed and not selected yet comes first, as in any field.
    private var selectAllButton: some View {
        Button("Select All Items") {
            if isTagFocused {
                (NSApp.keyWindow?.firstResponder as? NSTextView)?.selectAll(nil)
            } else if let text = NSApp.keyWindow?.firstResponder as? NSTextView, !text.string.isEmpty,
               showsActions || text.selectedRange().length < (text.string as NSString).length {
                text.selectAll(nil)
            } else if !showsActions {
                choice = ItemChoice(Self.logins(in: sections.flatMap(\.items)))
            }
        }
        .keyboardShortcut("a", modifiers: .command)
        .opacity(0)
        .accessibilityHidden(true)
    }

    private func searchHeader(items: [VaultItem], current: VaultItem?, hasChoice: Bool) -> some View {
        VKHeader {
            TextField("Search items and tools…", text: Binding(get: { search }, set: {
                guard $0 != search else { return }
                search = $0
                choose(nil)
            }))
            .accessibilityLabel("Search items and tools")
            .textFieldStyle(.plain)
            .font(.title3)
            .focused($searchFocused)
            .onSubmit {
                // Computed again: the field may keep this closure from before the selection moved.
                if !choice.ids.isEmpty {
                    // No one thing to copy.
                    NSSound.beep()
                } else if let current = self.current(in: self.sections.flatMap(\.items)) {
                    self.actions(for: current).first?.perform()
                }
            }
            .vkMovesSelection(from: current?.id, in: items.map(\.id), extend: extendChoice, select: choose)
            .onKeyPress(.escape) {
                if hasChoice {
                    choose(selection)
                    return .handled
                }
                guard !search.isEmpty else { return .ignored }
                search = ""
                choose(nil)
                return .handled
            }
            if !search.isEmpty {
                VKIconButton(title: "Clear search", systemImage: "xmark.circle.fill",
                             // Esc lets go of several items first.
                             shortcut: hasChoice ? nil : .cancelAction) {
                    search = ""
                    choose(nil)
                    focusSearch()
                }
            }
            SearchHelpButton { term in
                // After what is there, for a value or another term to follow.
                search = query.isEmpty ? term : "\(query) \(term)"
                choose(nil)
                searchFocused = false
                Task {
                    searchFocused = true
                    // The field selects its text when it gets the keyboard, and the next key would replace it.
                    await Task.yield()
                    let editor = NSApp.keyWindow?.firstResponder as? NSTextView
                    editor?.setSelectedRange(NSRange(location: editor?.string.utf16.count ?? 0, length: 0))
                }
            }
            let words = wordsToKeep(items)
            if let words {
                VKIconButton(title: "Keep This Search…", systemImage: "bookmark") {
                    kept.startKeeping(words, beside: model.keptSearches.all)
                }
            }
            filterMenu(words: words)
            VKIconMenu(title: "New item", systemImage: "plus") { NewItemButtons(model: model, bindsShortcuts: false) }
            VKIconButton(title: "Lock the vault", systemImage: "lock", shortcut: .init("l", modifiers: [.control, .command]),
                         action: model.lockVault)
        }
    }

    /// The search as it can be kept: something is typed, and it finds an item.
    private func wordsToKeep(_ items: [VaultItem]) -> String? {
        ItemSearch(query).isEmpty || Self.logins(in: items).isEmpty ? nil : filter.words(with: query)
    }

    private func filterMenu(words: String?) -> some View {
        let tags = tags
        let chosen = Binding(get: { filter }, set: {
            filter = $0
            // It has words of its own.
            if case .kept = $0 { search = "" }
            // Not `choose`: what the new list shows too stays chosen.
            selection = nil
            model.session.noteActivity()
        })
        return Menu {
            Picker("Show", selection: chosen) {
                ForEach(VaultFilter.fixed, id: \.self) { Label($0.title, systemImage: $0.systemImage).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            if !tags.isEmpty {
                Picker("Tags", selection: chosen) {
                    ForEach(tags, id: \.self) { Label($0, systemImage: "tag").tag(VaultFilter.tag($0)) }
                }
                .pickerStyle(.inline)
            }
            if model.items.contains(where: { !$0.tags.value.isEmpty }) {
                Button("Manage Tags…", systemImage: "tag.square") { managesTags = true }
            }
            Divider()
            KeptSearchMenuItems(model: model, filter: chosen, state: $kept, words: words)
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
        .help("Choose which items to show and how to sort them")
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
            Button("Scan Code on Screen…", systemImage: "qrcode.viewfinder", action: model.scanCodeOnScreen)
            Button("Codes from Google Authenticator…", systemImage: "qrcode", action: model.requestCodeTransfer)
            Button("Export as CSV…", systemImage: "square.and.arrow.up") { model.requestExport(.csv) }
            Button("Export to KeePass…", systemImage: "square.and.arrow.up") { model.requestExport(.keePass) }
            Button("Emergency Sheet…", systemImage: "printer", action: model.requestEmergencySheet)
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
                                 onToggleFavorite: { setFavorite(!credential.favorite.value, for: credential.id) },
                                 onToggleArchive: { make(.setArchived(credential.id, !credential.archived.value)) },
                                 onShowLarge: { large = $0 }, onCopy: confirmCopy)
                .id(credential.id)
        case .tool(let tool):
            VStack(spacing: VKSpace.xs) {
                VKMessage(title: tool.title,
                          message: isVaultEmpty ? "Add your first login with ⌘N, or open this tool. \(tool.summary)"
                              : tool.summary, systemImage: tool.systemImage)
                if isVaultEmpty {
                    Button("Import from Another App…", action: model.requestImport)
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
            VKMessage(title: filter.emptyTitle(for: model.items), message: emptyHint, systemImage: filter.systemImage)
        }
    }

    private var emptyHint: String {
        switch filter {
        case .favorites: "Press ⇧⌘F on an item to pin it here. Favorite logins are in the menu bar too."
        case .kind(let kind): "Add one with \(kind.newShortcut.keyNames.joined())."
        case .archive: "Press ⌃⌘A on an item you want to keep but not see in the list."
        case .all, .tag: "Add one with ⌘N."
        case .kept(let search): "It looks for “\(search.text)”. To change that, choose Edit Kept Searches in the menu beside the search."
        }
    }

    // MARK: Actions

    /// The first action is what Return does, which for several items is nothing.
    private func barActions(_ actions: [VKAction], hasChoice: Bool) -> [VKAction] {
        guard let primary = actions.first else { return [] }
        let all = VKAction(title: "Actions", systemImage: "command", shortcut: LoginCommand.showActions.shortcut,
                           perform: toggleActions)
        return hasChoice ? [all] : [primary, all]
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

    /// Nil when the item has nothing for the command to work on. `credential` may be older than what the vault has: when
    /// the action runs, it takes the item as it is then, and does nothing if it is gone.
    private func action(_ command: LoginCommand, for credential: Credential) -> VKAction? {
        let perform: @MainActor (Credential) -> Void
        switch command {
        case .copyMain, .copyName, .copyCode, .copyExpiry, .copyPIN:
            guard command.source(in: credential) != nil else { return nil }
            perform = { if let source = command.source(in: $0) { copy(source.value(), source.name, of: $0.id) } }
        case .showLarge:
            guard LargeSecret(mainOf: credential) != nil else { return nil }
            perform = { large = LargeSecret(mainOf: $0) }
        case .showWiFi:
            guard WiFiItem(credential) != nil else { return nil }
            perform = { wifi = WiFiItem($0) }
        case .openWebsite:
            guard website(of: credential) != nil else { return nil }
            perform = {
                guard let url = website(of: $0) else { return }
                model.session.noteActivity()
                openURL(url)
            }
        case .changePassword:
            guard website(of: credential) != nil, !credential.password.value.isEmpty else { return nil }
            perform = { if let url = website(of: $0) { openPasswordPage(of: url) } }
        case .edit:
            perform = { editor = .edit($0) }
        case .duplicate:
            perform = { editor = .copy($0) }
        case .toggleFavorite:
            perform = { setFavorite(!credential.favorite.value, for: $0.id) }
        case .toggleArchive:
            perform = { make(.setArchived($0.id, !credential.archived.value)) }
        case .delete:
            perform = {
                // The next item is selected at once. Holding the keys must not delete that one too.
                if !NSEvent.isHeldKey { make(.delete($0.id)) }
            }
        case .editTags, .putBack, .showActions:
            return nil
        }
        return VKAction(title: command.title(for: credential), systemImage: command.systemImage(for: credential),
                        shortcut: command.shortcut, group: command.group, isDestructive: command == .delete) {
            if let item = model.credential(credential.id), !item.isInTrash { perform(item) }
        }
    }

    private static let tagsTitle = LoginCommand.editTags.title

    /// What can be done with several items at once.
    private func actions(for chosen: [Credential]) -> [VKAction] {
        let isFavorite = chosen.allSatisfy(\.favorite.value), isArchived = chosen.allSatisfy(\.archived.value)
        return [
            VKAction(title: isFavorite ? "Remove from Favorites" : "Add to Favorites",
                     systemImage: isFavorite ? "star.slash" : "star", shortcut: LoginCommand.toggleFavorite.shortcut) {
                make(.setFavorite(!isFavorite), of: chosen)
            },
            VKAction(title: isArchived ? "Unarchive" : "Archive",
                     systemImage: isArchived ? "tray.and.arrow.up" : "archivebox",
                     shortcut: LoginCommand.toggleArchive.shortcut) {
                make(.setArchived(!isArchived), of: chosen)
            },
            VKAction(title: Self.tagsTitle, systemImage: LoginCommand.editTags.systemImage,
                     shortcut: LoginCommand.editTags.shortcut) { Task { isTagFocused = true } },
            VKAction(title: "Delete", systemImage: "trash", shortcut: LoginCommand.delete.shortcut, group: 1,
                     isDestructive: true) {
                if !NSEvent.isHeldKey { make(.setDeleted(true), of: chosen) }
            },
        ]
    }

    private func run(_ command: LoginCommand, on item: VaultItem?, chosen: [Credential]) {
        if command == .showActions, item != nil || !chosen.isEmpty {
            toggleActions()
        } else if !chosen.isEmpty {
            guard let action = actions(for: chosen).first(where: { $0.shortcut == command.shortcut && $0.shortcut != nil })
            else { return NSSound.beep() }
            if showsActions { closeActions() }
            action.perform()
            // The tags of one item are in its editor.
        } else if case .login(let credential) = item,
                  let action = action(command == .editTags ? .edit : command, for: credential) {
            if showsActions { closeActions() }
            action.perform()
        } else {
            NSSound.beep()
        }
    }

    private func select(_ item: VaultItem) {
        model.session.noteActivity()
        let items = sections.flatMap(\.items), modifiers = NSEvent.modifierFlags
        if case .login(let credential) = item, modifiers.contains(.shift) {
            extendChoice(to: .login(credential.id))
        } else if case .login(let credential) = item, modifiers.contains(.command) {
            selection = .login(choice.toggle(credential.id, selected: selectedLogin(in: items)))
        } else {
            choose(item.id)
        }
        focusSearch()
        if case .tool(let tool) = item { open(tool) }
    }

    /// A double click. Two quick clicks that choose several items are none.
    private func open(_ item: VaultItem) {
        if NSEvent.modifierFlags.isDisjoint(with: [.shift, .command]) { actions(for: item).first?.perform() }
    }

    private func open(_ tool: VaultTool) {
        showsActions = false
        self.tool = tool
    }

    private func goBack() {
        tool = nil
        showsActions = false
    }

    /// Shows an item that was just saved, whatever the search and filter were.
    private func show(_ id: UUID) {
        goBack()
        if let credential = model.credential(id) {
            if !credential.matches(search) { search = "" }
            filter = filter.showing(credential)
        }
        choose(.login(id))
    }

    private func website(of item: Credential) -> URL? {
        item.kind == .login ? item.urls.value.lazy.compactMap(openableURL).first : nil
    }

    /// Opens the page of `website` to change the password, or the website itself if it does not say where that is.
    private func openPasswordPage(of website: URL) {
        model.session.noteActivity()
        passwordPageSearch?.cancel()
        status.show("Asking the website…")
        passwordPageSearch = Task {
            let page = await ChangePasswordPage().address(for: website)
            guard !Task.isCancelled, model.session.vault != nil else { return }
            status.show(page == nil ? "Opened the website itself" : "Opened the password page")
            openURL(page ?? website)
        }
    }

    private func saveNetworkName(_ name: String, in id: UUID) -> Bool {
        guard let item = model.credential(id) else { return false }
        var draft = CredentialDraft(item)
        draft.setNetworkName(name)
        do {
            try model.session.update(id, to: draft)
            return true
        } catch {
            errorMessage = ErrorText.message(for: error)
            return false
        }
    }

    private func copy(_ value: String, _ name: String, of id: UUID) {
        let copied = model.copy(value)
        if copied { model.noteUse(of: id) }
        confirmCopy(copied ? name : nil)
    }

    /// Without a name the copy failed, which an alert says; an earlier "Copied" is no longer true then.
    private func confirmCopy(_ name: String?) {
        if let name { status.show("Copied \(name)") } else { status.clear() }
    }

    private func setFavorite(_ isFavorite: Bool, for id: UUID) {
        choose(.login(id))
        reportingErrors(to: $errorMessage) { try model.session.setFavorite(isFavorite, for: id) }
    }

    /// The status line says what was done and offers to undo it.
    private func make(_ change: ItemChange) {
        let items = sections.flatMap(\.items), id = VaultItem.ID.login(change.id)
        let isCurrent = current(in: items)?.id == id
        reportingErrors(to: $errorMessage) {
            try change.make(in: model.session)
            if case .delete = change {
                if isCurrent { choose(VaultItem.selection(afterRemoving: id, from: items)) }
            } else {
                choose(id)
            }
            status.show(change.message) { undo(change) }
        }
    }

    private func undo(_ change: ItemChange) {
        do {
            try change.undo(in: model.session)
            choose(.login(change.id))
        } catch {
            errorMessage = ErrorText.message(for: error)
            // Still to be undone, once what stood in the way is gone.
            status.show(change.message) { undo(change) }
        }
        focusSearch()
    }

    private func addTag(_ typed: String, to chosen: [Credential]) {
        let tag = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tag.isEmpty { make(.addTag(tag), of: chosen) }
    }

    private func make(_ change: ItemEdits.Change, of chosen: [Credential]) {
        let ids = chosen.map(\.id), list = Self.logins(in: sections.flatMap(\.items))
        save(ItemEdits(change, of: ids)) { made in
            if made.ids.isEmpty { status.show(made.message) } else { status.show(made.message) { undo(made) } }
            // Not if the user has moved on meanwhile.
            guard choice.ids == Set(ids) else { return }
            let gone = Set(ids).subtracting(Self.logins(in: sections.flatMap(\.items)))
            if !gone.isEmpty, let next = ItemChoice.neighbor(of: gone, in: list) { selection = .login(next) }
        }
    }

    private func undo(_ made: ItemEdits) {
        save(made.undo) { undone in
            // The filter or the search may hide some of them: what is not seen is not chosen either.
            let visible = Self.logins(in: sections.flatMap(\.items)).filter(Set(undone.ids).contains)
            choice = ItemChoice(visible)
            if let first = visible.first { selection = .login(first) }
            focusSearch()
        } failed: {
            status.show(made.message) { undo(made) }
        }
    }

    // MARK: Tags of the whole vault

    /// The filter goes with the tag it shows, and so do the words of the kept searches.
    private func renameTag(_ old: String, to new: String) {
        changeTag(old, .renameTag(old, to: new), filter: (.tag(old), .tag(new)))
    }

    private func removeTag(_ tag: String) { changeTag(tag, .removeTag(tag), filter: (.tag(tag), .all)) }

    private func changeTag(_ tag: String, _ change: ItemEdits.Change, filter move: (from: VaultFilter, to: VaultFilter)) {
        let ids = (model.items + model.recentlyDeleted).filter { $0.tags.value.contains(tag) }.map(\.id)
        let follows = filter == move.from
        // Before the save, which takes the old tag out of the menu.
        if follows { filter = move.to }
        save(ItemEdits(change, of: ids)) { made in
            var renamed: KeptSearches.TagRename?
            if case .renameTag(let old, let new) = change, !made.ids.isEmpty {
                reportingErrors(to: $errorMessage) { renamed = try model.keptSearches.renameTag(old, to: new) }
            }
            status.show(made.message) { undoTag(made, renamed, filter: follows ? (move.to, move.from) : nil) }
        } failed: {
            if follows { filter = move.from }
        }
    }

    private func undoTag(_ made: ItemEdits, _ renamed: KeptSearches.TagRename?,
                         filter move: (from: VaultFilter, to: VaultFilter)?) {
        let follows = move.map { filter == $0.from } ?? false
        if let move, follows { filter = move.to }
        save(made.undo) { _ in
            if let renamed { reportingErrors(to: $errorMessage) { try model.keptSearches.undo(renamed) } }
        } failed: {
            if let move, follows { filter = move.from }
            status.show(made.message) { undoTag(made, renamed, filter: move) }
        }
    }

    /// All of `edits` or, with an alert, none.
    private func save(_ edits: ItemEdits, then: @escaping @MainActor (ItemEdits) -> Void,
                      failed: @escaping @MainActor () -> Void = {}) {
        let earlier = change
        change = Task {
            await earlier?.value
            do {
                then(try await model.session.make(edits))
            } catch {
                errorMessage = "Nothing was changed. \(ErrorText.message(for: error))"
                failed()
            }
        }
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
            .fileDialogMessage("Choose a 1Password .1pux file, a 1Password 7 .1pif file or folder, a Bitwarden .json file, a Proton Pass or Dashlane .zip file, a KeePass .kdbx file, or a CSV file.")
    }
}
#endif
