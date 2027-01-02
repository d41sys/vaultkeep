#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import VaultBrowser
@testable import VaultCore
@testable import VaultKeepUI

/// The row that looks chosen, and that VoiceOver calls selected, is the login that the button and the key work on. A lazy
/// stack of SwiftUI by itself goes on showing a row as it was once the row stands under another title.
@MainActor @Suite struct HighlightTests {
    private let logins = [("Cloud Kitchen", "mai.tran@example.com"), ("Harbor Code", "maitran"), ("Northwind Mail", "mai.tran@example.com"),
                          ("Old Forum", "mai")].map { title, username in
        Credential(id: UUID(), draft: CredentialDraft(title: title, username: username, password: "p"),
                   stamp: Stamp(millis: 0, counter: 0, node: UUID()))
    }

    private func id(_ title: String) throws -> UUID {
        let login = logins.first { $0.title.value == title }
        return try #require(login).id
    }

    @Test func addCodeMarksTheLoginThatGetsTheCode() throws {
        var answers: [UUID] = []
        // Harbor Code is suggested, so it stands apart until something is searched for.
        let code = try CodeSetup("otpauth://totp/Harbor:maitran?secret=GEZDGNBVGY3TQOJQ&issuer=Harbor")
        let window = HiddenWindow(CodeLinkPrompt(code: code, logins: logins, onActivity: {}) {
            if case .add(let id) = $0 { answers.append(id) }
        })
        #expect(window.chosenRows() == [])
        try window.press(.down)
        #expect(window.chosenRows() == ["Harbor Code"])
        try window.press(.down)
        #expect(window.chosenRows() == ["Cloud Kitchen"])

        try window.type("mai")
        #expect(window.chosenRows() == [])
        try window.press(.down)
        #expect(window.chosenRows() == ["Cloud Kitchen"])
        try window.press(.down)
        #expect(window.chosenRows() == ["Harbor Code"])
        try window.press(.commandReturn)
        let expected = try id("Harbor Code")
        #expect(answers == [expected])
    }

    @Test func addSiteMarksTheLoginThatGetsTheSite() throws {
        var answers: [UUID?] = []
        let window = HiddenWindow(AddSitePrompt(request: BrowserAddSiteRequest(url: "https://harbor.example"), logins: logins,
                                                onActivity: {}) { answers.append($0) })
        try window.press(.down)
        #expect(window.chosenRows() == ["Cloud Kitchen"])
        try window.type("mail")
        #expect(window.chosenRows() == [])
        try window.press(.down)
        #expect(window.chosenRows() == ["Northwind Mail"])
        try window.press(.commandReturn)
        let expected = try id("Northwind Mail")
        #expect(answers == [expected])
    }

    @Observable final class Items {
        var logins: [Credential] = []
        var search = ""
        var selection: VaultItem.ID?
        var sections: [VKRowSection<VaultItem>] { VaultItem.sections(logins, filter: .all, order: .title, search: search) }
        /// What Return and the other keys work on.
        var current: VaultItem? { VaultItem.current(selection, in: sections.flatMap(\.items)) { _ in nil } }
    }

    private struct ItemList: View {
        let items: Items

        var body: some View {
            VKSelectableList(rows: VKSelectableRows(sections: items.sections, selection: items.current?.id, onSelect: { _ in }) { item, _ in
                VaultItemRow(item: item, marksFavorite: false)
            } menu: { _ in EmptyView() })
        }
    }

    @Test func theListMarksTheItemTheKeysWorkOn() throws {
        let items = Items()
        items.logins = logins
        items.logins[0].favorite.value = true
        let window = HiddenWindow(ItemList(items: items))
        func marksOnly(_ title: String) {
            window.settle()
            #expect(items.current?.title == title)
            #expect(window.chosenRows() == [title])
        }
        items.selection = .login(try id("Northwind Mail"))
        marksOnly("Northwind Mail")
        items.logins[2].favorite.value = true
        marksOnly("Northwind Mail")
        items.selection = .login(try id("Old Forum"))
        marksOnly("Old Forum")
        items.logins[2].favorite.value = false
        marksOnly("Old Forum")
        items.selection = .login(try id("Northwind Mail"))
        marksOnly("Northwind Mail")

        items.search = "o"
        items.selection = nil
        let first = items.sections.first?.items.first
        marksOnly(try #require(first).title)
        items.selection = .login(try id("Old Forum"))
        marksOnly("Old Forum")
    }
}

/// A view in a window that is never shown, with its keys, its picture and what VoiceOver reads in it.
@MainActor private final class HiddenWindow {
    enum Key { case down, commandReturn }

    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 500), styleMask: .titled, backing: .buffered,
                                  defer: false)
    private let host: NSView

    init(_ view: some View) {
        _ = NSApplication.shared
        // What a screen reader does first: until then SwiftUI says nothing of what is in a window.
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        host = NSHostingView(rootView: view.frame(width: 460, height: 500))
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        settle()
    }

    func settle() {
        for _ in 0..<8 {
            RunLoop.main.run(until: .now + 0.05)
            host.layoutSubtreeIfNeeded()
        }
    }

    private func field() throws -> NSTextField {
        func fields(_ view: NSView) -> [NSTextField] { (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields) }
        let editable = fields(host).first(where: \.isEditable)
        return try #require(editable)
    }

    private func focus() throws -> NSTextView {
        let field = try field()
        if field.currentEditor() == nil {
            window.makeFirstResponder(field)
            settle()
        }
        let editor = field.currentEditor() as? NSTextView
        return try #require(editor)
    }

    func type(_ text: String) throws {
        try focus().insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        settle()
    }

    func press(_ key: Key) throws {
        _ = try focus()
        let (characters, code, flags): (String, UInt16, NSEvent.ModifierFlags) = switch key {
        case .down: ("\u{F701}", 125, [.function, .numericPad])
        case .commandReturn: ("\r", 36, .command)
        }
        let made = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                    windowNumber: window.windowNumber, context: nil, characters: characters,
                                    charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
        let event = try #require(made)
        if key == .down { window.sendEvent(event) } else { _ = window.performKeyEquivalent(with: event) }
        settle()
    }

    /// The titles of the rows with the highlight. Fails unless VoiceOver calls the same ones selected.
    func chosenRows() -> [String] {
        let rows = rows(in: host)
        let picture = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: picture)
        let scale = CGFloat(picture.pixelsWide) / host.bounds.width, height = host.bounds.height
        let marked = rows.filter { row in
            let frame = window.convertFromScreen(row.frame)
            func shade(_ x: CGFloat) -> CGFloat {
                picture.colorAt(x: Int(x * scale), y: Int((height - frame.midY) * scale))!.usingColorSpace(.sRGB)!.alphaComponent
            }
            // The highlight is as wide as the row; beside it is only what the whole list stands on.
            return abs(shade(frame.minX + 3) - shade(frame.minX - 3)) > 0.01
        }
        let titles = marked.map(\.title), selected = rows.filter(\.isSelected).map(\.title)
        #expect(titles == selected, "VoiceOver and the picture")
        return titles
    }

    private struct Row {
        let title: String
        let frame: CGRect
        let isSelected: Bool
    }

    /// SwiftUI's elements have the methods of `NSAccessibilityProtocol` without declaring it.
    private func rows(in parent: NSObject) -> [Row] {
        func value(_ key: String, _ getter: String? = nil) -> Any? {
            parent.responds(to: Selector(getter ?? key)) ? parent.value(forKey: key) : nil
        }
        let titles = ["Cloud Kitchen", "Harbor Code", "Northwind Mail", "Old Forum"]
        if value("accessibilityRole") as? String == NSAccessibility.Role.button.rawValue,
           let label = value("accessibilityLabel") as? String, let title = titles.first(where: label.hasPrefix) {
            return [Row(title: title, frame: (value("accessibilityFrame") as? NSValue)?.rectValue ?? .zero,
                        isSelected: value("accessibilitySelected", "isAccessibilitySelected") as? Bool ?? false)]
        }
        return (value("accessibilityChildren") as? [NSObject] ?? []).flatMap(rows)
    }
}
#endif
