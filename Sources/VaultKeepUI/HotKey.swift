#if os(macOS)
import AppKit
import Carbon.HIToolbox

/// Keys that work in every app.
struct HotKey: Codable, Equatable {
    let keyCode: UInt16
    /// As in `NSEvent.ModifierFlags`, without anything but ⌃, ⌥, ⇧ and ⌘.
    let modifiers: UInt
    /// What the key writes with the keyboard layout it was chosen on.
    let keyName: String

    enum Problem: Error, Equatable {
        /// Typing would need the keys.
        case needsModifiers
        case noName
        case usedByMacOS
        case usedByApp(command: String)
        case usedElsewhere

        var message: String {
            switch self {
            case .needsModifiers: "Hold two of ⌃, ⌥, ⇧ and ⌘ with a key, one of them ⌃ or ⌘. Or use ⌥ and the space bar, or a function key."
            case .noName: "This key cannot be used. Press another one."
            case .usedByMacOS: "macOS uses these keys. Press others, or turn them off in System Settings, Keyboard."
            case .usedByApp(let command): "VaultKeep uses these keys for “\(command)”. Press others."
            case .usedElsewhere: "Another app uses these keys. Press others."
            }
        }
    }

    private static let used: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
    private static let names: [Int: String] = [
        kVK_Space: "space", kVK_Return: "↵", kVK_ANSI_KeypadEnter: "⌤", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
        kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15",
        kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]

    /// `characters` is what the key writes without modifiers.
    init(keyCode: UInt16, flags: NSEvent.ModifierFlags, characters: String?) throws(Problem) {
        let held = flags.intersection(Self.used), special = Self.names[Int(keyCode)]
        let isEnough = held.contains(.control) || held.contains(.command)
            ? held.rawValue.nonzeroBitCount > 1 : held.contains(.option) && Int(keyCode) == kVK_Space
        guard isEnough || special?.hasPrefix("F") == true else { throw .needsModifiers }
        let written = (characters ?? "").uppercased()
        guard let name = special ?? (written.contains { $0.isLetter || $0.isNumber || $0.isPunctuation || $0.isSymbol } ? written : nil)
        else { throw .noName }
        self.keyCode = keyCode
        modifiers = held.rawValue
        keyName = name
    }

    private var flags: NSEvent.ModifierFlags { .init(rawValue: modifiers) }

    private var modifierNames: [(cap: String, spoken: String)] {
        let all: [(NSEvent.ModifierFlags, String, String)] = [
            (.control, "⌃", "Control"), (.option, "⌥", "Option"), (.shift, "⇧", "Shift"), (.command, "⌘", "Command"),
        ]
        return all.filter { flags.contains($0.0) }.map { ($0.1, $0.2) }
    }

    var keyNames: [String] { modifierNames.map(\.cap) + [keyName] }
    var spoken: String { (modifierNames.map(\.spoken) + [keyName]).joined(separator: " ") }

    fileprivate var carbonModifiers: Int {
        [(NSEvent.ModifierFlags.control, controlKey), (.option, optionKey), (.shift, shiftKey), (.command, cmdKey)]
            .reduce(0) { flags.contains($1.0) ? $0 | $1.1 : $0 }
    }

    /// Whether macOS has the keys for something of its own that is turned on, such as Spotlight.
    @MainActor fileprivate var isUsedByMacOS: Bool {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let keys = list?.takeRetainedValue() as? [[String: Any]] else { return false }
        return keys.contains {
            $0[kHISymbolicHotKeyEnabled] as? Bool == true && $0[kHISymbolicHotKeyCode] as? Int == Int(keyCode)
                && $0[kHISymbolicHotKeyModifiers] as? Int == carbonModifiers
        }
    }

    /// The command of `menu` that has the keys.
    @MainActor func command(in menu: NSMenu) -> String? {
        for item in menu.items {
            if let submenu = item.submenu, let found = command(in: submenu) { return found }
            guard !item.keyEquivalent.isEmpty, item.keyEquivalent.uppercased() == keyName else { continue }
            // A capital letter means ⇧ too.
            let capital: NSEvent.ModifierFlags = item.keyEquivalent == item.keyEquivalent.lowercased() ? [] : .shift
            if item.keyEquivalentModifierMask.union(capital).intersection(Self.used) == flags { return item.title }
        }
        return nil
    }
}

/// The one hot key of the app, as the system knows it. It needs no permission: the system tells only when these keys are
/// pressed, and nothing about others.
@MainActor
final class HotKeyRegistration {
    private let onPress: () -> Void
    private var key: EventHotKeyRef?
    private var isListening = false

    /// Lives as long as the app.
    init(onPress: @escaping () -> Void) {
        self.onPress = onPress
    }

    /// Nil frees the keys.
    func register(_ hotKey: HotKey?) throws(HotKey.Problem) {
        if let key { UnregisterEventHotKey(key) }
        key = nil
        guard let hotKey else { return }
        if hotKey.isUsedByMacOS { throw .usedByMacOS }
        listen()
        // Exclusive, since otherwise the keys would do something in two apps and nobody would be told.
        let status = RegisterEventHotKey(UInt32(hotKey.keyCode), UInt32(hotKey.carbonModifiers),
                                         EventHotKeyID(signature: 0x564B_5153, id: 1), GetEventDispatcherTarget(),
                                         OptionBits(kEventHotKeyExclusive), &key)
        guard status == noErr else { throw .usedElsewhere }
    }

    private func listen() {
        guard !isListening else { return }
        isListening = true
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetEventDispatcherTarget(), { _, _, registration in
            guard let registration else { return noErr }
            let it = Unmanaged<HotKeyRegistration>.fromOpaque(registration).takeUnretainedValue()
            MainActor.assumeIsolated { it.onPress() }
            return noErr
        }, 1, &pressed, Unmanaged.passUnretained(self).toOpaque(), nil)
    }
}
#endif
