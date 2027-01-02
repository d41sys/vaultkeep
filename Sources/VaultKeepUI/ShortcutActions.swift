#if os(macOS)
import Foundation
import Observation
import SwiftUI
import VaultCore
import VaultPlatform

/// What the actions in the Shortcuts app do and say. The `AppIntent` types of the app only call this.
///
/// Shortcuts hands on what an action returns, to other actions and other programs. So nothing here returns, or says,
/// anything that is in the vault: no password, username or title, and not whether an item was found.
@MainActor
@Observable
public final class ShortcutActions {
    /// What a new password is made of, and how many of it.
    public enum NewPassword: Equatable, Sendable {
        case characters(Int), words(Int), digits(Int)
    }

    public enum Problem: Error, Equatable {
        case turnedOff
        case locked
        case noVault
        /// The vault cannot be unlocked before the user has seen to its file.
        case vaultUnavailable
        /// Locking now would lose changes.
        case notSaved
        case notCopied
        case wrongLength(NewPassword)
        case notGenerated(PasswordGenerator.Failure)
    }

    /// Whether the actions may do anything. Kept in the app's defaults.
    var isOn: Bool {
        didSet { defaults.set(isOn, forKey: Self.key) }
    }
    private static let key = "VaultKeepShortcutActions"

    /// Whether this build tells Shortcuts about its actions, which takes a tool of Xcode.
    static let areInBuild = Bundle.main.url(forResource: "Metadata", withExtension: "appintents") != nil

    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let windowRequests: MainWindowRequests
    @ObservationIgnored private let quickSearch: QuickSearchPanel

    init(session: VaultSession, defaults: UserDefaults, windowRequests: MainWindowRequests, quickSearch: QuickSearchPanel) {
        self.session = session
        self.defaults = defaults
        self.windowRequests = windowRequests
        self.quickSearch = quickSearch
        isOn = defaults.object(forKey: Self.key) as? Bool ?? true
    }

    /// Returns what to say. A vault that is locked already is fine. One that cannot be saved stays open, as with the
    /// app's own command, but the question whether to lose the changes is left to the window: a shortcut may run with
    /// nobody there to answer it.
    public func lock() throws(Problem) -> String {
        try checkIsOn()
        do {
            try session.lockAfterSaving()
        } catch {
            windowRequests.showWindow()
            throw .notSaved
        }
        return "VaultKeep is locked."
    }

    /// Copies a new password and returns what to say, which is never the password.
    ///
    /// Needs the vault, unlike the generator's window: there the password is on screen, while here the list of generated
    /// passwords is the only place to find it once the clipboard is cleared.
    public func generate(_ password: NewPassword) throws(Problem) -> String {
        try checkIsOn()
        guard let choices = PasswordChoices(password) else { throw .wrongLength(password) }
        try checkIsUnlocked()
        let generated: String
        do { generated = try choices.generate() } catch { throw .notGenerated(error) }
        guard session.clipboard.copy(generated) else { throw .notCopied }
        do {
            try session.save(adding: (generated, nil))
        } catch {
            return "A new password was copied, but it could not be listed in Generated Passwords. Paste it before the clipboard is cleared."
        }
        return "A new password was copied. It is also listed in Generated Passwords."
    }

    public func openQuickSearch() throws(Problem) {
        try checkIsOn()
        try checkIsUnlocked()
        quickSearch.open()
    }

    /// Opens the main window with `words` in its search field.
    public func showItem(_ words: String) throws(Problem) {
        try checkIsOn()
        try checkIsUnlocked()
        // The field has one line, and the words may come from a file.
        windowRequests.make(.search(words.split(whereSeparator: \.isNewline).joined(separator: " ")))
    }

    private func checkIsOn() throws(Problem) {
        guard isOn else { throw .turnedOff }
    }

    /// Opens the window if the vault is not open, so that the user can unlock it there.
    private func checkIsUnlocked() throws(Problem) {
        session.lockIfIdle()
        let problem: Problem
        switch session.state {
        case .unlocked: return
        case .locked: problem = .locked
        case .noVault: problem = .noVault
        case .unreachable, .recovery: problem = .vaultUnavailable
        }
        windowRequests.showWindow()
        throw problem
    }
}

extension ShortcutActions.Problem: CustomLocalizedStringResourceConvertible {
    /// Shortcuts shows this.
    public var localizedStringResource: LocalizedStringResource { "\(message)" }

    var message: String {
        switch self {
        case .turnedOff:
            "VaultKeep does not allow actions in Shortcuts. To allow them, open VaultKeep’s Settings, choose General and turn on “Allow actions in Shortcuts”."
        case .locked: "VaultKeep is locked. Unlock it in its window, then run this action again."
        case .noVault: "There is no vault yet. Set up VaultKeep in its window, then run this action again."
        case .vaultUnavailable: "VaultKeep cannot open your vault. Its window says what you can do."
        case .notSaved: "VaultKeep is still unlocked, because your latest changes could not be saved. Its window says why."
        case .notCopied: "VaultKeep could not write to the clipboard."
        case .wrongLength(.characters): Self.range(PasswordChoices.characterCounts, of: "characters")
        case .wrongLength(.words): Self.range(PasswordChoices.wordCounts, of: "words")
        case .wrongLength(.digits): Self.range(PasswordChoices.pinLengths, of: "digits")
        case .notGenerated(let failure): ErrorText.message(for: failure)
        }
    }

    private static func range(_ range: ClosedRange<Int>, of unit: String) -> String {
        "Choose from \(range.lowerBound) to \(range.upperBound) \(unit)."
    }
}

extension PasswordChoices {
    /// Everything else as the generator starts out, not as its window was left: nobody sees here that, for example, the
    /// symbols were turned off for some other password. Nil outside the limits of the generator.
    init?(_ password: ShortcutActions.NewPassword) {
        self.init()
        switch password {
        case .characters(let count):
            guard Self.characterCounts.contains(count) else { return nil }
            kind = .characters
            length = Double(count)
        case .words(let count):
            guard Self.wordCounts.contains(count) else { return nil }
            kind = .passphrase
            words = count
        case .digits(let count):
            guard Self.pinLengths.contains(count) else { return nil }
            kind = .pin
            pinLength = count
        }
    }
}

struct ShortcutActionsToggle: View {
    @Bindable var actions: ShortcutActions

    var body: some View {
        Toggle(isOn: $actions.isOn) {
            Text("Allow actions in Shortcuts")
            Text(ShortcutActions.areInBuild
                 ? "No action passes a password, username or title on to Shortcuts."
                 : "This build has no actions for the Shortcuts app. They need a build made with Xcode.")
        }
    }
}
#endif
