import SwiftUI

/// A short confirmation, or a short failure, that goes away by itself. What can be undone stays longer and offers it.
@MainActor
@Observable
final class VKStatus {
    private(set) var text: String?
    private(set) var isFailure = false
    private(set) var undo: (@MainActor () -> Void)?
    @ObservationIgnored private var reset: Task<Void, Never>?

    func show(_ text: String, isFailure: Bool = false, undo: (@MainActor () -> Void)? = nil) {
        self.text = text
        self.isFailure = isFailure
        self.undo = undo
        announce(undo == nil ? text : "\(text). You can undo this.")
        reset?.cancel()
        reset = Task {
            try? await Task.sleep(for: .seconds(undo == nil ? 2.2 : 8))
            if !Task.isCancelled { clear() }
        }
    }

    func clear() {
        reset?.cancel()
        text = nil
        undo = nil
    }

    /// Takes back what the status speaks of, once.
    func performUndo() {
        let undo = undo
        clear()
        undo?()
    }
}

#if os(macOS)
/// Shows `status` while it has something to say, and `content` otherwise.
struct VKStatusSwitcher<Content: View>: View {
    let status: VKStatus
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .leading) {
            if let text = status.text {
                HStack(spacing: 0) {
                    VKBarTitle(title: text,
                               systemImage: status.isFailure ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .tint(status.isFailure ? .orange : .green)
                    if status.undo != nil { VKUndoButton(action: status.performUndo) }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                content.transition(.opacity)
            }
        }
        .animation(VKMotion.ui(reduceMotion: reduceMotion), value: status.text)
    }
}

/// ⌘Z works through it while it is shown, before the Edit menu's Undo: what was just done is what the key takes back.
private struct VKUndoButton: View {
    let action: () -> Void

    var body: some View {
        let shortcut = KeyboardShortcut("z", modifiers: .command)
        Button(action: action) {
            HStack(spacing: VKSpace.xs) {
                Text("Undo")
                KeyCaps(shortcut: shortcut)
            }
            .padding(.leading, VKSpace.xs)
            .padding(.trailing, VKSpace.xxs)
        }
        .buttonStyle(VKBarButtonStyle())
        .keyboardShortcut(shortcut)
    }
}
#else
extension View {
    /// Shows `status` at the bottom while it has something to say.
    func vkStatusBanner(_ status: VKStatus) -> some View {
        modifier(VKStatusBanner(status: status))
    }
}

private struct VKStatusBanner: ViewModifier {
    let status: VKStatus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let text = status.text {
                    HStack(spacing: VKSpace.sm) {
                        Label {
                            Text(text)
                        } icon: {
                            Image(systemName: status.isFailure ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(status.isFailure ? .orange : .green)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if status.undo != nil {
                            Button("Undo", action: status.performUndo)
                                .buttonStyle(.vkSecondary)
                                .keyboardShortcut("z", modifiers: .command)
                        }
                    }
                    .padding(.leading, VKSpace.sm)
                    .padding(VKSpace.inset)
                    .frame(minHeight: VKLayout.fieldHeight)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: VKRadius.field + VKSpace.inset))
                    .padding(VKSpace.sm)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(VKMotion.ui(reduceMotion: reduceMotion), value: status.text)
    }
}
#endif
