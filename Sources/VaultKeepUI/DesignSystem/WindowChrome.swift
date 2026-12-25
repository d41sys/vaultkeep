#if os(macOS)
import AppKit
import SwiftUI

extension View {
    /// One frosted surface over the whole window, under a title bar that only holds the window buttons.
    func vkWindowChrome() -> some View {
        background {
            ZStack {
                WindowBackdrop()
                VKSurface.window
            }
            .ignoresSafeArea()
        }
    }

    /// For what scrolls between a `VKHeader` and the action bar. The system lets scroll views draw on under the title
    /// bar, which here would run through the header.
    func vkBelowHeader() -> some View { clipped() }
}

/// Blurs what is behind the window. The system makes it opaque under Reduce Transparency.
private struct WindowBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView { Backdrop() }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}

    private final class Backdrop: NSVisualEffectView {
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
        }
    }
}

/// The strip along the top of a window, beside its buttons.
struct VKHeader<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: VKSpace.xxs) { content }
                .padding(.leading, VKLayout.windowButtonsWidth)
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
