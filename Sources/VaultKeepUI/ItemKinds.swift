import SwiftUI
import VaultCore

/// The words and symbols of each kind of item.
extension ItemKind {
    /// In titles and menus.
    var title: String {
        switch self {
        case .login: "Login"
        case .note: "Secure Note"
        case .card: "Card"
        }
    }

    var pluralTitle: String { title + "s" }

    /// Within a sentence.
    var name: String { title.lowercased() }

    var systemImage: String {
        switch self {
        case .login: "key"
        case .note: "note.text"
        case .card: "creditcard"
        }
    }

    /// Adds one.
    var newShortcut: KeyboardShortcut {
        switch self {
        case .login: .init("n", modifiers: .command)
        case .note: .init("n", modifiers: [.shift, .command])
        case .card: .init("n", modifiers: [.option, .command])
        }
    }

    /// Said when a form is saved with nothing in it.
    var emptyDraftMessage: String {
        switch self {
        case .login: "Enter at least a title, a username or a password."
        case .note: "Enter a title or the text."
        case .card: "Enter a title or the values of the card."
        }
    }

    /// On the picture of an item. A login shows the first letter of its title instead.
    var pictureSymbol: String? { self == .login ? nil : systemImage }
}

extension Credential {
    /// What stands beside the title in a list, and how VoiceOver says it. Empty for a login with no account or address.
    var subtitle: (text: String, spoken: String) {
        switch kind {
        case .login:
            let account = username.value.isEmpty ? primaryHost ?? "" : username.value
            return (account, account)
        case .note:
            // Never its first line: a recovery phrase is plain words, so nothing tells a secret line from a harmless one.
            // One without a title is called just that.
            return displayTitle == kind.title ? ("", "") : (kind.title, kind.title)
        case .card:
            let details = card?.details ?? CardDetails()
            let number = CardNumber(details.number)
            guard !number.lastDigits.isEmpty else {
                let text = details.holder.isEmpty ? kind.title : details.holder
                return (text, text)
            }
            // The full name of this one leaves no room for the digits, which tell two cards apart.
            let brand = number.brand == .americanExpress ? "Amex" : number.brand?.name
            return ([brand, "•••• \(number.lastDigits)"].compactMap(\.self).joined(separator: " "),
                    "\(number.brand?.name ?? kind.title), ending in \(number.lastDigits)")
        }
    }
}

extension Credential {
    /// In a list of saved logins to choose from.
    var choiceLabel: String {
        [displayTitle, username.value, archived.value ? "in the archive" : ""].filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}

extension MonogramAvatar {
    /// The picture of a saved item.
    init(_ item: Credential, size: Size) {
        self.init(title: item.displayTitle, seed: item.avatarSeed, systemImage: item.kind.pictureSymbol, size: size)
    }
}

/// A card number as it is shown and copied. One with letters in it is left as it was typed.
enum CardNumberText {
    /// In groups, for reading.
    static func grouped(_ number: String) -> String {
        isNumeric(number) ? CardNumber(number).grouped : number
    }

    /// Without the spaces and dashes, which payment forms refuse.
    static func plain(_ number: String) -> String {
        isNumeric(number) ? CardNumber(number).digits : number
    }

    /// Where the caret belongs after the text was grouped anew: behind the same digit.
    static func caret(after offset: Int, in old: String, movedTo new: String) -> Int {
        let digits = old.utf16.prefix(offset).count { $0 != space }
        guard digits > 0 else { return 0 }
        var seen = 0
        for (index, unit) in new.utf16.enumerated() where unit != space {
            seen += 1
            if seen == digits { return index + 1 }
        }
        return new.utf16.count
    }

    private static let space = UInt16(0x20)

    private static func isNumeric(_ number: String) -> Bool {
        number.allSatisfy { ($0.isASCII && $0.isNumber) || $0.isWhitespace || $0 == "-" }
    }
}
