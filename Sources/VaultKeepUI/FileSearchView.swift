#if os(macOS)
import SwiftUI
import VaultCore
import VaultPlatform

/// The files of a folder that hold passwords in plain text, to look at or delete.
struct FileSearchView: View {
    let search: FileSearch
    let status: VKStatus
    let onActivity: () -> Void
    let onBack: () -> Void

    @State private var selection: URL?
    @State private var picks = false
    @State private var deleting: FileSearch.Found?
    @State private var problem: String?
    @FocusState private var isFocused: Bool

    var body: some View {
        let found = search.found, current = found.first { $0.id == selection }
        VStack(spacing: 0) {
            VKPageHeader(title: VaultTool.files.title, onBack: onBack) {
                if search.phase == .searching {
                    Button("Stop", action: search.stop)
                        .buttonStyle(.vkSecondary)
                        .keyboardShortcut(".", modifiers: .command)
                        .help("Stop looking (⌘.)")
                } else if search.phase != .idle {
                    Button("Choose Folder…") { picks = true }
                        .buttonStyle(.vkSecondary)
                }
            }
            Group {
                if search.phase == .idle {
                    VStack(spacing: 0) {
                        VKMessage(title: "Find passwords in files",
                                  message: "Old exports, notes and .env files can hold passwords that anyone who uses this Mac can read. VaultKeep looks only in the folder you choose.",
                                  systemImage: VaultTool.files.systemImage)
                        Button("Choose Folder…") { picks = true }
                            .buttonStyle(.vk(isPrimary: true, fillsWidth: false))
                            .keyboardShortcut(.defaultAction)
                    }
                } else if found.isEmpty, search.phase != .searching {
                    VKMessage(title: search.phase == .done ? "No passwords found" : "Nothing found so far",
                              message: [summary, notRead].compactMap(\.self).joined(separator: " "), systemImage: VaultTool.files.systemImage)
                } else if found.isEmpty {
                    ProgressView().controlSize(.small)
                } else {
                    VKSelectableList(rows: rows(found), isPage: true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .vkBelowHeader()
            VKActionBar(actions: current.map(actions) ?? []) {
                VKStatusSwitcher(status: status) {
                    VKBarTitle(title: search.phase == .idle ? "Nothing leaves this Mac" : found.isEmpty ? summary : [summary, notRead].compactMap(\.self).joined(separator: " "),
                               systemImage: VaultTool.files.systemImage)
                }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .focusedOnAppear($isFocused)
        .vkMovesSelection(from: selection, in: found.map(\.id)) {
            selection = $0
            onActivity()
        }
        .fileImporter(isPresented: $picks, allowedContentTypes: [.folder]) { result in
            isFocused = true
            do {
                search.search(try result.get())
                selection = nil
            } catch {
                problem = ErrorText.message(for: error)
            }
        }
        .alert("Delete “\(deleting?.name ?? "")”?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { file in
            Button("Delete", role: .destructive) { delete(file) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It is deleted at once and does not go to the Trash. Backups of this Mac may still have it.")
        }
        .errorAlert($problem)
        .onChange(of: search.phase) { if search.phase == .done { announce("\(summary) \(found.count) found.") } }
        .onDisappear(perform: search.close)
    }

    private var summary: String {
        let files = search.looked == 1 ? "1 file" : "\(search.looked.formatted()) files"
        return switch search.phase {
        case .idle: ""
        case .searching: "Looking: \(files)"
        case .stopped: "Stopped after \(files)."
        case .done: "Looked through \(files)."
        }
    }

    /// Never passed over in silence.
    private var notRead: String? {
        let parts = [search.unreadable == 0 ? nil : "\(search.unreadable.formatted()) could not be read.",
                     search.elsewhere == 0 ? nil : "\(search.elsewhere.formatted()) only in iCloud were left out."].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private func rows(_ found: [FileSearch.Found]) -> VKSelectableRows<FileSearch.Found, some View, some View> {
        VKSelectableRows(sections: [VKRowSection(items: found)], selection: selection, onSelect: { selection = $0.id },
                         onOpen: show) { file, _ in
            FoundFileRow(file: file, actions: actions(file))
        } menu: { file in
            VKActionMenuItems(actions: actions(file))
        }
    }

    private func actions(_ file: FileSearch.Found) -> [VKAction] {
        [VKAction(title: "Show in Finder", systemImage: "folder", shortcut: .init(.return, modifiers: [])) { show(file) },
         VKAction(title: "Delete…", systemImage: "trash", shortcut: .init("x", modifiers: .control), group: 1, isDestructive: true) {
             onActivity()
             deleting = file
         }]
    }

    private func show(_ file: FileSearch.Found) {
        onActivity()
        NSWorkspace.shared.activateFileViewerSelecting([file.url])
    }

    private func delete(_ file: FileSearch.Found) {
        let next = search.found.map(\.id).neighbor(of: file.id)
        do {
            let isDeleted = try search.delete(file)
            if selection == file.id { selection = next }
            if isDeleted {
                status.show("Deleted \(file.name)")
            } else {
                problem = "“\(file.name)” is no longer where it was found, so nothing was deleted. If it was moved or renamed, it still exists. Search again to find it."
            }
        } catch FileSearch.DeleteError.changed {
            problem = "“\(file.name)” was changed since it was found, so it was not deleted. Look at it first, or search the folder again."
        } catch {
            problem = "“\(file.name)” was not deleted. \(ErrorText.message(for: error))"
        }
        isFocused = true
    }
}

private struct FoundFileRow: View {
    let file: FileSearch.Found
    let actions: [VKAction]

    var body: some View {
        HStack(spacing: VKSpace.xs) {
            Image(systemName: "doc.text")
                .font(.callout)
                .foregroundStyle(.tint)
                .frame(width: VKLayout.rowIcon, height: VKLayout.rowIcon)
                .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.xs))
                .accessibilityHidden(true)
            Text(file.name)
                .truncationMode(.middle)
                .layoutPriority(1)
            Text(file.place)
                .fontWeight(.regular)
                .foregroundStyle(.secondary)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(file.url.path(percentEncoded: false))
            Text(file.secrets.summary)
                .font(.callout)
                .fontWeight(.regular)
                .foregroundStyle(.secondary)
                .fixedSize()
            HStack(spacing: 0) {
                ForEach(actions) { action in
                    VKIconButton(title: action.title, systemImage: action.systemImage, action: action.perform)
                }
            }
            .padding(.trailing, VKLayout.rowEndPadding(for: VKLayout.iconButton))
        }
        .lineLimit(1)
    }
}

extension FileSecrets {
    /// What kind of secrets and how many, never one of them.
    var summary: String {
        func count(_ number: Int, _ one: String, _ many: String) -> String { number == 1 ? "1 \(one)" : "\(number.formatted()) \(many)" }
        switch export {
        case .onePassword: return "1Password export"
        case .bitwarden: return "Bitwarden export"
        case .protonPass: return "Proton Pass export"
        case .dashlane: return "Dashlane export"
        case .keePass: return "KeePass export"
        case .table(let app, let rows):
            return "\(app.map { "\($0) export" } ?? "Table"), \(count(rows, "password", "passwords"))"
        case nil: break
        }
        return [settings > 0 ? count(settings, "secret setting", "secret settings") : nil,
                vaultPasswords > 0 ? "\(count(vaultPasswords, "password", "passwords")) of your vault" : nil]
            .compactMap(\.self).joined(separator: ", ")
    }
}
#endif
