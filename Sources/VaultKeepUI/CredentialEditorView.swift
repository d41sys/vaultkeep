import SwiftUI
import VaultCore
import VaultPlatform

/// Adds a login (`existing == nil`) or edits one. `onSaved` receives the saved login's id.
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

    init(model: AppModel, existing: Credential?, initialKind: ItemKind = .login, onSaved: @escaping (UUID) -> Void) {
        self.model = model
        existingID = existing?.id
        self.onSaved = onSaved
        if let existing {
            original = CredentialDraft(existing)
        } else {
            var empty = CredentialDraft(kind: initialKind)
            switch initialKind {
            case .wifi: empty.wifi = WiFiDetails()
            case .card: empty.card = CardDetails()
            case .identity: empty.identity = IdentityDetails()
            case .bankAccount: empty.bankAccount = BankAccountDetails()
            case .login, .secureNote: break
            }
            original = empty
        }
        _draft = State(initialValue: original)
    }

    private var totpSecret: String { draft.totpSecret.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var wifiBinding: Binding<WiFiDetails> {
        Binding(
            get: { draft.wifi ?? WiFiDetails() },
            set: { draft.wifi = $0 }
        )
    }

    private var cardBinding: Binding<CardDetails> {
        Binding(
            get: { draft.card ?? CardDetails() },
            set: { draft.card = $0 }
        )
    }

    private var identityBinding: Binding<IdentityDetails> {
        Binding(
            get: { draft.identity ?? IdentityDetails() },
            set: { draft.identity = $0 }
        )
    }

    private var bankAccountBinding: Binding<BankAccountDetails> {
        Binding(
            get: { draft.bankAccount ?? BankAccountDetails() },
            set: { draft.bankAccount = $0 }
        )
    }

    private var previewTitle: String {
        let trimmed = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let host = draft.urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first { return host }
        if let ssid = draft.wifi?.ssid.trimmingCharacters(in: .whitespacesAndNewlines), !ssid.isEmpty { return ssid }
        if let brand = draft.card?.brand.trimmingCharacters(in: .whitespacesAndNewlines), !brand.isEmpty { return brand }
        if let name = draft.identity?.fullName.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        if let bank = draft.bankAccount?.bankName.trimmingCharacters(in: .whitespacesAndNewlines), !bank.isEmpty { return bank }
        return existingID == nil ? "New \(draft.kind.displayName)" : "Edit \(draft.kind.displayName)"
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
            // Sheet Header
            HStack(spacing: 12) {
                MonogramAvatar(title: previewTitle, size: .medium)
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text(existingID == nil ? "New \(draft.kind.displayName)" : "Edit \(draft.kind.displayName)")
                        .font(.headline)
                    Text(existingID == nil ? "Add an encrypted item to your vault." : previewTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Toggle(isOn: $draft.favorite) {
                    Label("Favorite", systemImage: draft.favorite ? "star.fill" : "star")
                        .foregroundStyle(draft.favorite ? Color.yellow : Color.secondary)
                }
                .toggleStyle(.button)
                .buttonStyle(.bordered)
                .help("Mark as favorite")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: VKSpace.lg) {
                    // Item Type & Core Details
                    VStack(alignment: .leading, spacing: VKSpace.sm) {
                        VKSectionHeader(title: "\(draft.kind.displayName) Details", systemImage: draft.kind.systemImage)
                        VStack(alignment: .leading, spacing: VKSpace.sm) {
                            fieldRow("Item Type") {
                                Picker("Item Type", selection: $draft.kind) {
                                    ForEach(ItemKind.allCases, id: \.self) { kind in
                                        Label(kind.displayName, systemImage: kind.systemImage).tag(kind)
                                    }
                                }
                                .labelsHidden()
                            }

                            fieldRow("Title") {
                                TextField("Title", text: $draft.title)
                                    .textFieldStyle(.roundedBorder)
                            }

                            switch draft.kind {
                            case .login:
                                fieldRow("Username or email") {
                                    TextField("Username or email", text: $draft.username)
                                        .textFieldStyle(.roundedBorder)
                                        .textContentType(.username)
                                        .plainTextEntry()
                                }
                                fieldRow("Password") {
                                    HStack(spacing: VKSpace.xs) {
                                        RevealableField(title: "Password", text: $draft.password)
                                            .textFieldStyle(.roundedBorder)
                                        Button {
                                            showGenerator = true
                                        } label: {
                                            Label("Generate", systemImage: "wand.and.stars")
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.regular)
                                        .help("Generate a password")
                                        .accessibilityLabel("Generate a password")
                                    }
                                }
                                if !draft.password.isEmpty {
                                    StrengthMeter(password: draft.password)
                                        .padding(.top, VKSpace.xxs)
                                }

                            case .secureNote:
                                fieldRow("Note Content (Markdown supported)") {
                                    TextField("Write your encrypted note…", text: $draft.notes, axis: .vertical)
                                        .textFieldStyle(.roundedBorder)
                                        .lineLimit(6...16)
                                }

                            case .wifi:
                                WiFiEditorFields(details: wifiBinding, password: $draft.password) {
                                    showGenerator = true
                                }
                                .textFieldStyle(.roundedBorder)

                            case .card:
                                CardEditorFields(card: cardBinding)
                                    .textFieldStyle(.roundedBorder)

                            case .identity:
                                IdentityEditorFields(identity: identityBinding)
                                    .textFieldStyle(.roundedBorder)

                            case .bankAccount:
                                BankAccountEditorFields(bank: bankAccountBinding)
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                        .vkCard()
                    }

                    // Websites (shown for logins, or if already populated)
                    if draft.kind == .login || !draft.urls.isEmpty {
                        VStack(alignment: .leading, spacing: VKSpace.sm) {
                            VKSectionHeader(title: "Websites", systemImage: "globe")
                            VStack(alignment: .leading, spacing: VKSpace.xs) {
                                URLListEditor(urls: $draft.urls)
                                    .textFieldStyle(.roundedBorder)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .vkCard()
                        }
                    }

                    // One-Time Code (shown for logins, or if already populated)
                    if draft.kind == .login || !totpSecret.isEmpty {
                        VStack(alignment: .leading, spacing: VKSpace.sm) {
                            VKSectionHeader(title: "One-Time Code (2FA)", systemImage: "clock")
                            VStack(alignment: .leading, spacing: VKSpace.sm) {
                                TextField("Secret key or otpauth:// link", text: $draft.totpSecret, axis: .vertical)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.body.monospaced())
                                    .plainTextEntry()
                                if !totpSecret.isEmpty {
                                    if let totp = TOTP(totpSecret) {
                                        TOTPCodeView(totp: totp)
                                            .padding(VKSpace.xs)
                                            .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                                    } else {
                                        Label("Not a valid secret key or otpauth:// link.", systemImage: "exclamationmark.triangle")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text("The setup key a website shows when you turn on two-factor authentication.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .vkCard()
                        }
                    }

                    // Expiration Reminder
                    VStack(alignment: .leading, spacing: VKSpace.sm) {
                        VKSectionHeader(title: "Expiration", systemImage: "calendar")
                        ExpiryEditorControls(expiresAt: $draft.expiresAt)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .vkCard()
                    }

                    // Tags
                    VStack(alignment: .leading, spacing: VKSpace.sm) {
                        VKSectionHeader(title: "Tags", systemImage: "tag")
                        VStack(alignment: .leading, spacing: VKSpace.xs) {
                            TagEditor(tags: $draft.tags)
                                .textFieldStyle(.roundedBorder)
                        }
                        .vkCard()
                    }

                    // Custom Fields
                    VStack(alignment: .leading, spacing: VKSpace.sm) {
                        VKSectionHeader(title: "Custom Fields", systemImage: "list.bullet.rectangle")
                        VStack(alignment: .leading, spacing: VKSpace.sm) {
                            CustomFieldsEditor(fields: $draft.customFields)
                                .textFieldStyle(.roundedBorder)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .vkCard()
                    }

                    // Notes (for non-secureNote items)
                    if draft.kind != .secureNote {
                        VStack(alignment: .leading, spacing: VKSpace.sm) {
                            VKSectionHeader(title: "Notes", systemImage: "note.text")
                            TextField("Notes (Markdown supported)", text: $draft.notes, axis: .vertical)
                                .textFieldStyle(.plain)
                                .lineLimit(3...10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .vkCard()
                        }
                    }
                }
                .padding(VKSpace.lg)
            }

            Divider()

            // Sheet Footer
            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("s", modifiers: .command)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 620, idealHeight: 680)
        .sheet(isPresented: $showGenerator) {
            PasswordGeneratorView(model: model) { draft.password = $0 }
                .privacyCover()
        }
        .onChange(of: draft) { model.session.noteActivity() }
        .errorAlert($errorMessage)
    }

    private func fieldRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            content()
        }
    }
    #endif

    private var iosBody: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Item Type", selection: $draft.kind) {
                        ForEach(ItemKind.allCases, id: \.self) { kind in
                            Label(kind.displayName, systemImage: kind.systemImage).tag(kind)
                        }
                    }
                    TextField("Title", text: $draft.title)
                }

                switch draft.kind {
                case .login:
                    Section {
                        TextField("Username or email", text: $draft.username)
                            .textContentType(.username)
                            .plainTextEntry()
                        HStack {
                            RevealableField(title: "Password", text: $draft.password)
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

                case .secureNote:
                    Section("Note Content") {
                        TextField("Write your encrypted note…", text: $draft.notes, axis: .vertical)
                            .lineLimit(5...16)
                    }

                case .wifi:
                    Section("Wi-Fi Network") {
                        WiFiEditorFields(details: wifiBinding, password: $draft.password) {
                            showGenerator = true
                        }
                    }

                case .card:
                    Section("Card Details") {
                        CardEditorFields(card: cardBinding)
                    }

                case .identity:
                    Section("Identity Details") {
                        IdentityEditorFields(identity: identityBinding)
                    }

                case .bankAccount:
                    Section("Bank Account Details") {
                        BankAccountEditorFields(bank: bankAccountBinding)
                    }
                }

                if draft.kind == .login || !draft.urls.isEmpty {
                    Section("Websites") {
                        URLListEditor(urls: $draft.urls)
                    }
                }

                if draft.kind == .login || !totpSecret.isEmpty {
                    Section {
                        TextField("Secret key or otpauth:// link", text: $draft.totpSecret, axis: .vertical)
                            .plainTextEntry()
                        if !totpSecret.isEmpty {
                            if let totp = TOTP(totpSecret) {
                                TOTPCodeView(totp: totp)
                            } else {
                                Label("Not a valid secret key or otpauth:// link.", systemImage: "exclamationmark.triangle")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        Text("One-time code")
                    } footer: {
                        Text("The setup key a website shows when you turn on two-factor authentication.")
                    }
                }

                Section("Expiration") {
                    ExpiryEditorControls(expiresAt: $draft.expiresAt)
                }

                Section("Tags") {
                    TagEditor(tags: $draft.tags)
                }

                Section("Custom fields") {
                    CustomFieldsEditor(fields: $draft.customFields)
                }

                if draft.kind != .secureNote {
                    Section("Notes") {
                        TextField("Notes (Markdown supported)", text: $draft.notes, axis: .vertical)
                            .lineLimit(3...12)
                    }
                }

                Section {
                    Toggle("Favorite", isOn: $draft.favorite)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(existingID == nil ? "New \(draft.kind.displayName)" : "Edit \(draft.kind.displayName)")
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
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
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
