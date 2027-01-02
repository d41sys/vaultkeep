import AppIntents
import VaultKeepUI

// The names of the types in this folder are in the shortcuts people have made: another name would break those. Titles,
// descriptions, defaults and limits must be literals, because they are read from the source when the app is built.
// `scripts/add-actions.sh` has the list of the actions too.

struct LockVaultKeep: AppIntent {
    static let title: LocalizedStringResource = "Lock VaultKeep"
    static let description = IntentDescription("Saves your vault and locks it.")

    @Dependency private var actions: ShortcutActions

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: IntentDialog(stringLiteral: try actions.lock()))
    }
}
