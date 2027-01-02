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
    /// The fields of the saved item, or of the one that is copied.
    private let savedFields: [CustomField]
    /// Whether a lock closed this form before.
    private let isBroughtBack: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var draft: CredentialDraft
    @State private var newTag = ""
    @State private var showGenerator = false
    @State private var showUsernameGenerator = false
    @State private var errorMessage: String?
    @State private var status = VKStatus()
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
        savedFields = existing?.customFields.value ?? []
        leftBehind = nil
        isBroughtBack = false
        _draft = State(initialValue: original)
        #if os(macOS)
        _codeImage = State(initialValue: CodeImageImport(session: model.session))
        #endif
    }

    init(model: AppModel, unsaved form: UnsavedForm.Contents, onSaved: @escaping (UUID) -> Void) {
        self.model = model
        existingID = form.itemID
        self.onSaved = onSaved
        original = form.original
        isCopy = form.isCopy
        savedFields = form.savedFields
        leftBehind = form.leftBehind
        isBroughtBack = true
        _draft = State(initialValue: form.draft)
        _newTag = State(initialValue: form.newTag)
        #if os(macOS)
        _codeImage = State(initialValue: CodeImageImport(session: model.session))
        #endif
    }

    init(model: AppModel, copying source: Credential, onSaved: @escaping (UUID) -> Void) {
        self.model = model
        existingID = nil
        self.onSaved = onSaved
        original = .copy(of: source)
        isCopy = true
        savedFields = source.customFields.value
        leftBehind = Self.leftBehind(by: source)
        isBroughtBack = false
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

    /// A note that the form opened with fields and no text, such as a passport. Its fields come first.
    private var isAboutFields: Bool { kind == .note && original.notes.isEmpty && !original.customFields.isEmpty }

    private var screenTitle: String { "\(existingID == nil ? "New" : "Edit") \(kind.title)" }

    private var totpSecret: String { draft.totpSecret.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var previewTitle: String {
        let trimmed = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let host = draft.urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first { return host }
        return "\(existingID == nil ? "New" : "Edit") \(kind.name)"
    }

    var body: some View {
        Group {
            #if os(macOS)
            macBody
            #else
            iosBody
            #endif
        }
        .onChange(of: draft, initial: true, keepForLock)
        .onChange(of: newTag, keepForLock)
        .onAppear { if isBroughtBack { status.show("Not saved yet: the vault locked", isFailure: true) } }
        .onDisappear { model.unsavedForm.contents = nil }
    }

    private func keepForLock() {
        model.unsavedForm.contents = !draft.differs(from: original) && newTag.isEmpty ? nil
            : .init(itemID: existingID, original: original, draft: draft, newTag: newTag, savedFields: savedFields,
                    isCopy: isCopy, leftBehind: leftBehind)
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
                    case .note: if isAboutFields { customFieldsRow } else { noteTextRow }
                    }
                    Divider()
                    row("Tags") { TagEditor(tags: $draft.tags, newTag: $newTag) }
                    if isAboutFields { noteTextRow } else { customFieldsRow }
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
                VKStatusSwitcher(status: status) {
                    VKBarTitle(title: screenTitle,
                               systemImage: existingID == nil ? "plus.circle.fill" : "pencil.circle.fill")
                }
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

    private var customFieldsRow: some View {
        row("Custom fields") { CustomFieldsEditor(draft: $draft, model: model, status: status) }
    }

    private var noteTextRow: some View {
        row("Text") {
            notesField("Text", minHeight: isAboutFields ? VKLayout.notesMinHeight : VKLayout.noteMinHeight)
        }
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
                case .note:
                    iosNoteSection
                    if isAboutFields { iosCustomFieldsSection }
                }

                Section("Tags") {
                    TagEditor(tags: $draft.tags, newTag: $newTag)
                }

                if !isAboutFields { iosCustomFieldsSection }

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
            #if os(iOS)
            .vkStatusBanner(status)
            #endif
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

    private var iosCustomFieldsSection: some View {
        Section("Custom fields") {
            CustomFieldsEditor(draft: $draft, model: model, status: status)
        }
    }

    private var iosNoteSection: some View {
        Section {
            startOfCopy(TextField("Title", text: $draft.title), if: true)
            TextField("Text", text: $draft.notes, axis: .vertical)
                .lineLimit((isAboutFields ? 2 : 6)...)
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
        // The form keeps them, for a save that fails.
        let filled = draft.withoutEmptyFields(saved: savedFields)
        reportingErrors(to: $errorMessage) {
            let cleaned: CredentialDraft
            do {
                cleaned = try filled.cleaned(savedSecret: existingID == nil ? "" : original.totpSecret)
            } catch DraftError.empty {
                errorMessage = kind.emptyDraftMessage
                return
            }
            let id: UUID
            if let existingID {
                // The record may have changed by sync, AutoFill or the browser while the form was open:
                // apply only this form's edits on top of the live values.
                guard let live = model.credential(existingID) else { throw VaultError.unknownRecord(existingID) }
                var merged = cleaned.rebased(edited: filled, original: original, onto: CredentialDraft(live))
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
    var explanation = "This image holds several codes. Choose the one for this login."
    var cancelKey: KeyboardShortcut?
    let choose: (CodeSetup) -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            Text(explanation)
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
                .keyboardShortcut(cancelKey)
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
            "This is a transfer code from Google Authenticator. Choose File, Codes from Google Authenticator, to take it over."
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
