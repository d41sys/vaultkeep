import SwiftUI

extension View {
    /// The quiet filled look of a text field on the Mac, with a ring while it is edited. On iOS the field keeps the
    /// style of its form.
    func vkField() -> some View {
        modifier(VKFieldModifier(accessory: EmptyView()))
    }

    /// `vkField` with a small button inside its trailing edge.
    func vkField(@ViewBuilder accessory: () -> some View) -> some View {
        modifier(VKFieldModifier(accessory: accessory()))
    }
}

private struct VKFieldModifier<Accessory: View>: ViewModifier {
    let accessory: Accessory
    @FocusState private var isFocused: Bool
    @Environment(\.vkAccent) private var accent

    func body(content: Content) -> some View {
        #if os(macOS)
        let shape = RoundedRectangle(cornerRadius: VKRadius.field)
        HStack(spacing: VKSpace.xxs) {
            content
                .textFieldStyle(.plain)
                .focused($isFocused)
                .padding(.vertical, VKSpace.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
            accessory
        }
        .padding(.leading, VKSpace.sm)
        .padding(.trailing, Accessory.self == EmptyView.self ? VKSpace.sm : VKSpace.xxs)
        .frame(minHeight: VKLayout.fieldHeight)
        .background(VKSurface.subtle, in: shape)
        .overlay {
            shape.strokeBorder(accent.swatchColor.opacity(isFocused ? 0.8 : 0), lineWidth: 1.5)
        }
        #else
        HStack {
            content
            accessory
        }
        #endif
    }
}
