import SwiftUI
import VaultCore
import VaultPlatform

/// The extension's whole interface: a header with Cancel, then unlock or the screen for the current request.
struct AutoFillRootView: View {
    let model: AutoFillModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 480)
        #endif
    }

    private var header: some View {
        ZStack {
            Text(title)
                .font(.headline)
                .lineLimit(1)
            HStack {
                if case .configuration = model.mode {
                    Spacer()
                    Button("Done") { model.finishConfiguration() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.isFinishing)
                } else {
                    Button("Cancel", role: .cancel) { model.cancel() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(model.isFinishing)
                    Spacer()
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 12)
    }

    private var title: String {
        switch model.mode {
        case .passwords: "Choose a Login"
        case .oneTimeCodes: "Choose a Code"
        case .credential: "VaultKeep"
        case .configuration: "VaultKeep AutoFill"
        #if os(iOS)
        case .textToInsert: "Insert from VaultKeep"
        #endif
        #if os(iOS) && compiler(>=6.2.3)
        case .savePassword: "Save Login"
        case .generatePasswords: "Suggested Passwords"
        #endif
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.mode {
        case .configuration:
            ConfigurationView(model: model)
        #if os(iOS) && compiler(>=6.2.3)
        case .generatePasswords(let site, let rules):
            // Generating needs no vault, so it skips unlocking.
            GeneratePasswordsView(site: site, rules: rules) { model.completeGenerated($0) }
        #endif
        default:
            switch model.session.state {
            case .noVault:
                NoVaultView()
            case .unreachable:
                ContentUnavailableView("Vault Out of Reach", systemImage: "exclamationmark.shield",
                                       description: Text("VaultKeep cannot reach its folder. Open the VaultKeep app."))
            case .recovery:
                ContentUnavailableView("Vault Needs Recovery", systemImage: "exclamationmark.shield",
                                       description: Text("Open the VaultKeep app to get your logins back from a backup."))
            case .locked:
                UnlockView(model: model, autoBiometrics: true)
            case .unlocked:
                unlockedContent
            }
        }
    }

    @ViewBuilder
    private var unlockedContent: some View {
        switch model.mode {
        case .passwords(let sites):
            CredentialPicker(model: model, sites: sites, kind: .password)
        case .oneTimeCodes(let sites):
            CredentialPicker(model: model, sites: sites, kind: .oneTimeCode)
        case .credential, .configuration:
            ProgressView()
        #if os(iOS)
        case .textToInsert:
            TextInsertView(model: model) { model.insert($0) }
        #endif
        #if os(iOS) && compiler(>=6.2.3)
        case .savePassword(let draft):
            SavePasswordView(model: model, draft: draft) { model.savePassword($0, updating: $1) }
        case .generatePasswords:
            ProgressView()
        #endif
        }
    }
}

// MARK: - Unlock

struct NoVaultView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "lock.shield")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("No Vault Yet")
                .font(.title3.weight(.semibold))
            Text("Open the VaultKeep app to create your vault or join one from another device.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .padding()
    }
}

struct UnlockView: View {
    let model: AutoFillModel
    /// Shows the biometric prompt as soon as the view appears.
    var autoBiometrics: Bool
    var showsHeader = true

    @State private var password = ""
    @FocusState private var passwordFocused: Bool

    var body: some View {
        VStack(spacing: 16) {
            if showsHeader {
                Image(systemName: "lock.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.secondary)
                Text("VaultKeep Is Locked")
                    .font(.title3.weight(.semibold))
            }
            if model.canUseBiometrics {
                Button {
                    Task { await model.unlockWithBiometrics() }
                } label: {
                    Label("Unlock with \(model.biometryName)", systemImage: biometryIcon)
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isWorking)
            }
            VStack(spacing: 10) {
                SecureField("Master password", text: $password)
                    .accessibilityLabel("Master password")
                    .textFieldStyle(.roundedBorder)
                    .focused($passwordFocused)
                    .onSubmit(submit)
                    .frame(maxWidth: 320)
                Button("Unlock with Password", action: submit)
                    .disabled(password.isEmpty || model.isWorking)
            }
            if model.isWorking {
                ProgressView()
            }
            if let error = model.unlockError {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
        }
        .padding()
        .task {
            if autoBiometrics && model.canUseBiometrics {
                await model.unlockWithBiometrics()
            } else {
                passwordFocused = true
            }
        }
    }

    private var biometryIcon: String {
        switch BiometricKeyStore.biometryKind {
        case .faceID: "faceid"
        case .touchID: "touchid"
        case .opticID: "opticid"
        case .none: "lock.open"
        }
    }

    private func submit() {
        let typed = password
        guard !typed.isEmpty else { return }
        Task {
            await model.unlock(password: typed)
            if model.session.vault != nil { password = "" }
        }
    }
}

// MARK: - Picking a login or code

struct CredentialPicker: View {
    enum Kind { case password, oneTimeCode }

    let model: AutoFillModel
    let sites: [String]
    let kind: Kind

    @State private var query = ""
    @State private var picking = false

    var body: some View {
        let sections = model.sections(sites: sites, query: query, include: include)
        VStack(spacing: 0) {
            SearchField(text: $query)
                .padding([.horizontal, .bottom])
                .padding(.top, 8)
            if sections.matches.isEmpty && sections.others.isEmpty {
                ContentUnavailableView(query.isEmpty ? (sections.leftOut ? "Nothing for This Page" : emptyTitle) : "No Results",
                                       systemImage: kind == .password ? "key" : "number",
                                       description: Text(sections.leftOut
                                           ? "A login saved for an https site is not offered on an http page."
                                           : query.isEmpty ? emptyDetail : "Nothing matches “\(query)”."))
            } else {
                List {
                    if !sections.matches.isEmpty {
                        Section(suggestedHeader) {
                            ForEach(sections.matches) { row($0) }
                        }
                    }
                    if !sections.others.isEmpty {
                        Section(sections.matches.isEmpty ? allHeader : "Other") {
                            ForEach(sections.others) { row($0) }
                        }
                    }
                }
            }
        }
    }

    private var include: (Credential) -> Bool {
        switch kind {
        case .password: { $0.signInProvider == nil }
        case .oneTimeCode: { TOTP($0.totpSecret.value) != nil }
        }
    }

    private var suggestedHeader: String {
        guard let host = sites.first.flatMap(URLMatcher.site)?.host else { return "Suggested" }
        return "Suggested for \(host)"
    }

    private var allHeader: String { kind == .password ? "All Logins" : "All Codes" }
    private var emptyTitle: String { kind == .password ? "No Logins" : "No Verification Codes" }
    private var emptyDetail: String {
        kind == .password
            ? "Logins you add in VaultKeep appear here."
            : "Add a setup key to a login in VaultKeep to fill its codes here."
    }

    private func row(_ credential: Credential) -> some View {
        Button {
            guard !picking else { return }
            picking = true
            Task {
                switch kind {
                case .password: await model.fillPassword(credential, sites: sites)
                case .oneTimeCode: await model.fillOneTimeCode(credential, sites: sites)
                }
                picking = false
            }
        } label: {
            CredentialRow(credential: credential, showsCode: kind == .oneTimeCode)
        }
        .buttonStyle(.plain)
        .disabled(picking)
    }
}

struct CredentialRow: View {
    let credential: Credential
    var showsCode = false

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(credential.displayTitle)
                    .lineLimit(1)
                Text(credential.username.value.isEmpty ? "No username" : credential.username.value)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if showsCode, let totp = TOTP(credential.totpSecret.value) {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(totp.code(at: context.date))
                            .font(.body.monospacedDigit().weight(.semibold))
                        Text("\(totp.remaining(at: context.date))s")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

struct SearchField: View {
    @Binding var text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search", text: $text)
                .accessibilityLabel("Search")
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}

extension Credential {
    /// The title, or else the first site's host, so untitled logins still read well in lists.
    var displayTitle: String {
        if !title.value.isEmpty { return title.value }
        return urls.value.lazy.compactMap { URLMatcher.site($0)?.host }.first ?? "Untitled"
    }
}

// MARK: - Configuration

struct ConfigurationView: View {
    let model: AutoFillModel

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.green)
                Text("AutoFill Is On")
                    .font(.title2.weight(.semibold))
                Text("Choose VaultKeep when you fill a password or a verification code. You don't need to open the app first.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                switch model.session.state {
                case .noVault:
                    Text("Create your vault in the VaultKeep app, then your logins are ready to fill.")
                        .multilineTextAlignment(.center)
                case .locked:
                    Divider()
                    Text("Unlock once now so your logins show up as AutoFill suggestions right away.")
                        .multilineTextAlignment(.center)
                    UnlockView(model: model, autoBiometrics: false, showsHeader: false)
                case .unlocked:
                    ProgressView("Adding suggestions…")
                case .unreachable:
                    Text("VaultKeep cannot reach its folder. Open the VaultKeep app.")
                        .multilineTextAlignment(.center)
                case .recovery:
                    Text("Your vault file needs recovery. Open the VaultKeep app.")
                        .multilineTextAlignment(.center)
                }
            }
            .padding(24)
        }
    }
}

// MARK: - Text to insert

/// Pick a login, then the field to type into the focused text field.
struct TextInsertView: View {
    let model: AutoFillModel
    let onInsert: @MainActor (String) -> Void

    @State private var query = ""
    @State private var selected: Credential?

    var body: some View {
        if let selected {
            fields(of: selected)
        } else {
            let all = model.sections(sites: [], query: query).others
            VStack(spacing: 0) {
                SearchField(text: $query)
                    .padding([.horizontal, .bottom])
                    .padding(.top, 8)
                List(all) { credential in
                    Button {
                        selected = credential
                    } label: {
                        CredentialRow(credential: credential)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func fields(of credential: Credential) -> some View {
        List {
            Section {
                Button {
                    selected = nil
                } label: {
                    Label("All Logins", systemImage: "chevron.backward")
                }
            }
            Section(credential.displayTitle) {
                if !credential.username.value.isEmpty {
                    fieldRow("Username", shown: credential.username.value, value: credential.username.value)
                }
                if !credential.password.value.isEmpty {
                    fieldRow("Password", shown: "••••••••", value: credential.password.value)
                }
                if let totp = TOTP(credential.totpSecret.value) {
                    Button {
                        onInsert(totp.code())
                    } label: {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            LabeledContent("Verification code", value: totp.code(at: context.date))
                        }
                    }
                }
            }
            let custom = credential.customFields.value.filter { !$0.value.isEmpty }
            if !custom.isEmpty {
                Section("Other Fields") {
                    ForEach(Array(custom.enumerated()), id: \.offset) { _, field in
                        fieldRow(field.name, shown: field.isSecret ? "••••••••" : field.value, value: field.value)
                    }
                }
            }
        }
    }

    private func fieldRow(_ name: String, shown: String, value: String) -> some View {
        Button {
            onInsert(value)
        } label: {
            LabeledContent(name, value: shown)
        }
    }
}

// MARK: - Save and generate

/// Confirms a login the system captured from a form. Updating replaces only the password of the existing login.
struct SavePasswordView: View {
    let model: AutoFillModel
    /// With the login to update, or nil to add one.
    let onSave: @MainActor (SavePasswordDraft, UUID?) -> Void

    @State private var draft: SavePasswordDraft
    @State private var updateTarget: UUID?
    @State private var revealsPassword = false

    init(model: AutoFillModel, draft: SavePasswordDraft, onSave: @escaping @MainActor (SavePasswordDraft, UUID?) -> Void) {
        self.model = model
        self.onSave = onSave
        _draft = State(initialValue: draft)
    }

    var body: some View {
        let existing = model.existingLogins(for: draft)
        // Another username can take the chosen one off the list.
        let target = existing.all.first { $0.id == updateTarget } ?? existing.only
        Form {
            if let error = model.saveError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }
            Section {
                TextField("Title", text: $draft.title)
                TextField("Username", text: $draft.username)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                LabeledContent("Password") {
                    Text(revealsPassword ? draft.password : "••••••••")
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                }
                Toggle("Show password", isOn: $revealsPassword)
                LabeledContent("Website", value: URLMatcher.site(draft.site)?.host ?? draft.site)
            }
            if !existing.all.isEmpty {
                Section {
                    Picker("Update", selection: Binding(get: { target?.id }, set: { updateTarget = $0 })) {
                        if existing.only == nil {
                            Text("Choose a login").tag(UUID?.none)
                        }
                        ForEach(existing.all) { login in
                            Text(Self.label(login)).tag(UUID?.some(login.id))
                        }
                    }
                    Button("Update Password") { onSave(draft, target?.id) }
                        .disabled(draft.password.isEmpty || target == nil || model.saveError != nil)
                } footer: {
                    if let target {
                        Text("Updates the password of “\(target.displayTitle)”"
                             + (target.archived.value ? " and takes it out of the archive." : "."))
                    }
                }
            }
            Section {
                Button(existing.all.isEmpty ? "Save Login" : "Save as New Login") { onSave(draft, nil) }
                    .disabled(draft.password.isEmpty || model.saveError != nil)
            }
        }
    }
}

extension SavePasswordView {
    /// Logins on several parts of one site can have the same title and username.
    private static func label(_ login: Credential) -> String {
        let place = login.urls.value.lazy.compactMap { URLMatcher.site($0)?.place }.first ?? ""
        return [login.displayTitle, login.username.value, place].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// Offers freshly generated passwords for a sign-up form; picking one hands it to the system.
struct GeneratePasswordsView: View {
    let site: String
    let rules: String?
    let onPick: @MainActor ([GeneratedPassword]) -> Void

    @State private var suggestions: [GeneratedPassword]?

    init(site: String, rules: String?, onPick: @escaping @MainActor ([GeneratedPassword]) -> Void) {
        self.site = site
        self.rules = rules
        self.onPick = onPick
        _suggestions = State(initialValue: GeneratedPassword.suggestions(rules: rules))
    }

    var body: some View {
        if let suggestions {
            List {
                Section {
                    ForEach(suggestions, id: \.self) { suggestion in
                        Button {
                            onPick([suggestion])
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(suggestion.label)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Text(suggestion.value)
                                    .font(.body.monospaced())
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text(URLMatcher.site(site)?.host ?? site)
                } footer: {
                    if rules?.isEmpty == false {
                        Text("Follows this website's password rules.")
                    }
                }
                Section {
                    Button("Generate Again") {
                        self.suggestions = GeneratedPassword.suggestions(rules: rules)
                    }
                }
            }
        } else {
            ContentUnavailableView("Can't Generate a Password", systemImage: "exclamationmark.triangle",
                                   description: Text("This website's password rules can't be satisfied."))
        }
    }
}
