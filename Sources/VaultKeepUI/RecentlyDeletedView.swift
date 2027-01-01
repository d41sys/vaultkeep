import SwiftUI
import VaultCore

/// What was deleted in the last 30 days, newest first. It shows what tells the items apart and none of their secrets.
struct RecentlyDeletedView: View {
    let model: AppModel
    #if os(macOS)
    let status: VKStatus
    let onBack: () -> Void
    /// Whether a sheet is over the page. The menu bar then changes nothing here.
    let isCovered: Bool
    @State private var selection: UUID?
    @FocusState private var isListFocused: Bool
    @Environment(\.controlActiveState) private var controlActiveState
    #else
    @State private var status = VKStatus()
    #endif

    /// Waiting for the user's word. Items deleted elsewhere while the question is open are not in it.
    @State private var removal: RemovalQuestion?
    @State private var errorMessage: String?

    private static let note = "Kept for \(Credential.daysInTrash) days, longer in backups"

    var body: some View {
        let items = model.recentlyDeleted
        content(items)
            .asksToRemove($removal, remove: remove)
            .errorAlert($errorMessage)
    }

    #if os(macOS)
    private func content(_ items: [Credential]) -> some View {
        let current = current(in: items)
        return VStack(spacing: 0) {
            VKPageHeader(title: VaultTool.deleted.title, onBack: onBack) {}
            Group {
                if items.isEmpty {
                    RecentlyDeletedMessage()
                } else {
                    RecentlyDeletedList(items: items, selection: current?.id, actions: { actions(for: $0) }) { select($0.id) }
                        .focusable(interactions: .edit)
                        .focusEffectDisabled()
                        .focused($isListFocused)
                        .focusedOnAppear($isListFocused)
                        .vkMovesSelection(from: current?.id, in: items.map(\.id), select: select)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .vkBelowHeader()
            VKActionBar(actions: items.isEmpty ? [] : (current.map { actions(for: $0, isSelection: true) } ?? []) + [
                VKAction(title: "Empty…", systemImage: "trash", shortcut: .init(.delete, modifiers: [.shift, .command]),
                         isDestructive: true) { removal = .all(model.recentlyDeleted) },
            ]) {
                VKStatusSwitcher(status: status) {
                    VKBarTitle(title: Self.note, systemImage: VaultTool.deleted.systemImage)
                }
            }
        }
        .onChange(of: model.loginCommandRequest) { _, request in
            guard let request, controlActiveState == .key, !isCovered, removal == nil else { return }
            switch (request.command, current) {
            case (.putBack, let item?): putBack(item)
            case (.delete, let item?): removal = .one(item)
            default: NSSound.beep()
            }
        }
    }

    /// The first until the user moves. Once the selected one is gone nothing is, so that the next key does not work on
    /// another.
    private func current(in items: [Credential]) -> Credential? {
        guard let selection else { return items.first }
        return items.first { $0.id == selection }
    }

    private func select(_ id: UUID) {
        model.session.noteActivity()
        selection = id
        isListFocused = true
    }

    /// Those of the selection look up what is selected when they run: a keyboard shortcut can keep the action it had for
    /// the item before.
    private func actions(for item: Credential, isSelection: Bool = false) -> [VKAction] {
        let target = { isSelection ? current(in: model.recentlyDeleted) : item }
        return [
            VKAction(title: LoginCommand.putBack.title(for: item), systemImage: LoginCommand.putBack.systemImage,
                     shortcut: .init(.return, modifiers: [])) {
                // Holding Return must not empty the list.
                if NSEvent.isHeldKey { return }
                if let item = target() { putBack(item) }
            },
            VKAction(title: LoginCommand.delete.title(for: item), systemImage: LoginCommand.delete.systemImage,
                     shortcut: LoginCommand.delete.shortcut, group: 1, isDestructive: true) {
                if let item = target() { removal = .one(item) }
            },
        ]
    }

    /// Selects the item beside the selected one if that is about to go.
    private func moveSelection(from ids: [UUID]) {
        let items = model.recentlyDeleted
        guard let current = current(in: items)?.id, ids.contains(current) else { return }
        selection = ids.count == 1 ? items.map(\.id).neighbor(of: current) : nil
    }
    #else
    private func content(_ items: [Credential]) -> some View {
        List {
            Section {
                ForEach(items) { item in
                    CredentialRow(credential: item, note: item.daysLeftText())
                        .swipeActions(edge: .leading) {
                            Button("Put Back", systemImage: "arrow.uturn.backward") { putBack(item) }
                                .tint(.blue)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("Delete Now", systemImage: "trash") { removal = .one(item) }
                                .tint(.red)
                        }
                        .contextMenu {
                            Button("Put Back", systemImage: "arrow.uturn.backward") { putBack(item) }
                            Button("Delete Now…", systemImage: "trash", role: .destructive) { removal = .one(item) }
                        }
                }
            } footer: {
                if !items.isEmpty {
                    Text(Self.note)
                        .vkFooter()
                }
            }
        }
        .overlay {
            if items.isEmpty { RecentlyDeletedMessage() }
        }
        .navigationTitle("Recently Deleted")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Empty…", role: .destructive) { removal = .all(items) }
                    .disabled(items.isEmpty)
            }
        }
        .vkStatusBanner(status)
    }
    #endif

    private func putBack(_ item: Credential) {
        #if os(macOS)
        moveSelection(from: [item.id])
        #endif
        reportingErrors(to: $errorMessage) {
            try model.session.restore(item.id)
            status.show("Put back “\(item.displayTitle)”" + (item.archived.value ? " in the archive" : ""))
        }
    }

    private func remove(_ ids: [UUID]) {
        #if os(macOS)
        moveSelection(from: ids)
        #endif
        reportingErrors(to: $errorMessage) {
            switch try model.session.remove(ids) {
            case 0: status.show("Nothing deleted: put back on another device")
            case 1: status.show("Deleted for good")
            case let count: status.show("Deleted \(count) items for good")
            }
        }
    }
}

private struct RecentlyDeletedMessage: View {
    var body: some View {
        VKMessage(title: "Nothing deleted",
                  message: "What you delete is kept here for \(Credential.daysInTrash) days, in case you want it back.",
                  systemImage: "trash")
    }
}

/// Items to remove for good.
struct RemovalQuestion {
    let ids: [UUID]
    let title: String

    static func one(_ item: Credential) -> RemovalQuestion {
        RemovalQuestion(ids: [item.id], title: "Delete “\(item.displayTitle)” now?")
    }

    static func all(_ items: [Credential]) -> RemovalQuestion {
        RemovalQuestion(ids: items.map(\.id),
                        title: items.count == 1 ? "Delete the item in Recently Deleted?"
                                                : "Delete all \(items.count) items in Recently Deleted?")
    }
}

private extension View {
    func asksToRemove(_ question: Binding<RemovalQuestion?>, remove: @escaping ([UUID]) -> Void) -> some View {
        confirmationDialog(question.wrappedValue?.title ?? "",
                           isPresented: Binding(get: { question.wrappedValue != nil },
                                                set: { if !$0 { question.wrappedValue = nil } }),
                           titleVisibility: .visible, presenting: question.wrappedValue) { question in
            Button("Delete for Good", role: .destructive) { remove(question.ids) }
        } message: { _ in
            Text("This cannot be undone. Paired devices delete it too. Backups and encrypted copies made before can still hold it.")
        }
    }
}

extension Credential {
    /// Days until an item in Recently Deleted is removed by itself: 0 on the last one.
    func daysLeft(at now: Date = .now, calendar: Calendar = .current) -> Int {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                           to: calendar.startOfDay(for: removalDate)).day ?? 0
        // The clock of another device may be ahead.
        return min(max(days, 0), Self.daysInTrash)
    }

    func daysLeftText(at now: Date = .now, calendar: Calendar = .current) -> String {
        switch daysLeft(at: now, calendar: calendar) {
        case 0: "Last day"
        case 1: "1 day left"
        case let days: "\(days) days left"
        }
    }
}

#if os(macOS)
/// The list itself, apart from the model, so that it only shows what it is given.
struct RecentlyDeletedList: View {
    let items: [Credential]
    let selection: UUID?
    let actions: (Credential) -> [VKAction]
    let onSelect: (Credential) -> Void

    var body: some View {
        VKSelectableList(rows: VKSelectableRows(sections: [VKRowSection(items: items)], selection: selection,
                                                onSelect: onSelect) { item, _ in
            RecentlyDeletedRow(item: item, actions: actions(item))
        } menu: { item in
            VKActionMenuItems(actions: actions(item))
        }, isPage: true)
    }
}

private struct RecentlyDeletedRow: View {
    let item: Credential
    let actions: [VKAction]

    var body: some View {
        let daysLeft = item.daysLeftText()
        LoginRow(credential: item, accountAlignment: .leading) {} trailing: {
            Text(daysLeft)
                .monospacedDigit()
                .fontWeight(.regular)
                .foregroundStyle(.secondary)
                .accessibilityLabel("\(item.kind.title), \(daysLeft)")
            HStack(spacing: 0) {
                ForEach(actions) { action in
                    VKIconButton(title: action.title, systemImage: action.systemImage, action: action.perform)
                }
            }
            .padding(.trailing, VKLayout.rowEndPadding(for: VKLayout.iconButton))
        }
    }
}
#endif
