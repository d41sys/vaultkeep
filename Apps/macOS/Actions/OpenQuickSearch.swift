import AppIntents
import VaultKeepUI

struct OpenQuickSearch: AppIntent {
    static let title: LocalizedStringResource = "Open Quick Search"
    static let description = IntentDescription("Opens the small search of VaultKeep over the app you are in.")

    @Dependency private var actions: ShortcutActions

    @MainActor
    func perform() async throws -> some IntentResult {
        try actions.openQuickSearch()
        return .result()
    }
}
