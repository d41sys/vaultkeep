#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import VaultKeepUI

/// A key does what its button says now. SwiftUI by itself goes on doing what the button did when it was first shown.
@MainActor @Suite struct ShortcutTests {
    @Observable final class Choice {
        var item: String? = "first"
        var done: [String] = []
    }

    private struct Bar: View {
        let choice: Choice

        var body: some View {
            let item = choice.item
            VKActionBar(actions: [
                VKAction(title: "Rename…", systemImage: "pencil", shortcut: .init(.return, modifiers: [])) { choice.done.append("rename \(item ?? "-")") },
                VKAction(title: "Remove", systemImage: "trash", shortcut: .init("x", modifiers: .control)) { choice.done.append("remove \(item ?? "-")") },
            ]) { Text("Tags") }
        }
    }

    private struct Prompt: View {
        let choice: Choice

        var body: some View {
            let item = choice.item
            Button("Add") { choice.done.append("add \(item ?? "-")") }
                .vkShortcut(.return, for: item)
                .disabled(item == nil)
        }
    }

    /// Presses `keys` for one choice after another, in a window that is never shown.
    private func press(_ keys: [(String, UInt16, NSEvent.ModifierFlags)], in view: some View, _ choice: Choice, for items: [String?]) throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        for item in items {
            choice.item = item
            for _ in 0..<3 { RunLoop.main.run(until: .now + 0.05); window.contentView?.layoutSubtreeIfNeeded() }
            for (characters, code, flags) in keys {
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                                          windowNumber: window.windowNumber, context: nil, characters: characters,
                                                          charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
                _ = window.performKeyEquivalent(with: event)
                RunLoop.main.run(until: .now + 0.05)
            }
        }
    }

    @Test func theKeysOfABarActOnTheItemSelectedNow() throws {
        let choice = Choice()
        try press([("\r", 36, []), ("x", 7, .control)], in: Bar(choice: choice), choice, for: ["first", "second", "third"])
        #expect(choice.done == ["rename first", "remove first", "rename second", "remove second", "rename third", "remove third"])
    }

    @Test func theKeyOfAPromptActsOnTheLastChoice() throws {
        let choice = Choice()
        try press([("\r", 36, .command)], in: Prompt(choice: choice), choice, for: [nil, "first", "second", nil, "third"])
        #expect(choice.done == ["add first", "add second", "add third"])
    }
}
#endif
