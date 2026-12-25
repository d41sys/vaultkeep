import ArgumentParser
import VaultCore

/// What to generate. `add` and `edit` take the same options together with `--generate`.
struct GeneratorOptions: ParsableArguments {
    private static let lengths = 8...PasswordGenerator.maxLength
    private static let wordCounts = 3...PasswordGenerator.maxWords

    @Option(help: "Password length, \(lengths.lowerBound) to \(lengths.upperBound). (default: \(PasswordOptions().length))")
    var length: Int?
    @Flag(help: "Leave symbols out of the password.")
    var noSymbols = false
    @Flag(help: "Leave out characters that are easy to misread: I l 1 | O 0 o.")
    var noAmbiguous = false
    @Option(help: "Make a passphrase of this many words, \(wordCounts.lowerBound) to \(wordCounts.upperBound).")
    var words: Int?

    func validate() throws {
        if let length, !Self.lengths.contains(length) {
            throw ValidationError("--length must be \(Self.lengths.lowerBound) to \(Self.lengths.upperBound).")
        }
        if let words {
            if !Self.wordCounts.contains(words) {
                throw ValidationError("--words must be \(Self.wordCounts.lowerBound) to \(Self.wordCounts.upperBound).")
            }
            if length != nil || noSymbols || noAmbiguous {
                throw ValidationError("--words cannot be combined with --length, --no-symbols or --no-ambiguous.")
            }
        }
    }

    /// Whether any of these options was given.
    var isGiven: Bool { length != nil || noSymbols || noAmbiguous || words != nil }

    func generate() throws -> String {
        if let words { return try PasswordGenerator.passphrase(PassphraseOptions(wordCount: words)) }
        var options = PasswordOptions(symbols: !noSymbols, excludeAmbiguous: noAmbiguous)
        if let length { options.length = length }
        return try PasswordGenerator.password(options)
    }
}

struct Generate: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Print a new password or passphrase.",
        discussion: "Needs neither the app nor a vault.")

    @OptionGroup var options: GeneratorOptions

    func run() throws {
        try Output.write(try options.generate())
    }
}
