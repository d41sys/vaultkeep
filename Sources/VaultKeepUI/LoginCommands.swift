#if os(macOS)
import SwiftUI
import VaultCore

/// What the menu bar, the action panel and the action bar can do with the login selected in the main window.
enum LoginCommand: String, CaseIterable {
    case copyPassword, copyUsername, copyCode, openWebsite, edit, toggleFavorite, delete, showActions

    var title: String {
        switch self {
        case .copyPassword: "Copy Password"
        case .copyUsername: "Copy Username"
        case .copyCode: "Copy One-Time Code"
        case .openWebsite: "Open Website"
        case .edit: "Edit Login…"
        case .toggleFavorite: "Add to or Remove from Favorites"
        case .delete: "Delete Login…"
        case .showActions: "Show Actions"
        }
    }

    var systemImage: String {
        switch self {
        case .copyPassword: "key"
        case .copyUsername: "person"
        case .copyCode: "clock"
        case .openWebsite: "globe"
        case .edit: "pencil"
        case .toggleFavorite: "star"
        case .delete: "trash"
        case .showActions: "command"
        }
    }

    /// None for the password: Return copies it from the search field, and in the menu bar would swallow every Return.
    var shortcut: KeyboardShortcut? {
        switch self {
        case .copyPassword: nil
        case .copyUsername: .init(.return, modifiers: .command)
        case .copyCode: .init("c", modifiers: [.option, .command])
        case .openWebsite: .init("o", modifiers: .command)
        case .edit: .init("e", modifiers: .command)
        case .toggleFavorite: .init("f", modifiers: [.shift, .command])
        case .delete: .init("x", modifiers: .control)
        case .showActions: .init("k", modifiers: .command)
        }
    }

    /// What a copy command copies: its name, and the value, made when it is copied because a code expires. Nil when the
    /// login has none.
    func source(in credential: Credential) -> (name: String, value: () -> String)? {
        switch self {
        case .copyPassword where !credential.password.value.isEmpty: ("password", { credential.password.value })
        case .copyUsername where !credential.username.value.isEmpty: ("username", { credential.username.value })
        case .copyCode: credential.totp.map { totp in ("one-time code", { totp.code() }) }
        default: nil
        }
    }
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

/// The Login menu. Its items never change and are never disabled, because SwiftUI does not refresh a closed menu and a
/// stale disabled item blocks its shortcut. The model ignores commands while the vault is locked, and the main window
/// decides what a command applies to.
public struct LoginCommands: Commands {
    let model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some Commands {
        CommandMenu("Login") {
            ForEach(LoginCommand.allCases, id: \.self) { command in
                if [.edit, .delete, .showActions].contains(command) { Divider() }
                Button(command.title, systemImage: command.systemImage) { model.request(command) }
                    .keyboardShortcut(command.shortcut)
            }
        }
    }
}
#endif
