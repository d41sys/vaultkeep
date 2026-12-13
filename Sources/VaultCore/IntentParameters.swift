import Foundation

/// Password format selected by system shortcuts and automation actions.
public enum IntentPasswordStyle: String, Codable, CaseIterable, Sendable {
    case characters
    case passphrase
}

/// Validated parameters for generating a password or passphrase from a system shortcut.
public struct IntentPasswordRequest: Codable, Equatable, Sendable {
    public static let lengthRange = 8...128
    public static let defaultLength = 20
    public static let wordCountRange = 3...12
    public static let defaultWordCount = 5

    public let style: IntentPasswordStyle
    public let length: Int
    public let wordCount: Int

    public init(style: IntentPasswordStyle = .characters,
                length: Int = Self.defaultLength,
                wordCount: Int = Self.defaultWordCount) {
        self.style = style
        self.length = Self.clamp(length, to: Self.lengthRange)
        self.wordCount = Self.clamp(wordCount, to: Self.wordCountRange)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let style = try container.decode(IntentPasswordStyle.self, forKey: .style)
        let length = try container.decode(Int.self, forKey: .length)
        let wordCount = try container.decode(Int.self, forKey: .wordCount)
        self.init(style: style, length: length, wordCount: wordCount)
    }

    public var passwordOptions: PasswordOptions {
        PasswordOptions(length: length)
    }

    public var passphraseOptions: PassphraseOptions {
        PassphraseOptions(wordCount: wordCount)
    }

    public func generate() throws(PasswordGenerator.Failure) -> String {
        var rng = SystemRandomNumberGenerator()
        return try generate(using: &rng)
    }

    public func generate<R: RandomNumberGenerator>(using rng: inout R) throws(PasswordGenerator.Failure) -> String {
        switch style {
        case .characters:
            try PasswordGenerator.password(passwordOptions, using: &rng)
        case .passphrase:
            try PasswordGenerator.passphrase(passphraseOptions, using: &rng)
        }
    }

    private static func clamp(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }
}
