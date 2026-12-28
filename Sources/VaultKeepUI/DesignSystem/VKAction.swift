import SwiftUI

/// Something the user can do. One value feeds the action bar, the action panel and the context menu, so they always
/// offer the same things under the same names.
struct VKAction: Identifiable {
    let title: String
    let systemImage: String
    var shortcut: KeyboardShortcut?
    /// Actions with the same group stand together; a line separates the groups.
    var group = 0
    var isDestructive = false
    var isEnabled = true
    let perform: @MainActor () -> Void

    var id: String { title }
}

extension [VKAction] {
    var grouped: [[VKAction]] {
        Dictionary(grouping: self, by: \.group).sorted { $0.key < $1.key }.map(\.value)
    }
}

/// The actions as items of a menu.
struct VKActionMenuItems: View {
    let actions: [VKAction]

    var body: some View {
        ForEach(actions.grouped, id: \.first?.id) { group in
            Section {
                ForEach(group) { action in
                    Button(action.title, systemImage: action.systemImage,
                           role: action.isDestructive ? .destructive : nil, action: action.perform)
                        .disabled(!action.isEnabled)
                }
            }
        }
    }
}
