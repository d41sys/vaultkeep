import Foundation
import Testing
import VaultCore
@testable import VaultKeepUI

/// Which items the clicks and keys in the main list choose.
@Suite struct ItemChoiceTests {
    let list = (0..<6).map { _ in UUID() }

    @Test func commandClickAddsToTheSelectedRowAndTakesOut() {
        var choice = ItemChoice()
        #expect(choice.toggle(list[2], selected: list[0]) == list[2])
        #expect(choice.ids == [list[0], list[2]])
        _ = choice.toggle(list[4], selected: list[2])
        #expect(choice.ids == [list[0], list[2], list[4]])
        _ = choice.toggle(list[4], selected: list[4])
        // One left: a plain selection again.
        #expect(choice.toggle(list[0], selected: list[4]) == list[2])
        #expect(choice.ids.isEmpty)
    }

    @Test func commandClickOnTheSelectedRowKeepsIt() {
        var choice = ItemChoice()
        #expect(choice.toggle(list[1], selected: list[1]) == list[1])
        #expect(choice.ids.isEmpty)
    }

    @Test func aRangeGrowsAndShrinksFromWhereItBegan() {
        var choice = ItemChoice()
        choice.extend(to: list[3], selected: list[2], in: list)
        choice.extend(to: list[4], selected: list[3], in: list)
        #expect(choice.ids == Set(list[2...4]))
        choice.extend(to: list[3], selected: list[4], in: list)
        #expect(choice.ids == Set(list[2...3]))
        choice.extend(to: list[2], selected: list[3], in: list)
        #expect(choice.ids.isEmpty)
        choice.extend(to: list[1], selected: list[2], in: list)
        #expect(choice.ids == Set(list[1...2]))
        // To the other side of the start.
        choice.extend(to: list[0], selected: list[1], in: list)
        #expect(choice.ids == Set(list[0...2]))
    }

    @Test func aShiftClickAfterACommandClickStartsThere() {
        var choice = ItemChoice()
        _ = choice.toggle(list[3], selected: list[0])
        choice.extend(to: list[5], selected: list[3], in: list)
        #expect(choice.ids == Set(list[3...5]))
    }

    @Test func aFilterTakesWhatItHidesOutOfTheChoice() {
        var choice = ItemChoice(list)
        #expect(choice.keep(list[1...3]) == nil)
        #expect(choice.ids == Set(list[1...3]))
        #expect(choice.keep([list[2], list[5]]) == list[2])
        #expect(choice.ids.isEmpty)
        // Showing everything again brings nothing back.
        #expect(choice.keep(list) == nil)
        #expect(choice.ids.isEmpty)
    }

    @Test func onceTheyAreGoneTheNextRowIsSelected() {
        #expect(ItemChoice.neighbor(of: [list[1], list[3]], in: list) == list[4])
        #expect(ItemChoice.neighbor(of: [list[3], list[5]], in: list) == list[4])
        #expect(ItemChoice.neighbor(of: Set(list), in: list) == nil)
    }

    @Test func theStatusCountsWhatChanged() {
        #expect(ItemEdits(.setArchived(true), of: list).message == "Moved 6 items to the archive")
        #expect(ItemEdits(.addTag("Work"), of: [list[0]]).message == "Added “Work” to 1 item")
        #expect(ItemEdits(.addTag("Work"), of: []).message == "All of them have “Work” already")
    }
}
