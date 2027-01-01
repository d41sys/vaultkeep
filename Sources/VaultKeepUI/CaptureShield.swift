#if os(macOS)
import AppKit

/// Keeps the windows of the app out of screenshots and shared screens while it is on.
///
/// Apple's page on `NSWindow.SharingType.none` calls it a constant that macOS no longer uses. Measured on macOS 15.8,
/// 26.7 and 27.0, `screencapture` and ScreenCaptureKit leave such a window out, in pictures and in a running stream. On
/// 15.8 a stream showed it again once the app that records had changed what it shares.
@MainActor
final class CaptureShield {
    var isOn: Bool {
        didSet { apply() }
    }

    init(isOn: Bool) {
        self.isOn = isOn
        // Sheets, popovers, alerts and menus are windows of their own, each with its own setting. The first of these is
        // sent after every event, the others also when a window opens without one. The object lives as long as the app.
        for name in [NSApplication.didUpdateNotification, NSWindow.didChangeOcclusionStateNotification,
                     NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(apply), name: name, object: nil)
        }
    }

    @objc private func apply() {
        let wanted: NSWindow.SharingType = isOn ? .none : .readOnly
        // There is no app in a test.
        for window in NSApp?.windows ?? [] where window.sharingType != wanted { window.sharingType = wanted }
    }
}
#endif
