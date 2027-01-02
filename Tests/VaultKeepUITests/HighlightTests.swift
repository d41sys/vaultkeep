#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import VaultBrowser
@testable import VaultCore
@testable import VaultKeepUI
import VaultPlatform

/// The row that looks chosen, and that VoiceOver calls selected, is the login that the button and the key work on. A lazy
/// stack of SwiftUI by itself goes on showing a row as it was once the row stands under another title.
///
/// One after another: two windows at once take the keyboard from each other.
@MainActor @Suite(.serialized) struct HighlightTests {
    private static func login(_ title: String, _ username: String = "") -> Credential {
        Credential(id: UUID(), draft: CredentialDraft(title: title, username: username, password: "p"),
                   stamp: Stamp(millis: 0, counter: 0, node: UUID()))
    }

    private let logins = [login("Cloud Kitchen", "mai.tran@example.com"), login("Harbor Code", "maitran"),
                          login("Northwind Mail", "mai.tran@example.com"), login("Old Forum", "mai")]

    private func id(_ title: String) throws -> UUID {
        let login = logins.first { $0.title.value == title }
        return try #require(login).id
    }

    @Test func addCodeMarksTheLoginThatGetsTheCode() async throws {
        var answers: [UUID] = []
        // Harbor Code is suggested, so it stands apart until something is searched for.
        let code = try CodeSetup("otpauth://totp/Harbor:maitran?secret=GEZDGNBVGY3TQOJQ&issuer=Harbor")
        let window = try await HiddenWindow(CodeLinkPrompt(code: code, logins: logins, onActivity: {}) {
            if case .add(let id) = $0 { answers.append(id) }
        })
        #expect(window.chosenRows() == [])
        try await window.press(.down)
        #expect(window.chosenRows() == ["Harbor Code"])
        try await window.press(.down)
        #expect(window.chosenRows() == ["Cloud Kitchen"])

        try await window.type("mai")
        #expect(window.chosenRows() == [])
        try await window.press(.down)
        #expect(window.chosenRows() == ["Cloud Kitchen"])
        try await window.press(.down)
        #expect(window.chosenRows() == ["Harbor Code"])
        try await window.press(.commandReturn)
        let expected = try id("Harbor Code")
        #expect(answers == [expected])
    }

    @Test func addSiteMarksTheLoginThatGetsTheSite() async throws {
        var answers: [UUID?] = []
        let window = try await HiddenWindow(AddSitePrompt(request: BrowserAddSiteRequest(url: "https://harbor.example"), logins: logins,
                                                onActivity: {}) { answers.append($0) })
        try await window.press(.down)
        #expect(window.chosenRows() == ["Cloud Kitchen"])
        try await window.type("mail")
        #expect(window.chosenRows() == [])
        try await window.press(.down)
        #expect(window.chosenRows() == ["Northwind Mail"])
        try await window.press(.commandReturn)
        let expected = try id("Northwind Mail")
        #expect(answers == [expected])
    }

    @Observable final class Items {
        var logins: [Credential] = []
        var search = ""
        var selection: VaultItem.ID?
        var order = LoginOrder.title
        var sections: [VKRowSection<VaultItem>] { VaultItem.sections(logins, filter: .all, order: order, search: search) }
        /// What Return and the other keys work on.
        var current: VaultItem? { VaultItem.current(selection, in: sections.flatMap(\.items)) { _ in nil } }
    }

    private struct ItemList: View {
        let items: Items

        var body: some View {
            VKSelectableList(rows: VKSelectableRows(sections: items.sections, selection: items.current?.id, onSelect: { _ in }) { item, _ in
                VaultItemRow(item: item, marksFavorite: false)
            } menu: { _ in EmptyView() }, order: items.order)
        }
    }

    @Test func theListMarksTheItemTheKeysWorkOn() async throws {
        let items = Items()
        items.logins = logins
        items.logins[0].favorite.value = true
        let window = try await HiddenWindow(ItemList(items: items))
        func marksOnly(_ title: String) async throws {
            try await window.settle()
            #expect(items.current?.title == title)
            #expect(window.chosenRows() == [title])
        }
        items.selection = .login(try id("Northwind Mail"))
        try await marksOnly("Northwind Mail")
        items.logins[2].favorite.value = true
        try await marksOnly("Northwind Mail")
        items.selection = .login(try id("Old Forum"))
        try await marksOnly("Old Forum")
        items.logins[2].favorite.value = false
        try await marksOnly("Old Forum")
        items.selection = .login(try id("Northwind Mail"))
        try await marksOnly("Northwind Mail")

        items.search = "o"
        items.selection = nil
        let first = items.sections.first?.items.first
        let found = try #require(first)
        try await marksOnly(found.title)
        items.selection = .login(try id("Old Forum"))
        try await marksOnly("Old Forum")
    }

    /// The keys work on the selected item, so it must be on screen, however far down it is.
    @Test func aSelectedItemFarDownIsBroughtIntoView() async throws {
        let items = Items()
        items.logins = (1000..<3000).map { Self.login("Item \($0)") }
        for (place, login) in items.logins.enumerated() { items.logins[place].title.stamp.millis = UInt64(login.title.value.suffix(4))! }
        let window = try await HiddenWindow(ItemList(items: items))
        func select(_ place: Int) async throws {
            items.selection = .login(items.logins[place].id)
            try await window.settle()
            #expect(window.chosenRows() == ["Item \(1000 + place)"])
        }
        try await select(1900)
        try await select(3)
        try await select(1000)
        // The newest first: the same item is somewhere else now.
        items.selection = .login(items.logins[1900].id)
        try await window.settle()
        items.order = .dateChanged
        try await window.settle()
        #expect(window.chosenRows() == ["Item 2900"])
        try await select(0)
        try await select(1999)
    }

    @Observable final class Selection {
        var finding: PasswordFinding.ID?
    }

    private struct Findings: View {
        let checker: PasswordChecker
        let findings: PasswordCheck
        let selection: Selection

        var body: some View {
            PasswordFindingsPage(checker: checker, findings: findings, sections: PasswordFinding.sections(findings),
                                 selection: selection.finding, onShow: { _ in }, action: { _, _ in nil }, solutions: { _ in [] })
        }
    }

    @Test func aFindingFarDownIsBroughtIntoView() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "HighlightTests-\(UUID().uuidString)")
        let session = VaultSession(store: VaultStore(directory: folder), publishesAutoFillIdentities: false, observesSystemEvents: false)
        let logins = (1000..<1600).map { Self.login("Item \($0)") }
        let selection = Selection()
        let window = try await HiddenWindow(Findings(checker: PasswordChecker(session: session), findings: PasswordCheck(logins), selection: selection))
        for (problem, place) in [(PasswordFinding.Problem.weak, 550), (.reused, 2), (.reused, 500), (.weak, 1)] {
            selection.finding = PasswordFinding.ID(problem: problem, login: logins[place].id)
            try await window.settle()
            #expect(window.chosenRows() == ["Item \(1000 + place)"])
        }
    }
}

/// A view in a window that is never shown, with its keys, its picture and what VoiceOver reads in it.
@MainActor private final class HiddenWindow {
    enum Key { case down, commandReturn }

    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 500), styleMask: .titled, backing: .buffered,
                                  defer: false)
    private let host: NSView

    init(_ view: some View) async throws {
        _ = NSApplication.shared
        // What a screen reader does first: until then SwiftUI says nothing of what is in a window.
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        host = NSHostingView(rootView: view.frame(width: 460, height: 500))
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        try await settle()
    }

    /// Waits most of the time, so the other tests that need the main thread get it.
    func settle() async throws {
        for _ in 0..<8 {
            update()
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    private func update() {
        RunLoop.main.run(until: .now + 0.002)
        host.layoutSubtreeIfNeeded()
    }

    private func field() throws -> NSTextField {
        func fields(_ view: NSView) -> [NSTextField] { (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields) }
        let editable = fields(host).first(where: \.isEditable)
        return try #require(editable)
    }

    private func focus() async throws -> NSTextView {
        let field = try field()
        if field.currentEditor() == nil {
            window.makeFirstResponder(field)
            try await settle()
        }
        let editor = field.currentEditor() as? NSTextView
        return try #require(editor)
    }

    func type(_ text: String) async throws {
        try await focus().insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle()
    }

    func press(_ key: Key) async throws {
        _ = try await focus()
        let (characters, code, flags): (String, UInt16, NSEvent.ModifierFlags) = switch key {
        case .down: ("\u{F701}", 125, [.function, .numericPad])
        case .commandReturn: ("\r", 36, .command)
        }
        let made = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                    windowNumber: window.windowNumber, context: nil, characters: characters,
                                    charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
        let event = try #require(made)
        if key == .down { window.sendEvent(event) } else { _ = window.performKeyEquivalent(with: event) }
        try await settle()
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

    /// The rows that are on screen. SwiftUI's elements have the methods of `NSAccessibilityProtocol` without declaring it.
    private func rows(in parent: NSObject, of list: CGRect? = nil) -> [Row] {
        func value(_ key: String, _ getter: String? = nil) -> Any? {
            parent.responds(to: Selector(getter ?? key)) ? parent.value(forKey: key) : nil
        }
        let role = value("accessibilityRole") as? String
        let list = role == NSAccessibility.Role.scrollArea.rawValue ? value("accessibilityFrame") as? CGRect : list
        if let list, role == NSAccessibility.Role.button.rawValue, let label = value("accessibilityLabel") as? String,
           let frame = value("accessibilityFrame") as? CGRect, list.contains(CGPoint(x: frame.midX, y: frame.midY)) {
            return [Row(title: String(label.prefix { $0 != "," }), frame: frame,
                        isSelected: value("accessibilitySelected", "isAccessibilitySelected") as? Bool ?? false)]
        }
        return (value("accessibilityChildren") as? [NSObject] ?? []).flatMap { rows(in: $0, of: list) }
    }
}
#endif
