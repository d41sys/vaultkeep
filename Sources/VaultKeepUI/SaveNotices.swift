import SwiftUI
import VaultPlatform
#if os(macOS)
import AppKit
#endif

/// Says that changes are not on disk, until a save succeeds, and, until the user dismisses them, which ones an
/// automatic lock dropped and that a damaged vault file was written over. Empty while there is nothing to say.
struct SaveNotices: View {
    let model: AppModel
    /// Room around the notices, for a parent that has none of its own.
    var inset: CGFloat = 0
    var isCompact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let failure = model.session.failedSave, lost = model.session.lostChanges
        let damaged = model.session.keptDamagedCopy
        VStack(spacing: VKSpace.xs) {
            if let failure {
                VKNotice(title: failure.savedUntil == nil ? "Your vault is not saved" : "Your latest changes are not saved",
                         message: UnsavedText.warning(failure),
                         actionTitle: "Try Again", isCompact: isCompact, action: retry)
            }
            if let lost {
                VKNotice(title: lost.since == nil ? "Your vault was lost" : "Some changes were lost",
                         message: UnsavedText.lost(lost),
                         actionTitle: "Dismiss", isCompact: isCompact, action: model.session.dismissLostChanges)
            }
            if let damaged {
                VKNotice(title: "Your vault file was damaged",
                         message: "VaultKeep wrote your open vault in its place. The damaged file is kept as “\(damaged)” in the Kept folder, next to the vault file.",
                         actionTitle: "Dismiss", isCompact: isCompact, action: model.session.dismissKeptDamagedCopy)
            }
        }
        .padding(failure == nil && lost == nil && damaged == nil ? 0 : inset)
        .animation(VKMotion.ui(reduceMotion: reduceMotion), value: failure == nil)
        .animation(VKMotion.ui(reduceMotion: reduceMotion), value: lost)
        .animation(VKMotion.ui(reduceMotion: reduceMotion), value: damaged)
    }

    private func retry() {
        model.session.noteActivity()
        do {
            try model.session.ensureSaved()
        } catch {
            // The notice stays on screen, with the time of this attempt.
            announce("Your changes could not be saved")
        }
    }
}

/// The wording of the notices and of the questions before a lock or quit that loses changes.
enum UnsavedText {
    static func warning(_ failure: VaultSession.FailedSave) -> String {
        "\(ErrorText.message(for: failure.error)) \(atRisk(failure.savedUntil)) are lost if VaultKeep locks or quits "
            + "before they are saved. Last tried at \(failure.lastTried.formatted(date: .omitted, time: .standard))."
    }

    static func lost(_ lost: VaultSession.LostChanges) -> String {
        "The vault locked before \(lost.since.map { "changes since \(time($0))" } ?? "its items") could be saved. "
            + "They were lost at \(time(lost.until))."
    }

    static func question(_ failure: VaultSession.FailedSave, before action: String) -> String {
        "\(ErrorText.message(for: failure.error)) \(atRisk(failure.savedUntil)) are lost if you \(action) now."
    }

    static let form = "The item you were editing is not saved. If you quit now, what you typed is lost."

    static let batch = "New items are still being saved. If you quit now, they may not be added."

    private static func atRisk(_ since: Date?) -> String {
        since.map { "Changes since \(time($0))" } ?? "All items in this vault"
    }

    private static func time(_ date: Date) -> String {
        date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
    }
}

// MARK: Locking and quitting

extension AppModel {
    /// Whether the menu bar icon should point at `SaveNotices`.
    public var hasSaveNotice: Bool { session.hasSaveNotice }

    /// Every lock the user asks for. Asks first if it would lose changes.
    public func lockVault() {
        do {
            try session.lockAfterSaving()
        } catch {
            #if os(macOS)
            if confirmsLoss(title: "Lock without saving?", action: "lock", button: "Lock Anyway") {
                session.lockDiscardingChanges()
            }
            #else
            asksBeforeLocking = true
            #endif
        }
    }

    #if os(macOS)
    /// Saves what is not on disk. If that fails, or new items are still being saved, asks the user, and returns false
    /// if the app should stay open.
    public func confirmQuit() -> Bool {
        do {
            try session.ensureSaved()
            if !session.isSavingBatch && !unsavedForm.isHolding { return true }
        } catch {}
        return confirmsLoss(title: "Quit without saving?", action: "quit", button: "Quit Anyway")
    }

    /// An app-wide alert, because locking and quitting also work from the menu bar, without a window.
    private func confirmsLoss(title: String, action: String, button: String) -> Bool {
        let unsaved = [session.failedSave.map { UnsavedText.question($0, before: action) },
                       action == "quit" && session.isSavingBatch ? UnsavedText.batch : nil,
                       action == "quit" && unsavedForm.isHolding ? UnsavedText.form : nil].compactMap(\.self)
        guard !unsaved.isEmpty else { return true }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = title
        alert.informativeText = unsaved.joined(separator: "\n\n")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: button).hasDestructiveAction = true
        NSApp.activate()
        // The user is here: the idle lock must not come just after they chose to keep the changes.
        session.noteActivity()
        defer { session.noteActivity() }
        return alert.runModal() == .alertSecondButtonReturn
    }
    #endif
}

#if os(iOS)
/// Asks before `AppModel.lockVault()` loses changes.
struct UnsavedLockAlert: ViewModifier {
    @Bindable var model: AppModel

    func body(content: Content) -> some View {
        content.alert("Lock without saving?", isPresented: $model.asksBeforeLocking,
                      presenting: model.session.failedSave) { _ in
            Button("Cancel", role: .cancel, action: model.session.noteActivity)
            Button("Lock Anyway", role: .destructive, action: model.session.lockDiscardingChanges)
        } message: { failure in
            Text(UnsavedText.question(failure, before: "lock"))
        }
    }
}
#endif
