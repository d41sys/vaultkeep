#if os(macOS)
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import Observation
import os
import VaultCore

/// Coordinates opt-in macOS Accessibility Auto-Type playback into the previously active app.
///
/// Keystrokes are synthesized strictly via Quartz `CGEvent`s without touching the pasteboard.
/// Expanded actions exist only as local variables inside `perform(credential:session:)` and are
/// never persisted, logged, or stored on observable state.
@MainActor
@Observable
public final class MacAutoTypeService {
    public enum Availability: Equatable, Sendable {
        case unavailableInSandbox
        case needsAccessibilityPermission
        case ready
    }

    public enum Status: Equatable, Sendable {
        case idle
        case typing(targetAppName: String)
        case completed(targetAppName: String)
        case cancelled(reason: String)
        case failed(String)
    }

    public nonisolated static var isSandboxed: Bool {
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    }

    public nonisolated static let blockedBundleIdentifiers: Set<String> = [
        "com.apple.loginwindow",
        "com.apple.SecurityAgent",
    ]

    private static let enabledKey = "VaultKeepAutoTypeEnabled"
    private static let defaultSequenceKey = "VaultKeepAutoTypeDefaultSequence"

    private static let tabKeyCode: CGKeyCode = 0x30
    private static let enterKeyCode: CGKeyCode = 0x24
    private static let spaceKeyCode: CGKeyCode = 0x31
    private static let escapeKeyCode: UInt16 = 53

    /// Opt-in gate, disabled by default.
    public var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            if !isEnabled && isTyping {
                cancel(reason: "Auto-Type disabled")
            }
        }
    }

    /// Validated fallback sequence used when a login has no custom `Auto-Type Sequence` field.
    public private(set) var defaultSequence: String

    /// Current Accessibility trust state (always false in sandboxed builds).
    public private(set) var isAccessibilityTrusted: Bool

    /// True while a keystroke sequence is actively executing.
    public private(set) var isTyping = false

    /// Non-sensitive status for compact UI feedback.
    public private(set) var status: Status = .idle

    /// Display name of the most recently observed eligible target application.
    public private(set) var lastTargetAppName: String?

    @ObservationIgnored private var lastTargetApp: NSRunningApplication?
    @ObservationIgnored private let cancelFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    @ObservationIgnored private let cancelReason = OSAllocatedUnfairLock<String?>(initialState: nil)
    @ObservationIgnored private let activeFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    @ObservationIgnored private var observers: AutoTypeNotificationObservers?
    @ObservationIgnored private var statusResetTask: Task<Void, Never>?

    public var availability: Availability {
        if Self.isSandboxed { return .unavailableInSandbox }
        return isAccessibilityTrusted ? .ready : .needsAccessibilityPermission
    }

    public var canAutoType: Bool {
        !Self.isSandboxed && isEnabled && isAccessibilityTrusted
    }

    public init() {
        let defaults = UserDefaults.standard
        let storedEnabled = defaults.bool(forKey: Self.enabledKey)
        let storedSequence = defaults.string(forKey: Self.defaultSequenceKey)
        let validatedSequence: String
        if let storedSequence, (try? AutoTypeSequence.parse(storedSequence)) != nil {
            validatedSequence = storedSequence
        } else {
            validatedSequence = AutoTypeSequence.defaultSequence
        }

        self.isEnabled = Self.isSandboxed ? false : storedEnabled
        self.defaultSequence = validatedSequence
        self.isAccessibilityTrusted = Self.isSandboxed ? false : AXIsProcessTrusted()

        if let frontmost = NSWorkspace.shared.frontmostApplication {
            recordActivatedApplication(frontmost)
        }
        self.observers = AutoTypeNotificationObservers(service: self)
    }

    /// Validates and persists the default Auto-Type sequence template.
    public func setDefaultSequence(_ template: String) throws(AutoTypeError) {
        _ = try AutoTypeSequence.parse(template)
        defaultSequence = template
        UserDefaults.standard.set(template, forKey: Self.defaultSequenceKey)
    }

    /// Refreshes Accessibility permission state without prompting.
    public func refreshAccessibilityStatus() {
        isAccessibilityTrusted = Self.isSandboxed ? false : AXIsProcessTrusted()
    }

    /// Triggers the macOS Accessibility trust prompt and returns the current trust state.
    @discardableResult
    public func requestAccessibilityPermission() -> Bool {
        guard !Self.isSandboxed else {
            isAccessibilityTrusted = false
            return false
        }
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        isAccessibilityTrusted = trusted
        return trusted
    }

    /// Opens System Settings directly to Privacy & Security › Accessibility.
    public func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// Checks whether the macOS login session screen is currently locked.
    public nonisolated static func isScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return (session["CGSSessionScreenIsLocked"] as? Bool) == true
    }

    /// Requests immediate cancellation of any in-flight Auto-Type sequence.
    public func cancel(reason: String = "Cancelled") {
        cancelFlag.withLock { $0 = true }
        cancelReason.withLock { if $0 == nil { $0 = reason } }
        if isTyping {
            setTerminalStatus(.cancelled(reason: reason))
        }
    }

    /// Performs Auto-Type for `credential` into the resolved target application.
    public func perform(credential: Credential, session: VaultSession) async {
        // 1. Re-entrancy guard.
        guard !isTyping else { return }
        isTyping = true
        statusResetTask?.cancel()
        cancelFlag.withLock { $0 = false }
        cancelReason.withLock { $0 = nil }
        activeFlag.withLock { $0 = true }
        defer {
            activeFlag.withLock { $0 = false }
            isTyping = false
        }

        // 2. Runtime gate checks.
        refreshAccessibilityStatus()
        guard !Self.isSandboxed else {
            setTerminalStatus(.failed("Auto-Type is unavailable in sandboxed builds."))
            return
        }
        guard isEnabled else {
            setTerminalStatus(.failed("Auto-Type is turned off in Settings."))
            return
        }
        guard AXIsProcessTrusted() else {
            isAccessibilityTrusted = false
            setTerminalStatus(.failed("Accessibility permission is required."))
            return
        }
        guard !Self.isScreenLocked() else {
            setTerminalStatus(.cancelled(reason: "Screen locked"))
            return
        }
        guard session.vault != nil else {
            setTerminalStatus(.cancelled(reason: "Vault locked"))
            return
        }

        // 3. Target resolution (prefer non-self, non-blocked frontmost app; else lastTargetApp).
        guard let targetApp = resolveTargetApplication() else {
            setTerminalStatus(.failed("No target app found. Click the destination field first."))
            return
        }
        let targetPID = targetApp.processIdentifier
        let targetName = targetApp.localizedName ?? "Target App"

        // 4. Local-only sequence expansion (never stored on self, UserDefaults, logs, or pasteboard).
        let template = AutoTypeSequence.sequence(for: credential, fallback: defaultSequence)
        var actions: [AutoTypeAction]
        do {
            let tokens = try AutoTypeSequence.parse(template)
            actions = try AutoTypeSequence.expand(tokens: tokens, credential: credential)
        } catch {
            setTerminalStatus(.failed(error.localizedDescription))
            return
        }
        defer { actions.removeAll(keepingCapacity: false) }

        guard !actions.isEmpty else {
            setTerminalStatus(.failed("Auto-Type sequence has nothing to type."))
            return
        }

        session.noteActivity()
        status = .typing(targetAppName: targetName)

        // 5. Install global & local Escape-key monitors with unconditional removal in defer.
        let cancelFlag = self.cancelFlag
        let cancelReason = self.cancelReason
        let activeFlag = self.activeFlag
        let escapeCode = Self.escapeKeyCode

        let globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == escapeCode && activeFlag.withLock({ $0 }) {
                cancelFlag.withLock { $0 = true }
                cancelReason.withLock { if $0 == nil { $0 = "Cancelled (Esc)" } }
            }
        }
        let localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == escapeCode && activeFlag.withLock({ $0 }) {
                cancelFlag.withLock { $0 = true }
                cancelReason.withLock { if $0 == nil { $0 = "Cancelled (Esc)" } }
                return nil
            }
            return event
        }
        defer {
            if let localMonitor { NSEvent.removeMonitor(localMonitor) }
            if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        }

        // 6. Activate target app and poll focus every 25 ms up to 600 ms.
        targetApp.activate()
        let focusDeadline = ContinuousClock.now.advanced(by: .milliseconds(600))
        while NSWorkspace.shared.frontmostApplication?.processIdentifier != targetPID {
            if let reason = abortReason(session: session) {
                setTerminalStatus(.cancelled(reason: reason))
                return
            }
            if ContinuousClock.now >= focusDeadline {
                setTerminalStatus(.failed("Could not focus \(targetName)."))
                return
            }
            try? await Task.sleep(for: .milliseconds(25))
        }

        // 7. Emit keystrokes with per-keystroke safety re-checks and cleared modifier flags.
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            setTerminalStatus(.failed("Could not initialize keyboard event source."))
            return
        }

        for action in actions {
            if let reason = abortReason(session: session, expectedTargetPID: targetPID) {
                setTerminalStatus(.cancelled(reason: reason))
                return
            }

            switch action {
            case .delay(let milliseconds):
                let end = ContinuousClock.now.advanced(by: .milliseconds(milliseconds))
                while ContinuousClock.now < end {
                    if let reason = abortReason(session: session, expectedTargetPID: targetPID) {
                        setTerminalStatus(.cancelled(reason: reason))
                        return
                    }
                    let remaining = ContinuousClock.now.duration(to: end)
                    let slice = remaining < .milliseconds(25) ? remaining : .milliseconds(25)
                    if slice > .zero {
                        try? await Task.sleep(for: slice)
                    }
                }

            case .key(let specialKey):
                if let reason = abortReason(session: session, expectedTargetPID: targetPID) {
                    setTerminalStatus(.cancelled(reason: reason))
                    return
                }
                let keyCode: CGKeyCode = switch specialKey {
                case .tab: Self.tabKeyCode
                case .enter: Self.enterKeyCode
                case .space: Self.spaceKeyCode
                }
                guard postSpecialKey(keyCode, source: source) else {
                    setTerminalStatus(.failed("Failed to send keystroke to \(targetName)."))
                    return
                }
                try? await Task.sleep(for: .milliseconds(12))

            case .text(let text):
                let chunks = AutoTypeSequence.utf16Chunks(of: text, maxCodeUnits: 20)
                for chunk in chunks {
                    if let reason = abortReason(session: session, expectedTargetPID: targetPID) {
                        setTerminalStatus(.cancelled(reason: reason))
                        return
                    }
                    guard postUnicodeChunk(chunk, source: source) else {
                        setTerminalStatus(.failed("Failed to send text to \(targetName)."))
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(12))
                }
            }
        }

        if let reason = abortReason(session: session) {
            setTerminalStatus(.cancelled(reason: reason))
            return
        }
        setTerminalStatus(.completed(targetAppName: targetName))
    }

    // MARK: Private helpers

    fileprivate func recordActivatedApplication(_ app: NSRunningApplication?) {
        guard isEligibleTarget(app), let app else { return }
        lastTargetApp = app
        lastTargetAppName = app.localizedName
    }

    private func resolveTargetApplication() -> NSRunningApplication? {
        if let front = NSWorkspace.shared.frontmostApplication, isEligibleTarget(front) {
            return front
        }
        if let last = lastTargetApp, isEligibleTarget(last) {
            return last
        }
        return nil
    }

    private func isEligibleTarget(_ app: NSRunningApplication?) -> Bool {
        guard let app,
              !app.isTerminated,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return false
        }
        if let bundleID = app.bundleIdentifier, Self.blockedBundleIdentifiers.contains(bundleID) {
            return false
        }
        return true
    }

    private func abortReason(session: VaultSession, expectedTargetPID: pid_t? = nil) -> String? {
        if Task.isCancelled {
            return "Cancelled"
        }
        if cancelFlag.withLock({ $0 }) {
            return cancelReason.withLock({ $0 }) ?? "Cancelled"
        }
        if Self.isScreenLocked() {
            return "Screen locked"
        }
        if session.vault == nil {
            return "Vault locked"
        }
        if let expectedTargetPID,
           NSWorkspace.shared.frontmostApplication?.processIdentifier != expectedTargetPID {
            return "Target app changed"
        }
        return nil
    }

    private func postSpecialKey(_ keyCode: CGKeyCode, source: CGEventSource) -> Bool {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return false
        }
        down.flags = []
        up.flags = []
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    private func postUnicodeChunk(_ chunk: [UInt16], source: CGEventSource) -> Bool {
        guard !chunk.isEmpty,
              let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
            return false
        }
        down.flags = []
        up.flags = []
        chunk.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: base)
            up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: base)
        }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    private func setTerminalStatus(_ newStatus: Status) {
        status = newStatus
        statusResetTask?.cancel()
        statusResetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled, let self, self.status == newStatus else { return }
            self.status = .idle
        }
    }
}

/// Manages workspace and screen-lock notification tokens cleanly across Swift 6 `nonisolated deinit`.
private final class AutoTypeNotificationObservers: @unchecked Sendable {
    // Written once in init, read only in deinit.
    private var tokens: [(NotificationCenter, any NSObjectProtocol)] = []

    @MainActor
    init(service: MacAutoTypeService) {
        func observe(
            _ center: NotificationCenter,
            _ name: Notification.Name,
            _ action: @escaping @MainActor (MacAutoTypeService) -> Void
        ) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak service] _ in
                MainActor.assumeIsolated {
                    if let service { action(service) }
                }
            }
            tokens.append((center, token))
        }

        let workspace = NSWorkspace.shared.notificationCenter
        let activationToken = workspace.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak service] notification in
            let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .processIdentifier
            MainActor.assumeIsolated {
                guard let service else { return }
                let app = pid.flatMap(NSRunningApplication.init(processIdentifier:))
                    ?? NSWorkspace.shared.frontmostApplication
                service.recordActivatedApplication(app)
            }
        }
        tokens.append((workspace, activationToken))

        observe(workspace, NSWorkspace.screensDidSleepNotification) { $0.cancel(reason: "Screen locked") }
        observe(workspace, NSWorkspace.willSleepNotification) { $0.cancel(reason: "System sleep") }
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.cancel(reason: "Session inactive") }
        observe(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked")) {
            $0.cancel(reason: "Screen locked")
        }
        observe(NotificationCenter.default, NSApplication.didBecomeActiveNotification) {
            $0.refreshAccessibilityStatus()
        }
    }

    deinit {
        for (center, token) in tokens {
            center.removeObserver(token)
        }
    }
}
#endif
