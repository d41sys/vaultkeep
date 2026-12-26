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
    #if os(macOS)
    @State private var frame = FieldFrame()
    #endif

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
        .background(FieldFrameReader(frame: frame))
        .overlay {
            shape.strokeBorder(accent.swatchColor.opacity(isFocused ? 0.8 : 0), lineWidth: 1.5)
        }
        .onChange(of: isFocused) { if isFocused { frame.scrollIntoView() } }
        #else
        HStack {
            content
            accessory
        }
        #endif
    }
}

#if os(macOS)
/// Knows where a field is drawn, to bring it into view when Tab reaches it: a scroll view does not follow the keyboard.
@MainActor
private final class FieldFrame {
    weak var view: NSView?

    func scrollIntoView() {
        guard let view else { return }
        view.scrollToVisible(view.bounds.insetBy(dx: 0, dy: -VKSpace.lg))
    }
}

private struct FieldFrameReader: NSViewRepresentable {
    let frame: FieldFrame

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        frame.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
#endif
