#if os(macOS)
import AppKit
import SwiftUI

extension NSEvent {
    /// The keys of what runs now are being held, so it ran at least once already.
    @MainActor static var isHeldKey: Bool {
        guard let event = NSApp.currentEvent, event.type == .keyDown else { return false }
        return event.isARepeat
    }
}

extension View {
    /// One frosted surface over the whole window, under a title bar that only holds the window buttons.
    func vkWindowChrome() -> some View { modifier(WindowChrome()) }

    /// For what scrolls between a `VKHeader` and the action bar. The system lets scroll views draw on under the title
    /// bar, which here would run through the header.
    func vkBelowHeader() -> some View { clipped() }
}

private struct WindowChrome: ViewModifier {
    @State private var isFullScreen = false

    func body(content: Content) -> some View {
        content
            .environment(\.vkIsFullScreen, isFullScreen)
            .background {
                ZStack {
                    WindowBackdrop(isFullScreen: $isFullScreen)
                    VKSurface.window
                }
                .ignoresSafeArea()
            }
    }
}

private struct VKFullScreenKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    /// In full screen the window buttons are not beside the header but in the menu bar.
    var vkIsFullScreen: Bool {
        get { self[VKFullScreenKey.self] }
        set { self[VKFullScreenKey.self] = newValue }
    }
}

/// Blurs what is behind the window. The system makes it opaque under Reduce Transparency.
private struct WindowBackdrop: NSViewRepresentable {
    @Binding var isFullScreen: Bool

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = Backdrop()
        view.onFullScreen = { isFullScreen = $0 }
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}

    private final class Backdrop: NSVisualEffectView {
        var onFullScreen: (Bool) -> Void = { _ in }

        @objc private func willEnterFullScreen() {
            // It would cover the header in full screen, where the system gives it a window of its own.
            window?.toolbar?.isVisible = false
            onFullScreen(true)
        }

        @objc private func willExitFullScreen() { onFullScreen(false) }

        /// Not before: a toolbar that comes back while the window shrinks leaves the buttons where they are without one.
        @objc private func didExitFullScreen() { window?.toolbar?.isVisible = true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            material = .hudWindow
            blendingMode = .behindWindow
            state = .active
            guard let window else { return }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
            // An empty toolbar centers the window buttons on a header of `VKLayout.headerHeight`.
            if window.toolbar == nil {
                window.toolbar = NSToolbar()
                window.toolbarStyle = .unified
                window.titlebarSeparatorStyle = .none
            }
            NotificationCenter.default.addObserver(self, selector: #selector(willEnterFullScreen),
                                                   name: NSWindow.willEnterFullScreenNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(willExitFullScreen),
                                                   name: NSWindow.willExitFullScreenNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(didExitFullScreen),
                                                   name: NSWindow.didExitFullScreenNotification, object: window)
        }
    }
}

/// The strip along the top of a window, beside its buttons.
struct VKHeader<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.vkIsFullScreen) private var isFullScreen

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: VKSpace.xxs) { content }
                .padding(.leading, isFullScreen ? VKSpace.sm : VKLayout.windowButtonsWidth)
                .padding(.trailing, (VKLayout.headerHeight - VKLayout.macControlHitArea) / 2)
                .frame(height: VKLayout.headerHeight)
            // Below the strip, not over it: the buttons are as far from the line as from the top.
            Divider()
        }
        // `vkBelowHeader()` stops the drawing only: the scroll view still reaches up here and would take the clicks.
        .zIndex(1)
    }
}

/// The header of a page opened from the search: the way back, its name, and its own controls.
struct VKPageHeader<Trailing: View>: View {
    let title: String
    var isExperimental = false
    let onBack: () -> Void
    @ViewBuilder let trailing: Trailing

    var body: some View {
        VKHeader {
            VKIconButton(title: "Back", systemImage: "chevron.left", shortcut: .cancelAction, action: onBack)
                .keyboardShortcut(.cancelAction)
            Text(title)
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if isExperimental { ExperimentalPill().padding(.leading, VKSpace.xxs) }
            Spacer(minLength: VKSpace.xs)
            trailing
        }
    }
}
#endif
