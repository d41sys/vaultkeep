#if os(macOS)
import SwiftUI

/// The bar along the bottom of a window or sheet: what is on screen at the leading edge, what can be done with it, and
/// with which keys, at the trailing edge. The first action is the main one.
struct VKActionBar<Leading: View>: View {
    let actions: [VKAction]
    /// Whether the keys work through these buttons. Off where a text field or the menu bar already handles them.
    var bindsShortcuts = true
    @ViewBuilder let leading: Leading

    var body: some View {
        VStack(spacing: 0) {
            // Above the padding, not over it: the buttons are as far from the line as from the bottom.
            Divider()
            HStack(spacing: VKSpace.xxs) {
                leading
                Spacer(minLength: VKSpace.xs)
                ForEach(Array(actions.enumerated()), id: \.element.id) { index, action in
                    Button(action: action.perform) {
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

/// A short confirmation, or a short failure, in the action bar that goes away by itself.
@MainActor
@Observable
final class VKStatus {
    private(set) var text: String?
    private(set) var isFailure = false
    @ObservationIgnored private var reset: Task<Void, Never>?

    func show(_ text: String, isFailure: Bool = false) {
        self.text = text
        self.isFailure = isFailure
        announce(text)
        reset?.cancel()
        reset = Task {
            try? await Task.sleep(for: .seconds(2.2))
            if !Task.isCancelled { self.text = nil }
        }
    }

    func clear() {
        reset?.cancel()
        text = nil
    }
}

/// Shows `status` while it has something to say, and `content` otherwise.
struct VKStatusSwitcher<Content: View>: View {
    let status: VKStatus
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .leading) {
            if let text = status.text {
                VKBarTitle(title: text,
                           systemImage: status.isFailure ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .tint(status.isFailure ? .orange : .green)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                content.transition(.opacity)
            }
        }
        .animation(VKMotion.ui(reduceMotion: reduceMotion), value: status.text)
    }
}
#endif
