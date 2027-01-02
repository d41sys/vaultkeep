#if os(macOS)
import AppKit
import SwiftUI
import VaultPlatform

/// The quick search over the app in use, opened from any app with keys the user chose.
@MainActor @Observable
public final class QuickSearchPanel {
    /// Off until the user sets it. Kept in the app's defaults.
    private(set) var hotKey: HotKey?
    /// Why the chosen keys do nothing now, for example because another app was faster after a restart.
    private(set) var problem: HotKey.Problem?
    /// Counts the presses, and the actions of Shortcuts that open it: what opens windows lives in a view.
    private(set) var pressCount = 0

    /// The prompt for Touch ID takes the keyboard, which is no click elsewhere.
    @ObservationIgnored var staysOpen = false {
        didSet { if oldValue, !staysOpen { window?.makeKey() } }
    }
    @ObservationIgnored private var window: Panel?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var register: (HotKey?) throws(HotKey.Problem) -> Void = { _ in }
    private static let key = "VaultKeepQuickSearchKeys"

    /// `register` stands in for the system in tests.
    init(defaults: UserDefaults, register: ((HotKey?) throws(HotKey.Problem) -> Void)? = nil) {
        self.defaults = defaults
        hotKey = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(HotKey.self, from: $0) }
        let registration = HotKeyRegistration { [weak self] in self?.pressCount += 1 }
        // Not with `??`: the compiler crashes on a typed error there.
        if let register {
            self.register = register
        } else {
            self.register = { hotKey throws(HotKey.Problem) in try registration.register(hotKey) }
        }
        if hotKey != nil { resume() }
    }

    /// Frees the keys while new ones are pressed in Settings: the system would take the old ones away.
    func pause() { try? register(nil) }

    func resume() {
        do throws(HotKey.Problem) {
            try register(hotKey)
            problem = nil
        } catch {
            problem = error
        }
    }

    /// Nil turns it off. Keys that cannot be had leave the old ones as they are.
    func choose(_ new: HotKey?) throws(HotKey.Problem) {
        do throws(HotKey.Problem) {
            try register(new)
        } catch {
            resume()
            throw error
        }
        hotKey = new
        problem = nil
        defaults.set(new.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.key)
    }

    /// For an action of Shortcuts. Unlike the keys, it leaves a window that is open as it is.
    func open() {
        if window == nil { pressCount += 1 }
    }

    /// Opens the window with `view`, or closes it if it is open.
    func toggle(_ view: () -> some View) {
        guard window == nil else { return close() }
        let panel = Panel(showing: view()) { [weak self] in
            if self?.staysOpen == false { self?.close() }
        }
        window = panel
        panel.show()
    }

    /// The app that was in use has the keyboard again: it stayed the active one.
    func close() {
        guard let window else { return }
        self.window = nil
        staysOpen = false
        window.orderOut(nil)
    }
}

/// Takes the keyboard without making VaultKeep the active app.
private final class Panel: NSPanel, NSWindowDelegate {
    private let onLeave: () -> Void
    private var top: NSPoint = .zero

    init(showing view: some View, onLeave: @escaping () -> Void) {
        self.onLeave = onLeave
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Quick Search"
        let content = NSHostingController(rootView: view)
        content.sizingOptions = .preferredContentSize
        contentViewController = content
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        // Also over an app in full screen, on whichever desktop is in front.
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .utilityWindow
        delegate = self
    }

    override var canBecomeKey: Bool { true }

    func show() {
        // The screen that is typed on.
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        layoutIfNeeded()
        let area = screen.visibleFrame
        top = NSPoint(x: (area.midX - frame.width / 2).rounded(), y: (area.maxY - area.height / 5).rounded())
        setFrameTopLeftPoint(top)
        makeKeyAndOrderFront(nil)
    }

    /// Grows and shrinks downward with the results.
    func windowDidResize(_ notification: Notification) {
        setFrameTopLeftPoint(top)
        invalidateShadow()
    }

    func windowDidResignKey(_ notification: Notification) { onLeave() }

    /// Escape.
    override func cancelOperation(_ sender: Any?) { onLeave() }
}

private struct QuickSearchPresenter: ViewModifier {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onChange(of: model.quickSearch.pressCount) {
            model.quickSearch.toggle {
                QuickSearchView(model: model, over: openWindow)
                    .vkQuickSearchWindow()
                    .vkThemed(model.theme)
            }
        }
    }
}

extension View {
    /// Opens the quick search when its keys are pressed. For a view that is alive without a window.
    public func presentsQuickSearch(_ model: AppModel) -> some View { modifier(QuickSearchPresenter(model: model)) }

    func vkQuickSearchWindow() -> some View {
        let shape = RoundedRectangle(cornerRadius: VKRadius.lg)
        return background(VKSurface.window, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(VKSurface.hairline, lineWidth: 1) }
    }
}

// MARK: Settings

/// The keys that open the quick search: pressed here, shown, or removed.
struct QuickSearchKeysSection: View {
    let panel: QuickSearchPanel
    @Bindable var recent: RecentItems
    @State private var monitor: Any?
    @State private var refusal: String?

    private var isRecording: Bool { monitor != nil }

    var body: some View {
        Section {
            LabeledContent {
                HStack(spacing: VKSpace.xs) {
                    Button {
                        if isRecording { stop() } else { record() }
                    } label: {
                        if isRecording {
                            Text("Press the keys…")
                        } else if let hotKey = panel.hotKey {
                            KeyCaps(names: hotKey.keyNames)
                        } else {
                            Text("Set Shortcut…")
                        }
                    }
                    .accessibilityLabel(spokenTitle)
                    .help(isRecording ? "Escape cancels" : "Choose the keys")
                    if panel.hotKey != nil, !isRecording {
                        VKIconButton(title: "Remove the shortcut", systemImage: "xmark.circle.fill", action: remove)
                    }
                }
            } label: {
                Text("Open from any app")
                Text("Opens the quick search over the app you are in. Return copies the password and closes it.")
            }
            if let message = refusal ?? panel.problem?.message {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(VKTextColor.warning)
            }
            Toggle(isOn: $recent.isOn) {
                Text("Show logins you used last")
                Text("The list stays on this Mac, encrypted with your vault. Turning this off also forgets it.")
            }
        } header: {
            Text("Quick Search")
        }
        .onDisappear(perform: stop)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in stop() }
    }

    private var spokenTitle: String {
        if isRecording { return "Press the keys, or Escape to cancel" }
        guard let hotKey = panel.hotKey else { return "Set the shortcut for quick search" }
        return "Shortcut for quick search: \(hotKey.spoken). Change"
    }

    private func remove() {
        refusal = nil
        try? panel.choose(nil)
    }

    private func record() {
        refusal = nil
        panel.pause()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let isEscape = event.keyCode == 53 && event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift])
            if isEscape { stop() } else if !event.isARepeat { take(event) }
            return nil
        }
    }

    private func take(_ event: NSEvent) {
        do throws(HotKey.Problem) {
            let new = try HotKey(keyCode: event.keyCode, flags: event.modifierFlags,
                                 characters: event.characters(byApplyingModifiers: []))
            if let command = NSApp.mainMenu.flatMap(new.command) { throw .usedByApp(command: command) }
            try panel.choose(new)
            refusal = nil
            end()
        } catch {
            // Goes on listening: the next keys may do.
            refusal = error.message
            panel.pause()
            announce(error.message)
        }
    }

    private func stop() {
        guard isRecording else { return }
        end()
        panel.resume()
    }

    private func end() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
#endif
