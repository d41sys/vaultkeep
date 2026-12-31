#if os(iOS)
import SwiftUI
import VaultCore
import VaultPlatform

/// The unlocked app on iPhone and iPad. The Mac has its own `MainView`.
struct MainView: View {
    let model: AppModel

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
}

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
        let query = SearchQuery(search)
        return model.credentials.ordered(by: model.loginOrder).filter { credential in
            (tagFilter.map { credential.tags.value.contains($0) } ?? true) && credential.matches(query)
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
                CredentialDetailView(model: model, id: selection, onEdit: {
                    editor = model.credential(selection).map(EditorTarget.edit)
                }, onToggleFavorite: {
                    if let credential = model.credential(selection) { toggleFavorite(credential) }
                })
                .id(selection)
            } else {
                ContentUnavailableView("No login selected", systemImage: "key",
                                       description: Text("Choose a login to see its details."))
            }
        }
        .onChange(of: search) { model.session.noteActivity() }
        .onChange(of: model.loginOrder) { model.session.noteActivity() }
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
                LoginOrderPicker(order: Bindable(model).loginOrder)
                    .pickerStyle(.inline)
            } label: {
                Label(tagFilter ?? "Filter and sort",
                      systemImage: tagFilter == nil ? "line.3.horizontal.decrease.circle"
                                                    : "line.3.horizontal.decrease.circle.fill")
            }
        }
        ToolbarItem {
            Button("Lock", systemImage: "lock", action: model.lockVault)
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

// MARK: - Credential Row

struct CredentialRow: View {
    let credential: Credential

    private var subtitle: String? {
        if !credential.username.value.isEmpty { return credential.username.value }
        return credential.primaryHost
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
    }
}
#endif
