import SwiftUI

/// The standalone button: filled with the accent color for the one main action of a screen, quiet otherwise.
struct VKButtonStyle: ButtonStyle {
    var isPrimary = false
    var fillsWidth = false
    @Environment(\.vkAccent) private var accent
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: VKRadius.field)
        // Quiet while disabled: the text color for an accent fill is unreadable on a faded one.
        let isPrimary = isPrimary && isEnabled
        configuration.label
            .font(.body.weight(.medium))
            // Large text wraps: cut words do not say what the button does.
            .multilineTextAlignment(.center)
            .foregroundStyle(isPrimary ? accent.onAccentColor
                             : configuration.role == .destructive ? VKTextColor.danger : Color.primary)
            .padding(.horizontal, VKSpace.md)
            .padding(.vertical, VKSpace.xs)
            .frame(maxWidth: fillsWidth ? .infinity : nil)
            .frame(minHeight: VKLayout.fieldHeight)
            // Without this a crowded stack squeezes the button to its minimum height and cuts the words.
            .fixedSize(horizontal: false, vertical: true)
            .background {
                if isPrimary {
                    shape.fill(accent.swatchColor.gradient)
                } else {
                    shape.fill(VKSurface.subtle)
                }
            }
            .vkHoverFill(cornerRadius: VKRadius.field, isInteractive: isEnabled && !isPrimary)
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.45)
            .vkSinks(configuration.isPressed && !reduceMotion)
    }
}

extension ButtonStyle where Self == VKButtonStyle {
    static var vkPrimary: VKButtonStyle { VKButtonStyle(isPrimary: true) }
    static var vkSecondary: VKButtonStyle { VKButtonStyle() }
    static func vk(isPrimary: Bool, fillsWidth: Bool) -> VKButtonStyle {
        VKButtonStyle(isPrimary: isPrimary, fillsWidth: fillsWidth)
    }
}

/// Buttons side by side, or under each other over the full width where their words do not fit.
struct VKButtonRow<Buttons: View>: View {
    @ViewBuilder let buttons: (_ fillsWidth: Bool) -> Buttons

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: VKSpace.xs) { buttons(false) }
            VStack(spacing: VKSpace.xs) { buttons(true) }
        }
    }
}

/// A button that is part of a bar: no surface until the pointer is over it.
struct VKBarButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.medium))
            .lineLimit(1)
            .frame(height: VKLayout.macControlHitArea)
            .background(configuration.isPressed ? VKSurface.hover : .clear,
                        in: RoundedRectangle(cornerRadius: VKRadius.sm))
            .vkHoverFill(cornerRadius: VKRadius.sm, isInteractive: isEnabled)
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.45)
    }
}

/// A square button that shows only its symbol. The title is its accessibility label and, with the shortcut, its tooltip.
/// The shortcut is only named here: whatever handles the key binds it.
struct VKIconButton: View {
    let title: String
    let systemImage: String
    var tint: Color = .secondary
    var shortcut: KeyboardShortcut?
    let action: () -> Void

    var body: some View {
        Button(title, systemImage: systemImage, action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(VKIconButtonStyle(tint: tint))
            .help(shortcut.map { "\(title) (\($0.keyNames.joined()))" } ?? title)
    }
}

/// A square button that shows only its symbol and opens a menu.
struct VKIconMenu<Items: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder let items: Items

    var body: some View {
        Menu {
            items
        } label: {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(VKIconButtonStyle(tint: .secondary))
        .fixedSize()
        .help(title)
        .accessibilityLabel(title)
    }
}

private struct VKIconButtonStyle: ButtonStyle {
    let tint: Color
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.medium))
            .foregroundStyle(tint)
            .frame(width: VKLayout.iconButton, height: VKLayout.iconButton)
            .vkHoverFill(cornerRadius: VKRadius.xs, isInteractive: isEnabled)
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.45)
            .vkSinks(configuration.isPressed && !reduceMotion)
    }
}

/// Words in the line of a heading that do something to what is below it. They take the font of the line, and the color of
/// its text only under the pointer.
struct VKTextButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isHovered ? .primary : .secondary)
            .frame(minHeight: VKLayout.sectionTitleHeight)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .vkSinks(configuration.isPressed && !reduceMotion)
    }
}

/// Shows or hides a secret.
struct RevealButton: View {
    var label = "password"
    @Binding var isRevealed: Bool

    var body: some View {
        VKIconButton(title: isRevealed ? "Hide \(label)" : "Show \(label)",
                     systemImage: isRevealed ? "eye.slash" : "eye") { isRevealed.toggle() }
    }
}

private extension View {
    /// The press motion of every button that stands alone.
    func vkSinks(_ isPressed: Bool) -> some View {
        scaleEffect(isPressed ? 0.96 : 1)
            .animation(VKMotion.hover(reduceMotion: false), value: isPressed)
    }
}
