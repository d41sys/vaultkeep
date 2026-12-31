#if os(macOS)
import SwiftUI
import Testing
@testable import VaultKeepUI

/// The list scrolls when the place of its selected row changes.
@MainActor @Suite struct SelectableRowsTests {
    private struct Item: Identifiable { let id: String }

    private func position(of selection: String?, in sections: [[String]]) -> Int? {
        VKSelectableRows(sections: sections.map { VKRowSection(items: $0.map(Item.init)) }, selection: selection,
                         onSelect: { _ in }) { _, _ in EmptyView() } menu: { _ in EmptyView() }.selectedPosition
    }

    @Test func thePlaceOfTheSelectedRowCountsThroughTheSections() {
        #expect(position(of: "a", in: [["a", "b"], ["c"]]) == 0)
        #expect(position(of: "c", in: [["a", "b"], ["c"]]) == 2)
        // The same login after an edit moved it to the top.
        #expect(position(of: "c", in: [["c", "a", "b"]]) == 0)
        #expect(position(of: "d", in: [["a"]]) == nil)
        #expect(position(of: nil, in: [["a"]]) == nil)
    }
}
#endif
