import SwiftUI
import VaultCore
import VaultPlatform

/// Adds a login (`existing == nil`, starting from `prefill`) or edits one. `onSaved` receives the saved login's id.
struct CredentialEditorView: View {
    let model: AppModel
    let existingID: UUID?
    let onSaved: (UUID) -> Void
    /// What the form opened with; only fields the user changed from this are written on save.
    let original: CredentialDraft

    @Environment(\.dismiss) private var dismiss
    @State private var draft: CredentialDraft
    @State private var showGenerator = false
    @State private var errorMessage: String?

    init(model: AppModel, existing: Credential?, prefill: CredentialDraft = CredentialDraft(),
         onSaved: @escaping (UUID) -> Void) {
        self.model = model
        existingID = existing?.id
        self.onSaved = onSaved
        original = existing.map(CredentialDraft.init) ?? prefill
        _draft = State(initialValue: original)
    }

    private var totpSecret: String { draft.totpSecret.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var previewTitle: String {
        let trimmed = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let host = draft.urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first { return host }
        return existingID == nil ? "New login" : "Edit login"
    }

    var body: some View {
        #if os(macOS)
        macBody
        #else
        iosBody
        #endif
    }

    #if os(macOS)
    private var macBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: VKSpace.sm) {
                MonogramAvatar(title: previewTitle, seed: draft.avatarSeed(title: previewTitle), size: .medium)
                Text(previewTitle)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                VKIconButton(title: draft.favorite ? "Remove from favorites" : "Add to favorites",
                             systemImage: draft.favorite ? "star.fill" : "star",
                             tint: draft.favorite ? .yellow : .secondary) { draft.favorite.toggle() }
            }
            .padding(.leading, VKSpace.md)
            .padding(.trailing, VKSpace.sm)
            .frame(height: VKLayout.headerHeight)

            Divider()

            ScrollView {
                VStack(spacing: VKSpace.sm) {
                    row("Title") {
                        TextField("Title", text: $draft.title).vkField()
                    }
                    row("Username") {
                        TextField("Username or email", text: $draft.username)
                            .textContentType(.username)
                            .plainTextEntry()
                            .vkField()
                    }
                    row("Password") {
                        HStack(spacing: VKSpace.xs) {
                            RevealableField(title: "Password", text: $draft.password) { model.copy($0) }
                            Button("Generate…") { showGenerator = true }
                                .buttonStyle(.vkSecondary)
                                .accessibilityLabel("Generate a password")
                        }
                        if !draft.password.isEmpty { StrengthMeter(password: draft.password) }
                    }
                    Divider()
                    row("Websites") { URLListEditor(urls: $draft.urls) }
                    row("One-time code") {
                        SecretTextField(title: "Secret key or otpauth:// link", text: $draft.totpSecret) { model.copy($0) }
                            .vkField()
                        if totpSecret.isEmpty {
                            Text("The setup key a website shows when you turn on two-factor authentication.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        } else if let totp = TOTP(totpSecret) {
                            HStack {
                                TOTPCodeView(totp: totp)
                                CopyFeedbackButton(label: "code") { model.copy(totp.code()) }
                            }
                        } else {
                            Label("Not a valid secret key or otpauth:// link.", systemImage: "exclamationmark.triangle.fill")
                                .font(.callout)
                                .foregroundStyle(.orange)
                        }
                    }
                    Divider()
                    row("Tags") { TagEditor(tags: $draft.tags) }
                    row("Custom fields") { CustomFieldsEditor(fields: $draft.customFields) { model.copy($0) } }
                    row("Notes") {
                        TextField("Notes", text: $draft.notes, axis: .vertical)
                            .lineLimit(3...10)
                            .vkField()
                    }
                }
                .padding(VKSpace.lg)
            }

            VKActionBar(actions: [
                VKAction(title: "Save Login", systemImage: "checkmark", shortcut: .init("s", modifiers: .command), perform: save),
                VKAction(title: "Cancel", systemImage: "xmark", shortcut: .cancelAction, perform: { dismiss() }),
            ]) {
                VKBarTitle(title: existingID == nil ? "New Login" : "Edit Login",
                           systemImage: existingID == nil ? "plus.circle.fill" : "pencil.circle.fill")
            }
        }
        .frame(width: VKLayout.editorWidth, height: VKLayout.editorHeight)
        .sheet(isPresented: $showGenerator) {
            PasswordGeneratorView(model: model) { draft.password = $0 }
                .privacyCover()
        }
        .onChange(of: draft) { model.session.noteActivity() }
        .errorAlert($errorMessage)
    }

    /// A label beside its fields, level with the first one.
    private func row(_ label: String, @ViewBuilder fields: () -> some View) -> some View {
        HStack(alignment: .top, spacing: VKSpace.md) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: VKLayout.formLabelWidth, height: VKLayout.fieldHeight, alignment: .trailing)
            VStack(alignment: .leading, spacing: VKSpace.xs, content: fields)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    #endif

    private var iosBody: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $draft.title)
                    TextField("Username or email", text: $draft.username)
                        .textContentType(.username)
                        .plainTextEntry()
                    HStack {
                        RevealableField(title: "Password", text: $draft.password) { model.copy($0) }
                        Button {
                            showGenerator = true
                        } label: {
                            Image(systemName: "wand.and.stars")
                        }
                        .buttonStyle(.borderless)
                        .help("Generate a password")
                        .accessibilityLabel("Generate a password")
                    }
                    if !draft.password.isEmpty {
                        StrengthMeter(password: draft.password)
                    }
                }

                Section("Websites") {
                    URLListEditor(urls: $draft.urls)
                }

                Section {
                    TextField("Secret key or otpauth:// link", text: $draft.totpSecret, axis: .vertical)
                        .plainTextEntry()
                    if !totpSecret.isEmpty {
                        if let totp = TOTP(totpSecret) {
                            HStack {
                                TOTPCodeView(totp: totp)
                                Spacer()
                                CopyFeedbackButton(label: "code") { model.copy(totp.code()) }
                            }
                        } else {
                            Label("Not a valid secret key or otpauth:// link.", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                    }
                } header: {
                    Text("One-time code")
                } footer: {
                    Text("The setup key a website shows when you turn on two-factor authentication.")
                }

                Section("Tags") {
                    TagEditor(tags: $draft.tags)
                }

                Section("Custom fields") {
                    CustomFieldsEditor(fields: $draft.customFields) { model.copy($0) }
                }

                Section("Notes") {
                    TextField("Notes", text: $draft.notes, axis: .vertical)
                        .lineLimit(3...12)
                }

                Section {
                    Toggle("Favorite", isOn: $draft.favorite)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(existingID == nil ? "New login" : "Edit login")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .keyboardShortcut("s", modifiers: .command)
                }
            }
            .sheet(isPresented: $showGenerator) {
                PasswordGeneratorView(model: model) { draft.password = $0 }
                    .privacyCover()
            }
            .onChange(of: draft) { model.session.noteActivity() }
            .errorAlert($errorMessage)
        }
    }

    private func save() {
        reportingErrors(to: $errorMessage) {
            let cleaned = try draft.cleaned()
            let id: UUID
            if let existingID {
                // The record may have changed by sync, AutoFill or the browser while the form was open:
                // apply only this form's edits on top of the live values.
                guard let live = model.credential(existingID) else { throw VaultError.unknownRecord(existingID) }
                try model.session.update(existingID, to: cleaned.rebased(edited: draft, original: original,
                                                                         onto: CredentialDraft(live)))
                id = existingID
            } else {
                id = try model.session.add(cleaned).id
            }
            onSaved(id)
            dismiss()
        }
    }
}

struct PasswordGeneratorView: View {
    let model: AppModel
    /// Receives the chosen password; nil shows only Copy.
    var onUse: ((String) -> Void)?

    private enum Kind: String, CaseIterable, Identifiable {
        case characters = "Characters"
        case passphrase = "Passphrase"
        var id: Self { self }
    }

    private struct Settings: Equatable {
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
    }

    @Environment(\.dismiss) private var dismiss
    @State private var settings = Settings()
    @State private var generated = ""
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(generated.isEmpty ? " " : generated)
                        .font(.title3.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, VKSpace.xxs)
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    } else {
                        StrengthMeter(password: generated)
                    }
                    HStack {
                        Button {
                            regenerate()
                        } label: {
                            Label("Regenerate", systemImage: "arrow.clockwise")
                        }
                        Spacer()
                        Button {
                            model.copy(generated)
                        } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                        }
                        .disabled(generated.isEmpty)
                    }
                    .buttonStyle(.borderless)
                }

                Section {
                    Picker("Type", selection: $settings.kind) {
                        ForEach(Kind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    switch settings.kind {
                    case .characters:
                        LabeledContent("Length: \(Int(settings.length))") {
                            Slider(value: $settings.length, in: 8...64, step: 1)
                        }
                        Toggle("Lowercase (a–z)", isOn: $settings.lowercase)
                        Toggle("Uppercase (A–Z)", isOn: $settings.uppercase)
                        Toggle("Digits (0–9)", isOn: $settings.digits)
                        Toggle("Symbols (!@#…)", isOn: $settings.symbols)
                        Toggle("Avoid look-alikes (I l 1 O 0)", isOn: $settings.excludeAmbiguous)
                    case .passphrase:
                        Stepper("Words: \(settings.words)", value: $settings.words, in: 3...12)
                        TextField("Separator", text: $settings.separator)
                        Toggle("Capitalize words", isOn: $settings.capitalize)
                        Toggle("Include a digit", isOn: $settings.includeDigit)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Password generator")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                if let onUse {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Use password") {
                            onUse(generated)
                            dismiss()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(generated.isEmpty)
                    }
                }
            }
            .onAppear(perform: regenerate)
            .onChange(of: settings) { regenerate() }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 500)
        #endif
    }

    private func regenerate() {
        do {
            switch settings.kind {
            case .characters:
                generated = try PasswordGenerator.password(PasswordOptions(
                    length: Int(settings.length), lowercase: settings.lowercase, uppercase: settings.uppercase,
                    digits: settings.digits, symbols: settings.symbols, excludeAmbiguous: settings.excludeAmbiguous))
            case .passphrase:
                generated = try PasswordGenerator.passphrase(PassphraseOptions(
                    wordCount: settings.words, separator: settings.separator, capitalize: settings.capitalize,
                    includeDigit: settings.includeDigit))
            }
            problem = nil
        } catch {
            generated = ""
            problem = ErrorText.message(for: error)
        }
        model.session.noteActivity()
    }
}
