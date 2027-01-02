#if os(macOS)
import SwiftUI
import VaultCore

/// A tag and how many items have it, those in the archive too.
struct TagUse: Identifiable, Equatable {
    let tag: String
    let count: Int

    var id: String { tag }

    static func all(in items: [Credential]) -> [TagUse] {
        Dictionary(items.flatMap { Set($0.tags.value) }.map { ($0, 1) }, uniquingKeysWith: +)
            .map { TagUse(tag: $0.key, count: $0.value) }
            .sorted { $0.tag.localizedStandardCompare($1.tag) == .orderedAscending }
    }
}

/// Every tag of the vault, to rename it, make two one, or remove it from all items.
struct ManageTagsView: View {
    let items: [Credential]
    let status: VKStatus
    let onActivity: () -> Void
    let onRename: (_ old: String, _ new: String) -> Void
    let onRemove: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection: String?
    @FocusState private var isListFocused: Bool
    /// The tag that gets a new name.
    @State private var renaming: String?
    @State private var newName = ""
    /// Two tags that become one if the user agrees.
    @State private var merge: (old: String, new: String)?

    var body: some View {
        let tags = TagUse.all(in: items)
        let current = tags.first { $0.id == selection }
        VStack(spacing: 0) {
            HStack(spacing: VKSpace.sm) {
                Text("Tags")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                // Here, because the bar has no room for both tags beside its three actions.
                VKStatusSwitcher(status: status) {}
            }
            .padding(.leading, VKSpace.lg)
            .padding(.trailing, VKSpace.inset)
            .frame(height: VKLayout.headerHeight)
            Divider()
            Group {
                if tags.isEmpty {
                    VKMessage(title: "No tags", message: "Add one to an item in its editor.", systemImage: "tag")
                } else {
                    TagUseList(tags: tags, selection: selection, actions: actions) { select($0.id) }
                        .focusable(interactions: .edit)
                        .focusEffectDisabled()
                        .focused($isListFocused)
                        .focusedOnAppear($isListFocused)
                        .vkMovesSelection(from: selection, in: tags.map(\.id), select: select)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            VKActionBar(actions: (current.map(actions) ?? []) + [
                VKAction(title: "Done", systemImage: "checkmark", shortcut: .cancelAction) { dismiss() },
            ]) {
                VKBarTitle(title: tags.count == 1 ? "1 tag" : "\(tags.count) tags", systemImage: "tag")
            }
        }
        .frame(width: VKLayout.tagsWidth, height: VKLayout.tagsHeight)
        .onAppear { if selection == nil { selection = tags.first?.id } }
        .onChange(of: newName, onActivity)
        // The new name of a tag is another row, and one that is gone leaves its place to the next.
        .onChange(of: tags.map(\.id)) { old, new in
            guard let selection, !new.contains(selection) else { return }
            self.selection = new.first { !old.contains($0) } ?? old.neighbor(of: selection).flatMap { new.contains($0) ? $0 : nil }
        }
        .alert("Rename “\(renaming ?? "")”", isPresented: isPresented($renaming), presenting: renaming) { tag in
            TextField("Name", text: $newName)
            Button("Rename") { rename(tag) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Every item with this tag gets the new name.")
        }
        .confirmationDialog("Make “\(merge?.old ?? "")” and “\(merge?.new ?? "")” one tag?",
                            isPresented: isPresented($merge), titleVisibility: .visible, presenting: merge) { merge in
            Button("Make One Tag") { onRename(merge.old, merge.new) }
        } message: { merge in
            Text("There is a tag “\(merge.new)” already. Every item with “\(merge.old)” gets it instead.")
        }
    }

    private func isPresented<Value>(_ value: Binding<Value?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    private func select(_ tag: String) {
        onActivity()
        selection = tag
        isListFocused = true
    }

    private func actions(_ use: TagUse) -> [VKAction] {
        let tag = use.tag
        return [
            VKAction(title: "Rename…", systemImage: "pencil", shortcut: .init(.return, modifiers: [])) {
                onActivity()
                selection = tag
                newName = tag
                renaming = tag
            },
            VKAction(title: "Remove", systemImage: "trash", shortcut: LoginCommand.delete.shortcut, group: 1,
                     isDestructive: true) {
                // It can be undone, but holding the keys must not remove the next one too.
                if !NSEvent.isHeldKey { onRemove(tag) }
            },
        ]
    }

    private func rename(_ old: String) {
        let new = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !new.isEmpty, new != old else { return }
        if TagUse.all(in: items).contains(where: { $0.tag == new }) {
            // Once the first question is closed.
            Task { merge = (old, new) }
        } else {
            onRename(old, new)
        }
    }
}

/// The list itself, apart from what it is used for.
private struct TagUseList: View {
    let tags: [TagUse]
    let selection: String?
    let actions: (TagUse) -> [VKAction]
    let onSelect: (TagUse) -> Void

    var body: some View {
        VKSelectableList(rows: VKSelectableRows(sections: [VKRowSection(items: tags)], selection: selection,
                                                onSelect: onSelect, onOpen: { actions($0).first?.perform() }) { use, _ in
            HStack(spacing: VKSpace.xs) {
                Image(systemName: "tag")
                    .font(.callout)
                    .foregroundStyle(.tint)
                    .frame(width: VKLayout.rowIcon, height: VKLayout.rowIcon)
                    .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.xs))
                Text(use.tag)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(use.count == 1 ? "1 item" : "\(use.count) items")
                    .monospacedDigit()
                    .fontWeight(.regular)
                    .foregroundStyle(.secondary)
                HStack(spacing: 0) {
                    ForEach(actions(use)) { action in
                        VKIconButton(title: action.title, systemImage: action.systemImage, action: action.perform)
                    }
                }
                .padding(.trailing, VKLayout.rowEndPadding(for: VKLayout.iconButton))
            }
            .lineLimit(1)
        } menu: { use in
            VKActionMenuItems(actions: actions(use))
        })
    }
}
#endif
