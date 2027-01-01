import SwiftUI

/// A keyboard shortcut drawn as one small cap per key.
struct KeyCaps: View {
    let names: [String]

    init(names: [String]) { self.names = names }
    init(shortcut: KeyboardShortcut) { names = shortcut.keyNames }

    var body: some View {
        HStack(spacing: VKLayout.keyCapGap) {
            ForEach(names, id: \.self) { name in
                Text(name)
                    .font(.caption.weight(.medium))
                    // Not the hierarchical style: a destructive row would tint it.
                    .foregroundStyle(Color.secondary)
                    .padding(.horizontal, name.count > 1 ? VKSpace.xxs : 0)
                    .frame(minWidth: VKLayout.keyCap, minHeight: VKLayout.keyCap, maxHeight: VKLayout.keyCap)
                    .background(VKSurface.hover, in: RoundedRectangle(cornerRadius: VKRadius.keyCap))
            }
        }
        .fixedSize()
        .accessibilityHidden(true)
    }
}

extension KeyboardShortcut {
    /// The keys in the order macOS writes them, for example ⌃, ⌘ and L.
    var keyNames: [String] {
        let modifierNames: [(EventModifiers, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        let keyName = switch key {
        case .return: "↵"
        case .escape: "esc"
        case .upArrow: "↑"
        case .downArrow: "↓"
        case .delete: "⌫"
        default: String(key.character).uppercased()
        }
        return modifierNames.filter { modifiers.contains($0.0) }.map(\.1) + [keyName]
    }
}
