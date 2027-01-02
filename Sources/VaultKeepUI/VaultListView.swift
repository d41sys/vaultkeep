#if os(iOS)
import SwiftUI
import VaultCore
import VaultPlatform

/// The unlocked app on iPhone and iPad. The Mac has its own `MainView`.
struct MainView: View {
    let model: AppModel

    private enum Screen: Hashable { case items, paste, devices, settings }

    @State private var screen = Screen.items

    var body: some View {
        TabView(selection: $screen) {
            Tab("Items", systemImage: "key.fill", value: Screen.items) {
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
}

struct VaultListView: View {
    let model: AppModel

    private enum EditorTarget: Identifiable {
        case new(CredentialDraft)
        case edit(Credential)
        case copy(Credential)
        /// A form that a lock closed.
        case unsaved(UnsavedForm.Contents)

        var id: String {
            switch self {
            case .new: "new"
            case .edit(let credential): credential.id.uuidString
            case .copy: "copy"
            case .unsaved: "unsaved"
            }
        }
    }

    @State private var search = ""
    @State private var filter = VaultFilter.all
    @State private var kept = KeptSearchState()
    @State private var selection: UUID?
    @State private var editor: EditorTarget?
    @State private var large: LargeSecret?
    @State private var errorMessage: String?
    @State private var status = VKStatus()

    private var allTags: [String] { VaultFilter.tags(of: model.items) }

    private var filtered: [Credential] {
        let query = ItemSearch(search)
        return filter.shown(of: model.items).filter { $0.matches(query) }.ordered(by: model.loginOrder)
    }

    var body: some View {
        NavigationSplitView {
            list
                .searchable(text: $search, prompt: "Search items")
                .navigationTitle(filter.title)
                .toolbar { toolbar }
        } detail: {
            if let selection, model.credential(selection) != nil {
                CredentialDetailView(model: model, id: selection, onEdit: {
                    editor = model.credential(selection).map(EditorTarget.edit)
                }, onToggleFavorite: {
                    if let credential = model.credential(selection) { toggleFavorite(credential) }
                }, onToggleArchive: {
                    if let credential = model.credential(selection) { toggleArchive(credential) }
                }, onShowLarge: { large = $0 }, onDelete: {
                    make(.delete(selection))
                })
                .id(selection)
            } else {
                ContentUnavailableView("No item selected", systemImage: "key",
                                       description: Text("Choose an item to see its details."))
            }
        }
        .vkStatusBanner(status)
        .onAppear { editor = model.unsavedForm.takeBack().map(EditorTarget.unsaved) }
        .onChange(of: search) { model.session.noteActivity() }
        .onChange(of: model.loginOrder) { model.session.noteActivity() }
        .onChange(of: selection) { model.session.noteActivity() }
        .onChange(of: allTags) { _, tags in
            if case .tag(let tag) = filter, !tags.contains(tag) { filter = .all }
        }
        .onChange(of: filter) { model.session.noteActivity() }
        .modifier(KeptSearchSheets(model: model, filter: $filter, state: $kept, status: status))
        .onChange(of: large?.id) { model.session.noteActivity() }
        .sheet(item: $large) { secret in
            LargeSecretView(secret: secret, isLocked: model.session.vault == nil)
                .privacyCover()
        }
        .sheet(item: $editor) { target in
            Group {
                switch target {
                case .new(let draft):
                    CredentialEditorView(model: model, existing: nil, prefill: draft, onSaved: show)
                case .edit(let credential):
                    CredentialEditorView(model: model, existing: credential, onSaved: show)
                case .copy(let credential):
                    CredentialEditorView(model: model, copying: credential, onSaved: show)
                case .unsaved(let form):
                    CredentialEditorView(model: model, unsaved: form, onSaved: show)
                }
            }
            .privacyCover()
        }
        .errorAlert($errorMessage)
    }

    @ViewBuilder
    private var list: some View {
        let items = filtered
        let favorites = items.filter(\.favorite.value)
        let others = items.filter { !$0.favorite.value }
        List(selection: $selection) {
            if filter == .kind(.card), search.allSatisfy(\.isWhitespace) {
                ExpiringCardsLine(model: model, status: status) { search = "is:expiring" }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
            if !favorites.isEmpty {
                Section("Favorites") {
                    ForEach(favorites) { row($0) }
                }
            }
            if !others.isEmpty {
                Section(favorites.isEmpty ? "Items" : "Other items") {
                    ForEach(others) { row($0) }
                }
            }
        }
        .overlay {
            if model.items.isEmpty {
                ContentUnavailableView {
                    Label("No items yet", systemImage: "key")
                } description: {
                    Text("Add a login, a secure note or a card, or paste a login in the Paste tab.")
                } actions: {
                    Button("New Login") { editor = .new(CredentialDraft()) }
                }
            } else if items.isEmpty {
                if search.allSatisfy(\.isWhitespace) {
                    ContentUnavailableView(filter.emptyTitle(for: model.items), systemImage: filter.systemImage)
                } else {
                    ContentUnavailableView.search(text: search)
                }
            }
        }
    }

    private func row(_ credential: Credential) -> some View {
        NavigationLink(value: credential.id) {
            CredentialRow(credential: credential)
        }
        .swipeActions(edge: .trailing) {
            Button {
                make(.delete(credential.id))
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .tint(.red)
            Button {
                toggleArchive(credential)
            } label: {
                Label(credential.archived.value ? "Unarchive" : "Archive",
                      systemImage: credential.archived.value ? "tray.and.arrow.up" : "archivebox")
            }
            .tint(.purple)
            Button {
                toggleFavorite(credential)
            } label: {
                Label(credential.favorite.value ? "Unfavorite" : "Favorite",
                      systemImage: credential.favorite.value ? "star.slash" : "star")
            }
            .tint(.yellow)
        }
        .swipeActions(edge: .leading) {
            ForEach(ItemCopy.allCases.prefix(2), id: \.self) { copy in
                if let source = copy.source(in: credential) {
                    Button("Copy \(source.name)", systemImage: copy.systemImage(for: credential.kind)) {
                        model.copy(source.value())
                    }
                    .tint(copy == .main ? .blue : .indigo)
                }
            }
        }
        .contextMenu {
            ForEach(ItemCopy.allCases, id: \.self) { copy in
                if let source = copy.source(in: credential) {
                    Button("Copy \(source.name)", systemImage: copy.systemImage(for: credential.kind)) {
                        model.copy(source.value())
                    }
                }
            }
            Divider()
            Button(credential.favorite.value ? "Remove from favorites" : "Add to favorites",
                   systemImage: credential.favorite.value ? "star.slash" : "star") { toggleFavorite(credential) }
            Button("Edit", systemImage: "pencil") { editor = .edit(credential) }
            Button("Duplicate…", systemImage: "plus.square.on.square") { editor = .copy(credential) }
            Button(credential.archived.value ? "Unarchive" : "Archive",
                   systemImage: credential.archived.value ? "tray.and.arrow.up" : "archivebox") { toggleArchive(credential) }
            Button("Delete", systemImage: "trash", role: .destructive) { make(.delete(credential.id)) }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu("New item", systemImage: "plus") {
                ForEach(ItemKind.allCases, id: \.self) { kind in
                    Button("New \(kind.title)", systemImage: kind.systemImage) {
                        editor = .new(CredentialDraft(kind: kind))
                    }
                    .keyboardShortcut(kind.newShortcut)
                }
                NewWithFieldsMenu(model: model) { editor = .new(CredentialDraft($0)) }
            }
        }
        ToolbarItem {
            Menu {
                Picker("Show", selection: $filter) {
                    ForEach(VaultFilter.fixed, id: \.self) { Label($0.title, systemImage: $0.systemImage).tag($0) }
                }
                .pickerStyle(.inline)
                if !allTags.isEmpty {
                    Picker("Tags", selection: $filter) {
                        ForEach(allTags, id: \.self) { Label($0, systemImage: "tag").tag(VaultFilter.tag($0)) }
                    }
                    .pickerStyle(.inline)
                }
                Section {
                    KeptSearchMenuItems(model: model, filter: Binding(get: { filter }, set: {
                        filter = $0
                        search = ""
                    }), state: $kept, words: ItemSearch(search).isEmpty || filtered.isEmpty ? nil
                        : filter.words(with: search.trimmingCharacters(in: .whitespacesAndNewlines)))
                }
                LoginOrderPicker(order: Bindable(model).loginOrder)
                    .pickerStyle(.inline)
            } label: {
                Label(filter == .all ? "Filter and sort" : filter.title,
                      systemImage: filter == .all ? "line.3.horizontal.decrease.circle"
                                                  : "line.3.horizontal.decrease.circle.fill")
            }
        }
        ToolbarItem {
            Button("Lock", systemImage: "lock", action: model.lockVault)
        }
    }

    private func toggleFavorite(_ credential: Credential) {
        reportingErrors(to: $errorMessage) {
            try model.session.setFavorite(!credential.favorite.value, for: credential.id)
        }
    }

    private func toggleArchive(_ credential: Credential) {
        make(.setArchived(credential.id, !credential.archived.value))
    }

    /// The banner says what was done and offers to undo it.
    private func make(_ change: ItemChange) {
        reportingErrors(to: $errorMessage) {
            try change.make(in: model.session)
            if case .delete(let id) = change, selection == id { selection = nil }
            status.show(change.message) {
                reportingErrors(to: $errorMessage) { try change.undo(in: model.session) }
            }
        }
    }

    /// Shows an item that was just saved, whatever the filter was.
    private func show(_ id: UUID) {
        if let item = model.credential(id) { filter = filter.showing(item) }
        selection = id
    }
}

// MARK: - Credential Row

struct CredentialRow: View {
    let credential: Credential
    /// At the end of the row, in place of the marks.
    var note: String?

    var body: some View {
        let subtitle = credential.subtitle
        HStack(spacing: 11) {
            MonogramAvatar(credential, size: .medium)
            VStack(alignment: .leading, spacing: 2) {
                Text(credential.displayTitle)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                if !subtitle.text.isEmpty {
                    Text(subtitle.text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .accessibilityLabel(subtitle.spoken)
                }
            }
            Spacer(minLength: 4)
            if let note {
                Text(note)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                marks
            }
        }
    }

    private var marks: some View {
        HStack(spacing: 6) {
            ExpiryMark(item: credential)
                .font(.caption)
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
}
#endif
