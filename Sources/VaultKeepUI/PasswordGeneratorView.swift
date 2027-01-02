import SwiftUI
import VaultCore
import VaultPlatform

/// What a generated password is made of. Kept for the next time by the generator's own window.
struct PasswordChoices: Equatable, Codable {
    enum Kind: String, CaseIterable, Identifiable, Codable {
        case characters = "Characters"
        case passphrase = "Passphrase"
        case pin = "PIN"
        var id: Self { self }
    }

    static let characterCounts = 8...64
    static let wordCounts = 3...12
    static let pinLengths = 4...12

    var kind = Kind.characters
    var length = 20.0
    var lowercase = true
    var uppercase = true
    var digits = true
    var symbols = true
    var excludeAmbiguous = false
    var words = 6
    var separator = "-"
    var capitalize = true
    var includeDigit = true
    var pinLength = 6

    func generate() throws(PasswordGenerator.Failure) -> String {
        switch kind {
        case .characters:
            try PasswordGenerator.password(PasswordOptions(
                length: Int(length), lowercase: lowercase, uppercase: uppercase, digits: digits, symbols: symbols,
                excludeAmbiguous: excludeAmbiguous))
        case .passphrase:
            try PasswordGenerator.passphrase(PassphraseOptions(
                wordCount: words, separator: separator, capitalize: capitalize, includeDigit: includeDigit))
        case .pin:
            try PasswordGenerator.password(PasswordOptions(
                length: pinLength, lowercase: false, uppercase: false, digits: true, symbols: false))
        }
    }
}

extension UserDefaults {
    var passwordChoices: PasswordChoices {
        get {
            data(forKey: "VaultKeepPasswordChoices").flatMap { try? JSONDecoder().decode(PasswordChoices.self, from: $0) }
                ?? PasswordChoices()
        }
        set { set(try? JSONEncoder().encode(newValue), forKey: "VaultKeepPasswordChoices") }
    }
}

/// The generator of the editor, as a sheet.
struct PasswordGeneratorView: View {
    let model: AppModel
    /// Receives the chosen password.
    let onUse: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var choices = PasswordChoices()
    @State private var generated = ""

    var body: some View {
        NavigationStack {
            // No PIN for a login: it is too short for anything that can be tried over the network.
            PasswordGeneratorForm(kinds: [.characters, .passphrase], choices: $choices, generated: $generated,
                                  onActivity: model.session.noteActivity) { model.copy(generated) }
                .navigationTitle("Password Generator")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Use Password") {
                            onUse(generated)
                            dismiss()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(generated.isEmpty)
                    }
                }
        }
        #if os(macOS)
        .frame(width: VKLayout.passwordSheetWidth)
        #endif
    }
}

/// A password and the choices it is made of. Makes another one when a choice changes.
struct PasswordGeneratorForm: View {
    let kinds: [PasswordChoices.Kind]
    @Binding var choices: PasswordChoices
    @Binding var generated: String
    let onActivity: () -> Void
    let copy: () -> Bool
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                HStack(spacing: VKSpace.xxs) {
                    ZStack(alignment: .leading) {
                        // Room for the longest result, so that nothing below moves while the options change.
                        Text(verbatim: " \n ")
                            .hidden()
                        Text(breakable(generated))
                            .accessibilityLabel(generated)
                    }
                    .font(.title3.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    VKIconButton(title: "Regenerate", systemImage: "arrow.clockwise", action: regenerate)
                    CopyFeedbackButton(label: "password", action: copy)
                        .disabled(generated.isEmpty)
                }
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(VKTextColor.warning)
                } else if choices.kind == .pin {
                    Text("Only for a device or card that stops after a few wrong tries.")
                        .foregroundStyle(.secondary)
                } else {
                    StrengthMeter(strength: PasswordStrength(generated))
                }
            }

            Section {
                Picker("Type", selection: $choices.kind) {
                    ForEach(kinds) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                switch choices.kind {
                case .characters:
                    let lengths = Double(PasswordChoices.characterCounts.lowerBound)...Double(PasswordChoices.characterCounts.upperBound)
                    LabeledContent("Length: \(Int(choices.length))") {
                        // Rounded here: with a step the Mac draws a mark for each of the 57 lengths.
                        Slider(value: Binding(get: { choices.length }, set: { choices.length = $0.rounded() }),
                               in: lengths)
                            // Without a step VoiceOver would move it by six characters at a time.
                            .accessibilityRepresentation {
                                Slider(value: $choices.length, in: lengths, step: 1) { Text("Length") }
                            }
                    }
                    .monospacedDigit()
                    Toggle("Lowercase (a–z)", isOn: $choices.lowercase)
                    Toggle("Uppercase (A–Z)", isOn: $choices.uppercase)
                    Toggle("Digits (0–9)", isOn: $choices.digits)
                    Toggle("Symbols (!@#…)", isOn: $choices.symbols)
                    Toggle("Avoid look-alikes (I l 1 O 0)", isOn: $choices.excludeAmbiguous)
                case .passphrase:
                    Stepper("Words: \(choices.words)", value: $choices.words, in: PasswordChoices.wordCounts)
                    TextField("Separator", text: $choices.separator)
                    Toggle("Capitalize words", isOn: $choices.capitalize)
                    Toggle("Include a digit", isOn: $choices.includeDigit)
                case .pin:
                    Stepper("Digits: \(choices.pinLength)", value: $choices.pinLength, in: PasswordChoices.pinLengths)
                }
            }
        }
        .formStyle(.grouped)
        #if os(macOS)
        .fixedSize(horizontal: false, vertical: true)
        #endif
        .onAppear(perform: regenerate)
        .onChange(of: choices) { regenerate() }
    }

    /// Random characters fill each line: a line that ends early at a symbol would make the text a line longer.
    private func breakable(_ password: String) -> String {
        choices.kind == .passphrase ? password : password.map(String.init).joined(separator: "\u{200B}")
    }

    private func regenerate() {
        do {
            generated = try choices.generate()
            problem = nil
        } catch {
            generated = ""
            problem = ErrorText.message(for: error)
        }
        onActivity()
    }
}

#if os(macOS)
/// The generator by itself, in its own window: for a password that is not for a login here. It needs no open vault.
public struct PasswordGeneratorWindow: View {
    let model: AppModel
    @State private var choices: PasswordChoices
    @State private var generated = ""
    @State private var status = VKStatus()
    /// The one that is in the list already: copying it again must not list it twice.
    @State private var kept: String?

    public init(model: AppModel) {
        self.model = model
        _choices = State(initialValue: model.defaults.passwordChoices)
    }

    public var body: some View {
        VStack(spacing: 0) {
            PasswordGeneratorForm(kinds: PasswordChoices.Kind.allCases, choices: $choices, generated: $generated,
                                  onActivity: model.session.noteActivity, copy: copy)
            Text(model.session.vault == nil
                 ? "The vault is locked, so what you copy here is not listed anywhere."
                 : "What you copy is listed in Generated Passwords.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, VKSpace.lg)
                .padding(.bottom, VKSpace.md)
            VKActionBar(actions: [VKAction(title: "Copy", systemImage: "doc.on.doc",
                                           shortcut: .init(.return, modifiers: [])) { _ = copy() }]) {
                VKStatusSwitcher(status: status) {
                    VKBarTitle(title: "Password Generator", systemImage: "wand.and.stars")
                }
            }
        }
        .frame(width: VKLayout.passwordSheetWidth)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: choices) { model.defaults.passwordChoices = choices }
    }

    private func copy() -> Bool {
        guard !generated.isEmpty else { return false }
        guard model.copy(generated) else {
            // Said here, so the main window must not bring it up later.
            model.errorMessage = nil
            status.show("Could not copy", isFailure: true)
            return false
        }
        guard model.session.vault != nil, kept != generated else {
            status.show("Copied")
            return true
        }
        do {
            try model.session.save(adding: (generated, nil))
            kept = generated
            status.show("Copied and listed")
        } catch {
            status.show("Copied, but not listed: \(ErrorText.message(for: error))", isFailure: true)
        }
        return true
    }
}

/// Opens the generator's window.
public struct PasswordGeneratorButton: View {
    @Environment(\.openWindow) private var ownOpenWindow
    private let openWindow: OpenWindowAction?

    public init() { openWindow = nil }

    /// For a window of AppKit, where the environment can open none.
    init(_ openWindow: OpenWindowAction) { self.openWindow = openWindow }

    public var body: some View {
        Button("Password Generator…", systemImage: "wand.and.stars") {
            (openWindow ?? ownOpenWindow)(id: MacWindowID.passwordGenerator)
            NSApp.activate()
        }
    }
}
#endif
