#if os(macOS)
import AppKit
import Testing
@testable import VaultKeepUI

@Suite @MainActor struct HotKeyTests {
    @Test(arguments: [
        (49, [.option], " ", ["⌥", "space"]), (35, [.command, .shift], "p", ["⇧", "⌘", "P"]),
        (40, [.control, .option, .capsLock], "k", ["⌃", "⌥", "K"]), (96, [.function], "\u{F708}", ["F5"]),
    ] as [(UInt16, NSEvent.ModifierFlags, String, [String])])
    func theKeysAreNamedAsMacOSWritesThem(code: UInt16, flags: NSEvent.ModifierFlags, characters: String, names: [String]) throws {
        #expect(try HotKey(keyCode: code, flags: flags, characters: characters).keyNames == names)
    }

    /// Typing and the usual ⌘ keys of every app must go on working.
    @Test(arguments: [(8, [.command], "c"), (8, [], "c"), (8, [.shift], "c"), (8, [.option, .shift], "c"), (49, [], " "), (49, [.shift], " ")]
          as [(UInt16, NSEvent.ModifierFlags, String)])
    func keysThatTypingNeedsAreRefused(code: UInt16, flags: NSEvent.ModifierFlags, characters: String) {
        #expect(throws: HotKey.Problem.needsModifiers) { try HotKey(keyCode: code, flags: flags, characters: characters) }
    }

    @Test func aKeyThatWritesNothingIsRefused() {
        #expect(throws: HotKey.Problem.noName) { try HotKey(keyCode: 200, flags: [.command, .shift], characters: "") }
    }

    @Test func theKeysOfACommandOfTheAppAreFound() throws {
        let menu = NSMenu(), vault = NSMenuItem(), inner = NSMenu()
        let lock = NSMenuItem(title: "Lock Vault", action: nil, keyEquivalent: "l")
        lock.keyEquivalentModifierMask = [.control, .command]
        let paste = NSMenuItem(title: "Paste & Parse", action: nil, keyEquivalent: "P")
        for item in [lock, paste] { inner.addItem(item) }
        vault.submenu = inner
        menu.addItem(vault)
        #expect(try HotKey(keyCode: 37, flags: [.control, .command], characters: "l").command(in: menu) == "Lock Vault")
        #expect(try HotKey(keyCode: 35, flags: [.shift, .command], characters: "p").command(in: menu) == "Paste & Parse")
        #expect(try HotKey(keyCode: 37, flags: [.control, .option, .command], characters: "l").command(in: menu) == nil)
    }

    @Test func theChosenKeysComeBackAfterARestartAndAreFreedWhenRemoved() throws {
        let name = "HotKeyTests-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var registered: [HotKey?] = [], taken: HotKey?
        func panel() -> QuickSearchPanel {
            QuickSearchPanel(defaults: defaults) { key throws(HotKey.Problem) in
                if key != nil, key == taken { throw .usedElsewhere }
                registered.append(key)
            }
        }
        let first = panel()
        #expect(registered.isEmpty && first.hotKey == nil)
        let keys = try HotKey(keyCode: 49, flags: .option, characters: " ")
        let other = try HotKey(keyCode: 49, flags: [.option, .command], characters: " ")
        try first.choose(keys)
        #expect(panel().hotKey == keys && registered == [keys, keys])

        taken = other
        #expect(throws: HotKey.Problem.usedElsewhere) { try first.choose(other) }
        #expect(first.hotKey == keys && first.problem == nil && registered.last == keys)
        // Another app was faster.
        taken = keys
        let second = panel()
        #expect(second.hotKey == keys && second.problem == .usedElsewhere)

        try second.choose(nil)
        #expect(registered.last == .some(nil) && second.problem == nil)
        #expect(panel().hotKey == nil)
    }
}
#endif
