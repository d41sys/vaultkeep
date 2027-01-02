import SwiftUI
import VaultCore
import VaultPlatform

/// What a list of items holds to keep searches and to choose them again.
struct KeptSearchState {
    enum Sheet: Identifiable {
        /// Asks for a name for these words.
        case name(String)
        case edit

        var id: String {
            switch self {
            case .name: "name"
            case .edit: "edit"
            }
        }
    }

    var sheet: Sheet?
    var saysFull = false
    /// How many items each of them finds. They are counted apart from the list, which must not wait for it.
    fileprivate(set) var counts: [UUID: Int] = [:]

    var isOpen: Bool { sheet != nil || saysFull }

    /// Asks for a name for `words`, or says that there is no room.
    mutating func startKeeping(_ words: String, beside kept: [KeptSearch]) {
        if kept.count < KeptSearch.limit { sheet = .name(words) } else { saysFull = true }
    }
}

/// The kept searches in the filter menu, and what can be done with them.
struct KeptSearchMenuItems: View {
    let model: AppModel
    @Binding var filter: VaultFilter
    @Binding var state: KeptSearchState
    /// The search that can be kept now, if there is one.
    let words: String?

    var body: some View {
        let kept = model.keptSearches.all
        if !kept.isEmpty {
            Picker("Kept Searches", selection: $filter) {
                ForEach(kept) { search in
                    Label(state.counts[search.id].map { "\(search.name) (\($0))" } ?? search.name, systemImage: "bookmark")
                        .tag(VaultFilter.kept(search))
                }
            }
            .pickerStyle(.inline)
        }
        Button("Keep This Search…", systemImage: "bookmark") {
            if let words { state.startKeeping(words, beside: kept) }
        }
        .disabled(words == nil)
        if !kept.isEmpty {
            Button("Edit Kept Searches…", systemImage: "pencil") { state.sheet = .edit }
        }
    }
}

/// The sheets for kept searches, and what follows a change to them or to the vault.
struct KeptSearchSheets: ViewModifier {
    let model: AppModel
    @Binding var filter: VaultFilter
    @Binding var state: KeptSearchState
    let status: VKStatus
    var onDismiss: () -> Void = {}

    private struct Counted: Equatable {
        let searches: [KeptSearch]
        let revision: Int
    }

    func body(content: Content) -> some View {
        let kept = model.keptSearches.all
        content
            .sheet(item: $state.sheet, onDismiss: onDismiss) { sheet in
                Group {
                    switch sheet {
                    case .name(let words):
                        KeepSearchView(model: model, words: words) { status.show("Kept the search “\($0)”") }
                    case .edit: EditKeptSearchesView(model: model)
                    }
                }
                .privacyCover()
            }
            .alert("You have \(KeptSearch.limit) kept searches already", isPresented: $state.saysFull) {
                // Once the question is closed.
                Button("Edit Kept Searches…") { Task { state.sheet = .edit } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("That is the most VaultKeep keeps. Remove one to keep another.")
            }
            // The chosen one goes on with its new name and words.
            .onChange(of: kept) {
                guard case .kept(let chosen) = filter else { return }
                filter = kept.first { $0.id == chosen.id }.map(VaultFilter.kept) ?? .all
            }
            .onChange(of: state.isOpen) { model.session.noteActivity() }
            .task(id: Counted(searches: kept, revision: model.session.revision)) {
                let counts = await Self.counts(of: kept, in: model.items)
                if !Task.isCancelled { state.counts = counts }
            }
    }

    /// Away from the main actor: twenty searches through a large vault take longer than a key press may.
    nonisolated static func counts(of searches: [KeptSearch], in items: [Credential]) async -> [UUID: Int] {
        var counts: [UUID: Int] = [:]
        for search in searches where !Task.isCancelled { counts[search.id] = search.items(among: items).count }
        return counts
    }
}

extension KeptSearchProblem {
    /// Said below the fields, before anything is saved.
    var message: String {
        switch self {
        case .tooMany: "You can keep up to \(KeptSearch.limit) searches."
        case .noName: "Give each search a name."
        case .nameTaken: "Give each search a name of its own."
        case .noWords: "Each search needs words to look for."
        }
    }
}

private struct KeptSearchFooter: View {
    let problem: KeptSearchProblem?

    var body: some View {
        Group {
            if let problem {
                Label(problem.message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(VKTextColor.warning)
            }
            Text("Kept searches stay on this device, encrypted with the key of your vault. They are not synced or exported.")
        }
        .vkFooter()
    }
}

/// Asks for the name of a search.
struct KeepSearchView: View {
    let model: AppModel
    let words: String
    let onKeep: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    /// Until the sheet is gone, its own search has the name.
    @State private var isKept = false
    @State private var errorMessage: String?
    @FocusState private var isNameFocused: Bool

    private var problem: KeptSearchProblem? {
        isKept ? nil : (model.keptSearches.all + [KeptSearch(name: name, text: words)]).problem
    }

    var body: some View {
        let problem = problem
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        TextField("Name", text: $name, prompt: Text("Name"))
                            .labelsHidden()
                            .focused($isNameFocused)
                            .vkField("Name of the search")
                            .onSubmit(keep)
                        Text(words)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            #if os(macOS)
                            // Under the words of the field.
                            .padding(.leading, VKSpace.sm)
                            #endif
                    }
                } footer: {
                    // An empty field needs no warning: nothing was typed yet.
                    KeptSearchFooter(problem: problem == .noName ? nil : problem)
                }
            }
            .formStyle(.grouped)
            #if os(macOS)
            .fixedSize(horizontal: false, vertical: true)
            #endif
            .navigationTitle("Keep This Search")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Keep", action: keep)
                        .disabled(problem != nil)
                }
            }
            .onChange(of: name) { model.session.noteActivity() }
        }
        .focusedOnAppear($isNameFocused)
        .errorAlert($errorMessage)
        #if os(macOS)
        .frame(width: VKLayout.tagsWidth)
        #endif
    }

    private func keep() {
        guard !isKept, problem == nil else { return }
        reportingErrors(to: $errorMessage) {
            try model.keptSearches.keep(words, as: name)
            isKept = true
            onKeep(name.trimmingCharacters(in: .whitespacesAndNewlines))
            dismiss()
        }
    }
}

/// The kept searches, to change their names and words and to remove them. Nothing changes before Save.
struct EditKeptSearchesView: View {
    let model: AppModel

    @Environment(\.dismiss) private var dismiss
    @State private var searches: [KeptSearch]
    @State private var errorMessage: String?
    /// Few enough to be as high as they need. More of them scroll.
    @State private var isShort: Bool

    init(model: AppModel) {
        self.model = model
        let kept = model.keptSearches.all
        _searches = State(initialValue: kept)
        _isShort = State(initialValue: kept.count <= 2)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(Array(searches.enumerated()), id: \.element.id) { index, search in
                        KeptSearchRow(search: $searches.element(index, default: search)) {
                            searches.removeAll { $0.id == search.id }
                        }
                    }
                    if searches.isEmpty {
                        Text("No kept searches left. Choose Save to remove them.")
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    KeptSearchFooter(problem: searches.problem)
                }
            }
            .formStyle(.grouped)
            #if os(macOS)
            .fixedSize(horizontal: false, vertical: isShort)
            #endif
            .navigationTitle("Kept Searches")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(searches.problem != nil)
                }
            }
            .onChange(of: searches) { model.session.noteActivity() }
        }
        .errorAlert($errorMessage)
        #if os(macOS)
        .frame(width: VKLayout.tagsWidth, height: isShort ? nil : VKLayout.tagsHeight)
        #endif
    }

    private func save() {
        reportingErrors(to: $errorMessage) {
            try model.keptSearches.replaceAll(with: searches)
            dismiss()
        }
    }
}

private struct KeptSearchRow: View {
    @Binding var search: KeptSearch
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.xxs) {
            TextField("Name", text: $search.name, prompt: Text("Name"))
                .labelsHidden()
                .vkField("Name of the search") {
                    VKIconButton(title: "Remove search", systemImage: "minus.circle", action: onRemove)
                }
            TextField("Words", text: $search.text, prompt: Text("Words to look for"))
                .labelsHidden()
                .plainTextEntry()
                .vkField("Words of the search")
        }
    }
}
