import SwiftUI
#if os(macOS)
import AppKit
#endif

extension View {
    /// Blocks macOS screen capture and screen recording for the hosting window when `enabled` is true.
    /// No-op on iOS, where `privacyCover()` protects app switcher snapshots.
    public func vkScreenCaptureProtected(_ enabled: Bool) -> some View {
        #if os(macOS)
        background(
            ScreenCaptureWindowHook(enabled: enabled)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        )
        #else
        self
        #endif
    }
}

#if os(macOS)
private struct ScreenCaptureWindowHook: NSViewRepresentable {
    let enabled: Bool

    func makeNSView(context: Context) -> ScreenCaptureHostView {
        let view = ScreenCaptureHostView()
        view.isProtected = enabled
        return view
    }

    func updateNSView(_ nsView: ScreenCaptureHostView, context: Context) {
        nsView.isProtected = enabled
        nsView.applySharingType()
    }
}

private final class ScreenCaptureHostView: NSView {
    var isProtected: Bool = true

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applySharingType()
    }

    func applySharingType() {
        guard let window else { return }
        let target: NSWindow.SharingType = isProtected ? .none : .readOnly
        if window.sharingType != target {
            window.sharingType = target
        }
    }
}
#endif
