import SwiftUI
import VaultCore

/// What was deleted in the last 30 days, newest first. It shows what tells the items apart and none of their secrets.
struct RecentlyDeletedView: View {
    let model: AppModel
    #if os(macOS)
    let status: VKStatus
    let onBack: () -> Void
    #else
    @State private var status = VKStatus()
    #endif

    /// Waiting for the user's word. Items deleted elsewhere while the question is open are not in it.
    @State private var removal: RemovalQuestion?
    @State private var errorMessage: String?

    private static let note = "Items are kept for \(Credential.daysInTrash) days. Backups and encrypted copies can hold them for longer."

    var body: some View {
        let items = model.recentlyDeleted
        content(items)
            .asksToRemove($removal, remove: remove)
            .errorAlert($errorMessage)
    }

    #if os(macOS)
    private func content(_ items: [Credential]) -> some View {
        VStack(spacing: 0) {
            VKPageHeader(title: VaultTool.deleted.title, onBack: onBack) {}
            Group {
                if items.isEmpty {
                    RecentlyDeletedMessage()
                } else {
                    RecentlyDeletedList(items: items, putBack: putBack) { removal = .one($0) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .vkBelowHeader()
            VKActionBar(actions: items.isEmpty ? [] : [
                VKAction(title: "Empty…", systemImage: "trash", shortcut: .init(.delete, modifiers: [.shift, .command]),
                         isDestructive: true) { removal = .all(items) },
            ]) {
                VKStatusSwitcher(status: status) {
                    VKBarTitle(title: Self.note, systemImage: VaultTool.deleted.systemImage)
                }
            }
        }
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
        reportingErrors(to: $errorMessage) {
            try model.session.restore(item.id)
            status.show("Put back “\(item.displayTitle)”")
        }
    }

    private func remove(_ ids: [UUID]) {
        reportingErrors(to: $errorMessage) {
            try model.session.remove(ids)
            status.show(ids.count == 1 ? "Deleted for good" : "Deleted \(ids.count) items for good")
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
    let putBack: (Credential) -> Void
    let delete: (Credential) -> Void

    var body: some View {
        VKPageScroll {
            LazyVStack(spacing: 0) {
                ForEach(items) { item in
                    RecentlyDeletedRow(item: item, putBack: { putBack(item) }, delete: { delete(item) })
                }
            }
            .padding(VKSpace.inset)
            .vkPageWidth()
        }
    }
}

private struct RecentlyDeletedRow: View {
    let item: Credential
    let putBack: () -> Void
    let delete: () -> Void

    var body: some View {
        let daysLeft = item.daysLeftText()
        LoginRow(credential: item, accountAlignment: .leading) {} trailing: {
            Text(daysLeft)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .accessibilityLabel("\(item.kind.title), \(daysLeft)")
            HStack(spacing: 0) {
                VKIconButton(title: "Put back", systemImage: "arrow.uturn.backward", action: putBack)
                VKIconButton(title: "Delete now…", systemImage: "trash", action: delete)
            }
            .padding(.trailing, VKLayout.rowEndPadding(for: VKLayout.iconButton))
        }
        .padding(.horizontal, VKSpace.inset)
        .frame(height: VKLayout.rowHeight)
        .vkHoverFill(cornerRadius: VKRadius.md)
        .contextMenu {
            Button("Put Back", systemImage: "arrow.uturn.backward", action: putBack)
            Divider()
            Button("Delete Now…", systemImage: "trash", role: .destructive, action: delete)
        }
    }
}
#endif
