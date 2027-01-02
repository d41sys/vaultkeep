#if os(macOS)
import SwiftUI

/// The bar along the bottom of a window or sheet: what is on screen at the leading edge, what can be done with it, and
/// with which keys, at the trailing edge. The first action is the main one.
struct VKActionBar<Leading: View>: View {
    let actions: [VKAction]
    /// Whether the keys work through these buttons. Off where a text field or the menu bar already handles them.
    var bindsShortcuts = true
    @ViewBuilder let leading: Leading
    @State private var latest = Latest()

    /// The actions as they are now. SwiftUI keeps for a shortcut the closure the button had when it was first shown, which
    /// is about the item that was selected then.
    @MainActor private final class Latest {
        var actions: [VKAction] = []
    }

    var body: some View {
        let _ = latest.actions = actions
        VStack(spacing: 0) {
            // Above the padding, not over it: the buttons are as far from the line as from the bottom.
            Divider()
            HStack(spacing: VKSpace.xxs) {
                leading
                Spacer(minLength: VKSpace.xs)
                ForEach(Array(actions.enumerated()), id: \.element.id) { index, action in
                    Button {
                        latest.actions.first { $0.id == action.id }?.perform()
                    } label: {
                        HStack(spacing: VKSpace.xs) {
                            Text(action.title)
                                .foregroundStyle(index == 0 ? .primary : .secondary)
                            if let shortcut = action.shortcut { KeyCaps(shortcut: shortcut) }
                        }
                        .padding(.leading, VKSpace.xs)
                        .padding(.trailing, action.shortcut == nil ? VKSpace.xs : VKSpace.xxs)
                    }
                    .buttonStyle(VKBarButtonStyle())
                    .keyboardShortcut(bindsShortcuts ? action.shortcut : nil)
                    .disabled(!action.isEnabled)
                }
            }
            .padding(VKSpace.inset)
        }
        .background(VKSurface.card)
    }
}

extension View {
    /// The key of a button that does something to `choice`. SwiftUI keeps for a shortcut the closure of the first choice, so
    /// each choice gets a button of its own.
    func vkShortcut(_ key: KeyEquivalent, modifiers: EventModifiers = .command, for choice: some Hashable) -> some View {
        keyboardShortcut(key, modifiers: modifiers).id(choice)
    }
}

/// The name of the screen, for the leading edge of an action bar. Its symbol and words stand under those of the rows.
struct VKBarTitle: View {
    let title: String
    /// Nil shows that something is being done.
    let systemImage: String?

    var body: some View {
        Label {
            Text(title)
        } icon: {
            if let systemImage { Image(systemName: systemImage) } else { ProgressView().controlSize(.small) }
        }
        .labelStyle(VKBarLabelStyle())
        .font(.callout.weight(.medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.leading, VKSpace.inset)
        .padding(.trailing, VKSpace.xs)
        .frame(height: VKLayout.macControlHitArea)
    }
}

struct VKBarLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: VKSpace.xs) {
            configuration.icon
                .foregroundStyle(.tint)
                .frame(width: VKLayout.rowIcon)
            configuration.title
        }
    }
}
#endif
