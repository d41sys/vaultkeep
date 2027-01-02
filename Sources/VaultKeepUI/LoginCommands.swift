#if os(macOS)
import SwiftUI
import VaultCore

/// What the menu bar, the action panel and the action bar can do with the item selected in the main window.
enum LoginCommand: String, CaseIterable {
    case copyMain, copyName, copyCode, copyExpiry, copyPIN, showLarge, showWiFi, openWebsite, changePassword, edit, duplicate,
         editTags, toggleFavorite, toggleArchive, putBack, delete, showActions

    /// In the menu bar, where one title serves every kind of item.
    var title: String {
        switch self {
        case .copyMain: "Copy Password, Number or Text"
        case .copyName: "Copy Username or Name on Card"
        case .copyCode: "Copy One-Time or Security Code"
        case .copyExpiry: "Copy Expiry Date"
        case .copyPIN: "Copy PIN"
        case .showLarge: "Show Password or Number in Large Letters"
        case .showWiFi: "Show Wi-Fi as QR Code"
        case .openWebsite: "Open Website"
        case .changePassword: "Change Password on Website"
        case .edit: "Edit Item…"
        case .duplicate: "Duplicate Item…"
        case .editTags: "Add or Remove Tags…"
        case .toggleFavorite: "Add to or Remove from Favorites"
        case .toggleArchive: "Archive or Unarchive"
        case .putBack: "Put Back Deleted Item"
        case .delete: "Delete Item"
        case .showActions: "Show Actions"
        }
    }

    /// For one item, with the name of what the command works on there.
    func title(for item: Credential) -> String {
        switch (self, item.kind) {
        case (.copyMain, .login): "Copy Password"
        case (.copyMain, .note): "Copy Text"
        case (.copyMain, .card): "Copy Number"
        case (.copyName, .card): "Copy Name on Card"
        case (.copyName, _): "Copy Username"
        case (.copyCode, .card): "Copy Security Code"
        case (.copyCode, _): "Copy One-Time Code"
        case (.showLarge, .card): "Show Number in Large Letters"
        case (.showLarge, _): "Show Password in Large Letters"
        case (.changePassword, _): "Change Password"
        case (.edit, let kind): "Edit \(kind.title)…"
        case (.duplicate, let kind): "Duplicate \(kind.title)…"
        case (.toggleFavorite, _): item.favorite.value ? "Remove from Favorites" : "Add to Favorites"
        case (.toggleArchive, _): item.archived.value ? "Unarchive" : "Archive"
        case (.putBack, _): "Put Back"
        case (.delete, _) where item.isInTrash: "Delete Now…"
        case (.delete, let kind): "Delete \(kind.title)"
        case (.copyExpiry, _), (.copyPIN, _), (.showWiFi, _), (.openWebsite, _), (.editTags, _), (.showActions, _): title
        }
    }

    var systemImage: String {
        switch self {
        case .copyMain: "key"
        case .copyName: "person"
        case .copyCode: "clock"
        case .copyExpiry: "calendar"
        case .copyPIN: "circle.grid.3x3"
        case .showLarge: "textformat.size"
        case .showWiFi: "qrcode"
        case .openWebsite: "globe"
        case .changePassword: "lock.rotation"
        case .edit: "pencil"
        case .duplicate: "plus.square.on.square"
        case .editTags: "tag"
        case .toggleFavorite: "star"
        case .toggleArchive: "archivebox"
        case .putBack: "arrow.uturn.backward"
        case .delete: "trash"
        case .showActions: "command"
        }
    }

    func systemImage(for item: Credential) -> String {
        switch self {
        case .toggleFavorite: item.favorite.value ? "star.slash" : "star"
        case .toggleArchive: item.archived.value ? "tray.and.arrow.up" : "archivebox"
        default: copies?.systemImage(for: item.kind) ?? systemImage
        }
    }

    /// None where Return does it in the window: in the menu bar it would swallow every Return.
    var shortcut: KeyboardShortcut? {
        switch self {
        case .copyMain, .showWiFi, .putBack: nil
        case .copyName: .init(.return, modifiers: .command)
        case .copyCode: .init("c", modifiers: [.option, .command])
        case .copyExpiry: .init("e", modifiers: [.option, .command])
        case .copyPIN: .init("p", modifiers: [.option, .command])
        case .showLarge: .init("l", modifiers: [.option, .command])
        case .openWebsite: .init("o", modifiers: .command)
        case .changePassword: .init("o", modifiers: [.option, .command])
        case .edit: .init("e", modifiers: .command)
        case .duplicate: .init("d", modifiers: .command)
        case .editTags: .init("t", modifiers: [.shift, .command])
        case .toggleFavorite: .init("f", modifiers: [.shift, .command])
        case .toggleArchive: .init("a", modifiers: [.control, .command])
        case .delete: .init("x", modifiers: .control)
        case .showActions: .init("k", modifiers: .command)
        }
    }

    /// The group of the action panel it stands in.
    var group: Int {
        switch self {
        case .copyMain, .copyName, .copyCode, .copyExpiry, .copyPIN, .showLarge, .showWiFi, .openWebsite, .changePassword: 0
        case .edit, .duplicate, .editTags, .toggleFavorite, .toggleArchive: 1
        case .putBack, .delete, .showActions: 2
        }
    }

    /// What a copy command copies. Nil for the other commands.
    var copies: ItemCopy? {
        switch self {
        case .copyMain: .main
        case .copyName: .name
        case .copyCode: .code
        case .copyExpiry: .expiry
        case .copyPIN: .pin
        case .showLarge, .showWiFi, .openWebsite, .changePassword, .edit, .duplicate, .editTags, .toggleFavorite, .toggleArchive,
             .putBack, .delete, .showActions: nil
        }
    }

    func source(in item: Credential) -> (name: String, value: () -> String)? { copies?.source(in: item) }
}

/// A command chosen in the menu bar. The number tells two of the same kind apart.
struct LoginCommandRequest: Equatable {
    let command: LoginCommand
    let number: Int
}

/// "Sort By" in the View menu.
public struct LoginOrderCommands: Commands {
    @Bindable var model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some Commands {
        CommandGroup(before: .toolbar) {
            LoginOrderPicker(order: $model.loginOrder)
        }
    }
}

/// The items to add, for the File menu and the + of the main window. Only the menu bar binds the shortcuts.
public struct NewItemButtons: View {
    let model: AppModel
    let bindsShortcuts: Bool

    public init(model: AppModel, bindsShortcuts: Bool) {
        self.model = model
        self.bindsShortcuts = bindsShortcuts
    }

    public var body: some View {
        ForEach(ItemKind.allCases, id: \.self) { kind in
            Button("New \(kind.title)", systemImage: kind.systemImage) { model.requestNew(kind) }
                .keyboardShortcut(bindsShortcuts ? kind.newShortcut : nil)
        }
        NewWithFieldsMenu(model: model, choose: model.requestNew)
    }
}

/// The Item menu. Its items never change and are never disabled, because SwiftUI does not refresh a closed menu and a
/// stale disabled item blocks its shortcut. The model ignores commands while the vault is locked, and the main window
/// decides what a command applies to.
public struct LoginCommands: Commands {
    let model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some Commands {
        CommandMenu("Item") {
            ForEach(LoginCommand.allCases, id: \.self) { command in
                if [.edit, .putBack, .showActions].contains(command) { Divider() }
                Button(command.title, systemImage: command.systemImage) { model.request(command) }
                    .keyboardShortcut(command.shortcut)
            }
            Divider()
            Button("Manage Tags…", systemImage: "tag.square", action: model.requestTags)
        }
    }
}
#endif
