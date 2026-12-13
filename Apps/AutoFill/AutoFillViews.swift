import AuthenticationServices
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
        case .passkeysAndPasswords: "Choose a Passkey or Login"
        case .oneTimeCodes: "Choose a Code"
        case .credential: "VaultKeep"
        case .passkeyRegistration: "Create Passkey"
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
        case .passkeysAndPasswords(let sites, let parameters):
            CredentialPicker(model: model, sites: sites, kind: .password, passkeyParameters: parameters)
        case .oneTimeCodes(let sites):
            CredentialPicker(model: model, sites: sites, kind: .oneTimeCode)
        case .passkeyRegistration(let request):
            PasskeyRegistrationView(model: model, request: request)
        case .credential, .configuration:
            ProgressView()
        #if os(iOS)
        case .textToInsert:
            TextInsertView(model: model) { model.insert($0) }
        #endif
        #if os(iOS) && compiler(>=6.2.3)
        case .savePassword(let draft):
            SavePasswordView(model: model, draft: draft) { model.savePassword($0) }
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
            } else {
                Text("AutoFill requires \(model.biometryName). Open the VaultKeep app to enable \(model.biometryName) unlock.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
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
}

// MARK: - Passkey registration

struct PasskeyRegistrationView: View {
    let model: AutoFillModel
    let request: ASPasskeyCredentialRequest

    private var identity: ASPasskeyCredentialIdentity? {
        request.credentialIdentity as? ASPasskeyCredentialIdentity
    }

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "person.badge.key.fill")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("Save a Passkey")
                .font(.title3.weight(.semibold))
            if let identity {
                VStack(spacing: 6) {
                    Text(identity.relyingPartyIdentifier)
                        .font(.headline)
                    if !identity.userName.isEmpty {
                        Text(identity.userName)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Text("This passkey will be stored encrypted in VaultKeep and synced to your paired devices.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                Task { await model.confirmPasskeyRegistration(request) }
            } label: {
                Label("Create Passkey", systemImage: "key.fill")
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isFinishing)
            if model.isFinishing {
                ProgressView()
            }
        }
        .padding(24)
    }
}

// MARK: - Picking a login or code

struct CredentialPicker: View {
    enum Kind { case password, oneTimeCode }

    let model: AutoFillModel
    let sites: [String]
    let kind: Kind
    var passkeyParameters: ASPasskeyCredentialRequestParameters? = nil

    @State private var query = ""
    @State private var picking = false

    var body: some View {
        let passkeys = passkeyParameters.map { model.passkeys(for: $0, query: query) } ?? []
        let sections = model.sections(sites: sites, query: query, include: include)
        VStack(spacing: 0) {
            SearchField(text: $query)
                .padding([.horizontal, .bottom])
                .padding(.top, 8)
            if passkeys.isEmpty && sections.matches.isEmpty && sections.others.isEmpty {
                ContentUnavailableView(query.isEmpty ? emptyTitle : "No Results",
                                       systemImage: kind == .password ? "key" : "number",
                                       description: Text(query.isEmpty ? emptyDetail : "Nothing matches “\(query)”."))
            } else {
                List {
                    if let parameters = passkeyParameters, !passkeys.isEmpty {
                        Section("Passkeys for \(parameters.relyingPartyIdentifier)") {
                            ForEach(passkeys) { passkeyRow($0, parameters: parameters) }
                        }
                    }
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
        case .password: { _ in true }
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

    private func passkeyRow(_ credential: Credential, parameters: ASPasskeyCredentialRequestParameters) -> some View {
        Button {
            guard !picking else { return }
            picking = true
            model.fillPasskey(credential, parameters: parameters)
            picking = false
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "person.badge.key.fill")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(credential.displayTitle)
                        .lineLimit(1)
                    let user = credential.passkey.value?.userName ?? credential.username.value
                    Text(user.isEmpty ? "Passkey" : user)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Text("Passkey")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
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
    let onSave: @MainActor (SavePasswordDraft) -> Void

    @State private var draft: SavePasswordDraft
    @State private var revealsPassword = false

    init(model: AutoFillModel, draft: SavePasswordDraft, onSave: @escaping @MainActor (SavePasswordDraft) -> Void) {
        self.model = model
        self.onSave = onSave
        _draft = State(initialValue: draft)
    }

    var body: some View {
        let existing = model.existingLogin(for: draft)
        Form {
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
            } footer: {
                if let existing {
                    Text("Updates the password of “\(existing.displayTitle)”.")
                }
            }
            Section {
                Button(existing == nil ? "Save Login" : "Update Password") { onSave(draft) }
                    .disabled(draft.password.isEmpty)
            }
        }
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
