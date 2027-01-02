import AppIntents
import VaultKeepUI

struct ShowItem: AppIntent {
    static let title: LocalizedStringResource = "Show an Item"
    static let description = IntentDescription(
        "Opens VaultKeep and searches for the words. The next action does not learn anything about the items, or whether there is one.")

    @Parameter(title: "Words", description: "What you would type in the search of VaultKeep.") var words: String

    @Dependency private var actions: ShortcutActions

    static var parameterSummary: some ParameterSummary { Summary("Show \(\.$words) in VaultKeep") }

    @MainActor
    func perform() async throws -> some IntentResult {
        try actions.showItem(words)
        return .result()
    }
}
