import AppIntents
import VaultKeepUI

struct GeneratePassword: AppIntent {
    static let title: LocalizedStringResource = "Generate a Password"
    static let description = IntentDescription(
        "Copies a new password to the clipboard and lists it in Generated Passwords. The password is not passed on to the next action.")

    /// A parameter for each kind, because each has limits of its own: those of `PasswordChoices`.
    @Parameter(title: "Kind", default: .characters) var kind: PasswordKind
    @Parameter(title: "Characters", default: 20, inclusiveRange: (8, 64)) var characters: Int
    @Parameter(title: "Words", default: 6, inclusiveRange: (3, 12)) var words: Int
    @Parameter(title: "Digits", default: 6, inclusiveRange: (4, 12)) var digits: Int

    @Dependency private var actions: ShortcutActions

    static var parameterSummary: some ParameterSummary {
        Switch(\.$kind) {
            Case(.passphrase) { Summary("Generate \(\.$kind) with \(\.$words) words") }
            Case(.pin) { Summary("Generate \(\.$kind) with \(\.$digits) digits") }
            DefaultCase { Summary("Generate \(\.$kind) with \(\.$characters) characters") }
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let password: ShortcutActions.NewPassword = switch kind {
        case .characters: .characters(characters)
        case .passphrase: .words(words)
        case .pin: .digits(digits)
        }
        return .result(dialog: IntentDialog(stringLiteral: try actions.generate(password)))
    }
}

enum PasswordKind: String, AppEnum {
    case characters, passphrase, pin

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Kind of Password"
    static let caseDisplayRepresentations: [PasswordKind: DisplayRepresentation] = [
        .characters: "Password", .passphrase: "Passphrase", .pin: "PIN",
    ]
}
