import SwiftUI
import UniformTypeIdentifiers
import VaultCore
import VaultPlatform

/// Adds an item (`existing == nil`, starting from `prefill`, which says its kind, or from a copy of `source`) or edits one.
/// `onSaved` receives the saved item's id.
struct CredentialEditorView: View {
    let model: AppModel
    let existingID: UUID?
    let onSaved: (UUID) -> Void
    /// What the form opened with; only fields the user changed from this are written on save.
    let original: CredentialDraft
    /// What a copy leaves behind, or nil for anything but a copy of an item that has such a thing.
    private let leftBehind: String?
    private let isCopy: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var draft: CredentialDraft
    @State private var newTag = ""
    @State private var showGenerator = false
    @State private var showUsernameGenerator = false
    @State private var errorMessage: String?
    @FocusState private var isNumberFocused: Bool
    /// On the field that makes a copy another item: the username of a login, the title of others.
    @FocusState private var isCopyFocused: Bool
    #if os(macOS)
    @State private var codeImage: CodeImageImport
    @State private var isChoosingImage = false
    @State private var isDropTarget = false
    /// A code that would take the place of another one, waiting for the user's word.
    @State private var replacement: Replacement?
    /// What the user agreed to: this secret in place of that code of the login.
    @State private var agreed: (secret: String, over: String)?

    private struct Replacement {
        let secret: String
        /// The code of the login that the question speaks of. Another may arrive by sync, before or while it is open.
        let over: String
        /// Asked by Save, which goes on after a yes.
        var isSaving = false
    }

    /// Whether the question is about a field the user emptied.
    private var removesCode: Bool { replacement?.isSaving == true && totpSecret.isEmpty }
    #endif

    init(model: AppModel, existing: Credential?, prefill: CredentialDraft = CredentialDraft(),
         onSaved: @escaping (UUID) -> Void) {
        self.model = model
        existingID = existing?.id
        self.onSaved = onSaved
        original = existing.map(CredentialDraft.init) ?? prefill
        isCopy = false
        leftBehind = nil
        _draft = State(initialValue: original)
        #if os(macOS)
        _codeImage = State(initialValue: CodeImageImport(session: model.session))
        #endif
    }

    init(model: AppModel, copying source: Credential, onSaved: @escaping (UUID) -> Void) {
        self.model = model
        existingID = nil
        self.onSaved = onSaved
        original = CredentialDraft(copying: source)
        isCopy = true
        leftBehind = Self.leftBehind(by: source)
        _draft = State(initialValue: original)
        #if os(macOS)
        _codeImage = State(initialValue: CodeImageImport(session: model.session))
        #endif
    }

    static func leftBehind(by source: Credential) -> String? {
        switch (source.totpSecret.value.isEmpty, source.passwordHistory.isEmpty) {
        case (true, true): nil
        case (false, true): "The one-time code is not copied."
        case (true, false): "Old passwords are not copied."
        case (false, false): "The one-time code and old passwords are not copied."
        }
    }

    private var kind: ItemKind { original.kind }

    private var screenTitle: String { "\(existingID == nil ? "New" : "Edit") \(kind.title)" }

    private var totpSecret: String { draft.totpSecret.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var previewTitle: String {
        let trimmed = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let host = draft.urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first { return host }
        return "\(existingID == nil ? "New" : "Edit") \(kind.name)"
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
                MonogramAvatar(title: previewTitle, seed: draft.avatarSeed(title: previewTitle),
                               systemImage: kind.pictureSymbol, size: .medium)
                Text(previewTitle)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                VKIconButton(title: draft.favorite ? "Remove from favorites" : "Add to favorites",
                             systemImage: draft.favorite ? "star.fill" : "star",
                             tint: draft.favorite ? .yellow : .secondary) { draft.favorite.toggle() }
            }
            .padding(.leading, VKSpace.lg)
            // The star itself, not the room around it, ends where the fields do.
            .padding(.trailing, VKSpace.sm)
            .frame(height: VKLayout.headerHeight)

            Divider()

            VKPageScroll {
                VStack(spacing: VKSpace.sm) {
                    row("Title") {
                        startOfCopy(TextField("Title", text: $draft.title), if: kind != .login).vkField("Title")
                        if let leftBehind { hint(leftBehind) }
                        if showsNoteTitleHint { hint(Self.noteTitleHint) }
                    }
                    switch kind {
                    case .login: loginRows
                    case .card: cardRows
                    case .note:
                        row("Text") {
                            notesField("Text", minHeight: VKLayout.noteMinHeight)
                        }
                    }
                    Divider()
                    row("Tags") { TagEditor(tags: $draft.tags, newTag: $newTag) }
                    row("Custom fields") { CustomFieldsEditor(fields: $draft.customFields) { model.copy($0) } }
                    if kind != .note {
                        row("Notes") {
                            notesField("Notes", minHeight: VKLayout.notesMinHeight)
                        }
                    }
                }
                .padding(VKSpace.lg)
            }

            VKActionBar(actions: [
                VKAction(title: "Save \(kind.title)", systemImage: "checkmark", shortcut: .init("s", modifiers: .command),
                         isEnabled: !codeImage.isPending, perform: save),
                VKAction(title: "Cancel", systemImage: "xmark", shortcut: .cancelAction, perform: { dismiss() }),
            ]) {
                VKBarTitle(title: screenTitle,
                           systemImage: existingID == nil ? "plus.circle.fill" : "pencil.circle.fill")
            }
        }
        .frame(width: VKLayout.editorWidth, height: VKLayout.editorHeight)
        .sheet(isPresented: $showGenerator) {
            PasswordGeneratorView(model: model) { draft.password = $0 }
                .privacyCover()
        }
        .sheet(isPresented: $showUsernameGenerator) {
            UsernameGeneratorView(model: model, username: draft.username, website: draft.urls.first { !$0.isEmpty }) {
                draft.username = $0
            }
            .privacyCover()
        }
        .onChange(of: draft) { model.session.noteActivity() }
        .onChange(of: newTag) { model.session.noteActivity() }
        .onChange(of: draft.totpSecret) {
            // What was offered or went wrong belongs to what was in the field before.
            if codeImage.state != .reading { codeImage.cancel() }
        }
        .onDisappear { codeImage.cancel() }
        .fileImporter(isPresented: $isChoosingImage, allowedContentTypes: [.image]) { result in
            switch result {
            case .success(let url): read { .file(url) }
            case .failure(let error): errorMessage = ErrorText.message(for: error)
            }
        }
        .asksToReplaceACode($replacement,
                            title: removesCode ? "Remove the one-time code?" : "Replace the one-time code?",
                            action: removesCode ? "Remove" : "Replace") { replacement in
            replacement.isSaving
                ? "This login got a new one-time code while you were editing it. If you go on, the new code is lost."
                : "The old one is lost once you save this login."
        } replace: { replacement in
            draft.totpSecret = replacement.secret
            agreed = (replacement.secret, replacement.over)
            // Once this question is closed: saving may ask another one.
            if replacement.isSaving { Task { save() } }
        } extra: { replacement in
            if replacement.isSaving {
                Button("Keep the New Code") {
                    // A field that was not edited leaves the login's code alone.
                    draft.totpSecret = original.totpSecret
                    agreed = nil
                    Task { save() }
                }
            }
        }
        .errorAlert($errorMessage)
    }

    @ViewBuilder
    private var loginRows: some View {
        row("Username") {
            HStack(spacing: VKSpace.xs) {
                startOfCopy(TextField("Username or email", text: $draft.username), if: kind == .login)
                    .textContentType(.username)
                    .plainTextEntry()
                    .vkField("Username or email")
                Button("Generate…") { showUsernameGenerator = true }
                    .buttonStyle(.vkSecondary)
                    .accessibilityLabel("Generate a username")
            }
        }
        row("Password") {
            HStack(spacing: VKSpace.xs) {
                RevealableField(title: "Password", text: $draft.password) { model.copy($0) }
                Button("Generate…") { showGenerator = true }
                    .buttonStyle(.vkSecondary)
                    .accessibilityLabel("Generate a password")
            }
            if !draft.password.isEmpty { StrengthMeter(strength: PasswordStrength(draft)) }
        }
        Divider()
        row("Websites") { URLListEditor(urls: $draft.urls) }
        oneTimeCodeRow
    }

    @ViewBuilder
    private var cardRows: some View {
        row("Name on card") {
            TextField("Name on card", text: $draft.card.holder)
                .plainTextEntry()
                .vkField("Name on card")
        }
        row("Number") {
            numberField
            if showsNumberHint { hint(Self.numberHint) }
        }
        row("Expiry date") {
            TextField("MM/YY", text: $draft.card.expiry)
                .plainTextEntry()
                .vkField("Expiry date")
        }
        row("Security code") { securityCodeField }
        row("PIN") { pinField }
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var oneTimeCodeRow: some View {
        row("One-time code") {
            SecretTextField(title: "Secret key or otpauth:// link", text: $draft.totpSecret) { model.copy($0) }
                onImage: { image in read { image } }
                .vkField("One-time code secret")
                .overlay {
                    if isDropTarget {
                        RoundedRectangle(cornerRadius: VKRadius.field).strokeBorder(.tint, lineWidth: 1.5)
                    }
                }
            if totpSecret.isEmpty {
                Text("Type the setup key a website shows for two-factor authentication, or drop or paste an image of its QR code.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let totp = TOTP(totpSecret) {
                HStack {
                    TOTPCodeView(totp: totp)
                    CopyFeedbackButton(label: "code") { model.copy(totp.code()) }
                }
            } else {
                UnusableSecretLabel()
                    .font(.callout)
            }
            switch codeImage.state {
            case .idle:
                chooseImageButton
            case .reading:
                HStack(spacing: VKSpace.xs) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Reading the image…")
                        .foregroundStyle(.secondary)
                    // A file in the cloud or on a network can take long, and Save waits meanwhile.
                    Button("Cancel") { codeImage.cancel() }
                        .buttonStyle(.vkSecondary)
                }
                // As high as the button it stands in for, so that nothing below moves.
                .frame(minHeight: VKLayout.fieldHeight)
            case .choosing(let codes):
                CodeChoices(codes: codes) { code in
                    codeImage.cancel()
                    use(code)
                } cancel: {
                    codeImage.cancel()
                }
            case .failed(let problem):
                UnusableSecretLabel(text: problem.message)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .onAppear { announce(problem.message) }
                chooseImageButton
            }
        }
        .contentShape(Rectangle())
        .onDrop(of: [.fileURL, .image], isTargeted: $isDropTarget) { providers in
            guard let provider = providers.first else { return false }
            read { try await QRImage(provider) }
            return true
        }
    }

    private var chooseImageButton: some View {
        Button("Choose QR Image…") { isChoosingImage = true }
            .buttonStyle(.vkSecondary)
    }

    private func read(_ image: @escaping @Sendable () async throws -> QRImage) {
        model.session.noteActivity()
        codeImage.read(image, found: use)
    }

    private func use(_ code: CodeSetup) {
        if codeImage.wouldReplaceACode(with: code, field: draft.totpSecret, opened: original.totpSecret,
                                       login: existingID) {
            replacement = Replacement(secret: code.link, over: original.totpSecret)
        } else {
            draft.totpSecret = code.link
        }
    }

    /// A label beside its fields, level with the first one.
    private func row(_ label: String, @ViewBuilder fields: () -> some View) -> some View {
        HStack(alignment: .top, spacing: VKSpace.md) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: VKLayout.labelWidth, height: VKLayout.fieldHeight, alignment: .trailing)
            VStack(alignment: .leading, spacing: VKSpace.xs, content: fields)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func notesField(_ name: String, minHeight: CGFloat) -> some View {
        SecretTextArea(name, text: $draft.notes, minHeight: minHeight) { model.copy($0) }
            // With the field's own, the space that centers a line in a field of one line, so the first line stands beside
            // the label.
            .padding(.vertical, VKSpace.hair)
            .vkField(name)
    }
    #endif

    /// Gives `field` the keyboard when the form opens, if the form is a copy and `isFirst`.
    @ViewBuilder
    private func startOfCopy(_ field: some View, if isFirst: Bool) -> some View {
        if isCopy, isFirst {
            field
                .focused($isCopyFocused)
                .focusedOnAppear($isCopyFocused)
        } else {
            field
        }
    }

    // MARK: Cards and notes

    private var numberField: some View {
        // Copied without the gaps between the groups.
        RevealableField(title: "Number", text: $draft.card.number, shown: Binding(
            get: { CardNumberText.grouped(draft.card.number) },
            set: { draft.card.number = CardNumberText.plain($0) })) { model.copy(CardNumberText.plain($0)) }
            .focused($isNumberFocused)
    }

    private var securityCodeField: some View {
        RevealableField(title: "Security code", text: $draft.card.code) { model.copy($0) }
    }

    private var pinField: some View {
        RevealableField(title: "PIN", text: $draft.card.pin) { model.copy($0) }
    }

    /// Not while a number of ordinary length is still being typed.
    private var showsNumberHint: Bool {
        let number = CardNumber(draft.card.number)
        return !number.digits.isEmpty && !number.isPlausible && (!isNumberFocused || number.digits.count >= 16)
    }

    private static let numberHint = "This does not look like a card number. Check it for a typo. You can save it as it is."

    private var showsNoteTitleHint: Bool {
        kind == .note && draft.title.allSatisfy(\.isWhitespace) && !draft.notes.allSatisfy(\.isWhitespace)
    }

    private static let noteTitleHint = "Without a title, lists show it as “\(CredentialDraft.untitledNote)”."

    private var iosBody: some View {
        NavigationStack {
            Form {
                switch kind {
                case .login: iosLoginSections
                case .card: iosCardSection
                case .note: iosNoteSection
                }

                Section("Tags") {
                    TagEditor(tags: $draft.tags, newTag: $newTag)
                }

                Section("Custom fields") {
                    CustomFieldsEditor(fields: $draft.customFields) { model.copy($0) }
                }

                if kind != .note {
                    Section("Notes") {
                        TextField("Notes", text: $draft.notes, axis: .vertical)
                            .lineLimit(3...12)
                            .plainTextEntry()
                            .writingToolsBehavior(.disabled)
                    }
                }

                Section {
                    Toggle("Favorite", isOn: $draft.favorite)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(screenTitle)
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
            .sheet(isPresented: $showUsernameGenerator) {
                UsernameGeneratorView(model: model, username: draft.username, website: draft.urls.first { !$0.isEmpty }) {
                    draft.username = $0
                }
                .privacyCover()
            }
            .onChange(of: draft) { model.session.noteActivity() }
            .onChange(of: newTag) { model.session.noteActivity() }
            .errorAlert($errorMessage)
        }
    }

    @ViewBuilder
    private var iosLoginSections: some View {
        Section {
            TextField("Title", text: $draft.title)
            HStack {
                startOfCopy(TextField("Username or email", text: $draft.username), if: kind == .login)
                    .textContentType(.username)
                    .plainTextEntry()
                Button {
                    showUsernameGenerator = true
                } label: {
                    Image(systemName: "wand.and.stars")
                }
                .buttonStyle(.borderless)
                .help("Generate a username")
                .accessibilityLabel("Generate a username")
            }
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
                StrengthMeter(strength: PasswordStrength(draft))
            }
        } footer: {
            if let leftBehind { Text(leftBehind).vkFooter() }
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
                    UnusableSecretLabel()
                }
            }
        } header: {
            Text("One-time code")
        } footer: {
            Text("The setup key a website shows when you turn on two-factor authentication.")
                .vkFooter()
        }
    }

    private var iosCardSection: some View {
        Section {
            startOfCopy(TextField("Title", text: $draft.title), if: true)
            TextField("Name on card", text: $draft.card.holder)
                .autocorrectionDisabled()
            numberField
            TextField("Expiry date (MM/YY)", text: $draft.card.expiry)
                .plainTextEntry()
            securityCodeField
            pinField
        } footer: {
            if showsNumberHint {
                Text(Self.numberHint)
                    .vkFooter()
            }
        }
    }

    private var iosNoteSection: some View {
        Section {
            startOfCopy(TextField("Title", text: $draft.title), if: true)
            TextField("Text", text: $draft.notes, axis: .vertical)
                .lineLimit(6...)
                .plainTextEntry()
                .writingToolsBehavior(.disabled)
        } footer: {
            if showsNoteTitleHint {
                Text(Self.noteTitleHint)
                    .vkFooter()
            }
        }
    }

    private func save() {
        // A tag typed without Return is meant too.
        draft.tags.addTag(newTag)
        newTag = ""
        reportingErrors(to: $errorMessage) {
            let cleaned: CredentialDraft
            do {
                cleaned = try draft.cleaned(savedSecret: existingID == nil ? "" : original.totpSecret)
            } catch DraftError.empty {
                errorMessage = kind.emptyDraftMessage
                return
            }
            let id: UUID
            if let existingID {
                // The record may have changed by sync, AutoFill or the browser while the form was open:
                // apply only this form's edits on top of the live values.
                guard let live = model.credential(existingID) else { throw VaultError.unknownRecord(existingID) }
                var merged = cleaned.rebased(edited: draft, original: original, onto: CredentialDraft(live))
                #if os(macOS)
                let isAgreed = agreed?.secret == draft.totpSecret
                // Also where it reads as the code the form opened with, which is otherwise no change.
                if isAgreed { merged.totpSecret = cleaned.totpSecret }
                let saved = live.totpSecret.value
                if !(isAgreed && agreed?.over == saved),
                   merged.losesACode(saved, arrivedAfter: original.totpSecret) {
                    replacement = Replacement(secret: draft.totpSecret, over: saved, isSaving: true)
                    return
                }
                #endif
                try model.session.update(existingID, to: merged)
                id = existingID
            } else {
                id = try model.session.add(cleaned).id
            }
            onSaved(id)
            dismiss()
        }
    }
}

#if os(macOS)
/// The codes of an image that holds more than one.
struct CodeChoices: View {
    let codes: [CodeSetup]
    let choose: (CodeSetup) -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            Text("This image holds several codes. Choose the one for this login.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: VKSpace.hair) {
                ForEach(Array(codes.enumerated()), id: \.offset) { index, code in
                    Button { choose(code) } label: {
                        VStack(alignment: .leading, spacing: VKSpace.hair) {
                            Text(code.issuer ?? "Code \(index + 1)")
                            if let account = code.account {
                                Text(account)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .lineLimit(1)
                        // With the box's own gap, the words start where the field's do.
                        .padding(.horizontal, VKSpace.xs)
                        .padding(.vertical, VKSpace.xxs)
                        .frame(maxWidth: .infinity, minHeight: VKLayout.fieldHeight, alignment: .leading)
                        .contentShape(Rectangle())
                        .vkHoverFill(cornerRadius: VKRadius.xs)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(VKSpace.xxs)
            .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.field))
            Button("Cancel", action: cancel)
                .buttonStyle(.vkSecondary)
        }
    }
}

extension CodeImageImport.Problem {
    var message: String {
        switch self {
        case .tooLarge: "This image has more than 50 megapixels, so it was not read. Crop it to the QR code."
        case .notAnImage: "VaultKeep cannot read this as an image."
        case .noCode(.notACode): "There is no QR code for a one-time code in this image."
        case .noCode(.unreadable): "The setup link in this QR code is damaged or incomplete."
        case .noCode(.unsupported):
            "This QR code asks for an algorithm or a number of digits that VaultKeep cannot make codes with."
        case .noCode(.counterBased):
            "This QR code is for counter-based codes. VaultKeep makes only codes that change with time."
        case .noCode(.transfer):
            "This is a transfer code from Google Authenticator. Use the setup QR code from the website instead."
        }
    }
}

extension QRImage {
    /// What was dropped on the editor: a file, or the picture itself.
    init(_ provider: NSItemProvider) async throws {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            self = .file(try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadObject(ofClass: URL.self) { url, error in
                    continuation.resume(with: url.map(Result.success) ?? .failure(error ?? Failure.notAnImage))
                }
            })
        } else {
            self = .data(try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, error in
                    continuation.resume(with: data.map(Result.success) ?? .failure(error ?? Failure.notAnImage))
                }
            })
        }
    }
}
#endif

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
                        CopyFeedbackButton(label: "password") { model.copy(generated) }
                            .disabled(generated.isEmpty)
                    }
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(VKTextColor.warning)
                    } else {
                        StrengthMeter(strength: PasswordStrength(generated))
                    }
                }

                Section {
                    Picker("Type", selection: $settings.kind) {
                        ForEach(Kind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    switch settings.kind {
                    case .characters:
                        LabeledContent("Length: \(Int(settings.length))") {
                            // Rounded here: with a step the Mac draws a mark for each of the 57 lengths.
                            Slider(value: Binding(get: { settings.length }, set: { settings.length = $0.rounded() }),
                                   in: 8...64)
                                // Without a step VoiceOver would move it by six characters at a time.
                                .accessibilityRepresentation {
                                    Slider(value: $settings.length, in: 8...64, step: 1) { Text("Length") }
                                }
                        }
                        .monospacedDigit()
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
            #if os(macOS)
            .fixedSize(horizontal: false, vertical: true)
            #endif
            .navigationTitle("Password Generator")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                if let onUse {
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
            .onAppear(perform: regenerate)
            .onChange(of: settings) { regenerate() }
        }
        #if os(macOS)
        .frame(width: VKLayout.passwordSheetWidth)
        #endif
    }

    /// Random characters fill each line: a line that ends early at a symbol would make the text a line longer.
    private func breakable(_ password: String) -> String {
        settings.kind == .characters ? password.map(String.init).joined(separator: "\u{200B}") : password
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
