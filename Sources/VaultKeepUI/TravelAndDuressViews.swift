import Security
import SwiftUI
import VaultCore
import VaultPlatform

// MARK: - Travel Mode Sheet

struct TravelModeSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.vkAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var safeTags: [String] = []
    @State private var newTag = ""
    @State private var masterPassword = ""
    @State private var isWorking = false
    @State private var errorMessage: String?

    private var isEnabled: Bool {
        _ = model.session.revision
        return model.session.travelMode.isEnabled
    }

    private var trimmedNewTag: String {
        newTag.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedCurrentTags: [String] {
        TravelModeConfig.normalizedTags(safeTags)
    }

    private var tagsHaveChanges: Bool {
        normalizedCurrentTags != model.session.travelMode.safeTags
    }

    private var canUseBiometricsToDisable: Bool {
        model.session.isBiometricUnlockEnabled && BiometricKeyStore.isBiometryAvailable
    }

    private var matchingPreviewCount: Int {
        let preview = TravelModeConfig(isEnabled: true, safeTags: normalizedCurrentTags)
        return model.credentials.filter { preview.isVisible($0) }.count
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: VKSpace.md) {
                    statusCard
                    safeTagsCard
                    if isEnabled {
                        disableCard
                    } else {
                        enableCard
                    }
                }
                .padding(VKSpace.md)
            }
            .navigationTitle("Travel Mode")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: VKLayout.settingsWidth, idealWidth: VKLayout.settingsWidth, minHeight: VKLayout.createVaultCardWidth)
        #endif
        .errorAlert($errorMessage)
        .onAppear {
            let stored = model.session.travelMode.safeTags
            safeTags = stored.isEmpty ? [TravelModeConfig.defaultSafeTag] : stored
        }
        .onChange(of: model.session.vault == nil) { _, isLocked in
            if isLocked {
                clearSensitiveState()
                dismiss()
            }
        }
        .onDisappear {
            clearSensitiveState()
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            HStack(spacing: VKSpace.sm) {
                Image(systemName: isEnabled ? "airplane.circle.fill" : "airplane")
                    .font(.title2)
                    .foregroundStyle(isEnabled ? accent.accentTextColor : Color.secondary)
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text(isEnabled ? "Travel Mode is Active" : "Travel Mode is Off")
                        .font(.headline)
                    Text(isEnabled
                         ? "Only items with a safe tag are visible across VaultKeep, Browser, and AutoFill."
                         : "Hide sensitive items while traveling. Nothing is deleted from your encrypted vault.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

            Divider()

            if isEnabled {
                Text("\(model.credentials.count) travel-safe \(model.credentials.count == 1 ? "login" : "logins") visible.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("\(matchingPreviewCount) of \(model.credentials.count) \(model.credentials.count == 1 ? "login matches" : "logins match") your current safe tags.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .vkCard(padding: VKSpace.md, cornerRadius: VKRadius.md)
    }

    private var safeTagsCard: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Safe Tags", systemImage: "tag")

            Text("Logins carrying any of these tags stay visible while Travel Mode is on. Matching is case-insensitive.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if safeTags.isEmpty {
                Text("No safe tags selected. All logins will be hidden while Travel Mode is on.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(VKSpace.sm)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                    .overlay {
                        RoundedRectangle(cornerRadius: VKRadius.sm)
                            .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
                    }
            } else {
                VStack(alignment: .leading, spacing: VKSpace.xs) {
                    ForEach(safeTags, id: \.self) { tag in
                        HStack(spacing: VKSpace.xs) {
                            TagPill(text: tag)
                            Spacer()
                            Button("Remove tag", systemImage: "minus.circle") {
                                withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                                    safeTags.removeAll { $0 == tag }
                                }
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .frame(width: hitTargetSize, height: hitTargetSize)
                            .vkHoverFill(cornerRadius: VKRadius.xs)
                            .help("Remove tag \(tag)")
                            .accessibilityLabel("Remove tag \(tag)")
                        }
                    }
                }
            }

            HStack(spacing: VKSpace.xs) {
                TextField("Add safe tag (e.g. travel-safe)", text: $newTag)
                    .plainTextEntry()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addTag)
                Button("Add", action: addTag)
                    .disabled(trimmedNewTag.isEmpty || safeTags.count >= TravelModeConfig.maxSafeTags)
            }

            if isEnabled && tagsHaveChanges {
                HStack {
                    Spacer()
                    Button("Save Safe Tags") {
                        reportingErrors(to: $errorMessage) {
                            try model.session.updateTravelModeTags(normalizedCurrentTags)
                            safeTags = model.session.travelMode.safeTags
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .vkCard(padding: VKSpace.md, cornerRadius: VKRadius.md)
    }

    private var enableCard: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Enable Travel Mode", systemImage: "lock.shield")
            Text("Enabling Travel Mode immediately hides non-tagged logins in this app, browser helpers, and AutoFill suggestions. Turning it back off requires verifying your master password\(canUseBiometricsToDisable ? " or \(Biometry.name)" : "").")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Enable Travel Mode") {
                    reportingErrors(to: $errorMessage) {
                        try model.session.enableTravelMode(safeTags: normalizedCurrentTags)
                        safeTags = model.session.travelMode.safeTags
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .vkCard(padding: VKSpace.md, cornerRadius: VKRadius.md)
    }

    private var disableCard: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Disable Travel Mode", systemImage: "lock.open")
            Text("Verify your master password to restore visibility of all encrypted logins.")
                .font(.callout)
                .foregroundStyle(.secondary)

            SecureField("Master password", text: $masterPassword)
                .plainTextEntry()
                .textFieldStyle(.roundedBorder)
                .disabled(isWorking)
                .onSubmit {
                    if !masterPassword.isEmpty && !isWorking {
                        Task { await disableWithPassword() }
                    }
                }

            HStack(spacing: VKSpace.xs) {
                if canUseBiometricsToDisable {
                    Button {
                        Task { await disableWithBiometrics() }
                    } label: {
                        Label("Use \(Biometry.name)", systemImage: Biometry.symbol)
                    }
                    .buttonStyle(.bordered)
                    .disabled(isWorking)
                }
                Spacer()
                if isWorking {
                    ProgressView()
                        .controlSize(.small)
                }
                Button("Disable Travel Mode") {
                    Task { await disableWithPassword() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(masterPassword.isEmpty || isWorking)
            }
        }
        .vkCard(padding: VKSpace.md, cornerRadius: VKRadius.md)
    }

    private var hitTargetSize: CGFloat {
        #if os(macOS)
        VKLayout.macControlHitArea
        #else
        44
        #endif
    }

    private func addTag() {
        let candidate = trimmedNewTag
        guard !candidate.isEmpty else { return }
        withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
            safeTags = TravelModeConfig.normalizedTags(safeTags + [candidate])
        }
        newTag = ""
    }

    private func disableWithPassword() async {
        guard !masterPassword.isEmpty, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        let entered = masterPassword
        masterPassword = ""
        do {
            try await model.session.disableTravelMode(password: entered)
        } catch {
            errorMessage = ErrorText.message(for: error)
        }
    }

    private func disableWithBiometrics() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            try await model.session.disableTravelModeWithBiometrics(reason: "Verify your identity to disable Travel Mode")
        } catch let error as BiometricError where error == .cancelled || error == .userFallback {
            return
        } catch {
            errorMessage = ErrorText.message(for: error)
        }
    }

    private func clearSensitiveState() {
        masterPassword = ""
        newTag = ""
    }
}

// MARK: - Duress Passcode Sheet

struct DuressPasscodeSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var action: DuressAction = .decoyVault
    @State private var decoyItems: [DecoyItem] = []
    @State private var newTitle = ""
    @State private var newURL = ""
    @State private var newUsername = ""
    @State private var newPassword = ""
    @State private var newNotes = ""

    @State private var masterPassword = ""
    @State private var duressPasscode = ""
    @State private var confirmPasscode = ""
    @State private var removeMasterPassword = ""
    @State private var showingRemoveConfirmation = false
    @State private var isWorking = false
    @State private var errorMessage: String?

    private var isConfigured: Bool {
        _ = model.session.revision
        return model.session.isDuressConfigured
    }

    private var canAddDecoyItem: Bool {
        decoyItems.count < DuressConfig.maxDecoyItems
            && (!newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !newUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var canSave: Bool {
        !isWorking
            && !masterPassword.isEmpty
            && !duressPasscode.isEmpty
            && duressPasscode == confirmPasscode
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: VKSpace.md) {
                    if !model.session.isDuressSupported {
                        unsupportedCard
                    } else {
                        overviewCard
                        actionCard
                        if action == .decoyVault {
                            decoyItemsCard
                        }
                        passcodeCard
                        if isConfigured {
                            removeCard
                        }
                    }
                }
                .padding(VKSpace.md)
            }
            .navigationTitle("Duress Passcode")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: VKLayout.editorMinWidth, idealWidth: VKLayout.editorIdealWidth, minHeight: VKLayout.editorMinHeight)
        #endif
        .errorAlert($errorMessage)
        .confirmationDialog("Remove Duress Passcode?",
                            isPresented: $showingRemoveConfirmation,
                            titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                Task { await removePolicy() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The duress passcode and any stored decoy entries will be removed from this device's Keychain.")
        }
        .onAppear {
            loadExistingConfiguration()
        }
        .onChange(of: model.session.vault == nil) { _, isLocked in
            if isLocked {
                clearSensitiveState()
                dismiss()
            }
        }
        .onDisappear {
            clearSensitiveState()
        }
    }

    private var unsupportedCard: some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            VKSectionHeader(title: "Unavailable in This Build", systemImage: "info.circle")
            Text("Duress passcodes are stored exclusively in the device's data-protection Keychain and require a signed VaultKeep build with a Keychain entitlement.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .vkCard(padding: VKSpace.md, cornerRadius: VKRadius.md)
    }

    private var overviewCard: some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            VKSectionHeader(title: "Optional Emergency Passcode", systemImage: "exclamationmark.shield")
            Text("Configure a separate passcode stored only in this device's Keychain (never synced and never written to disk). If entered on the unlock screen, VaultKeep executes the action chosen below.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .vkCard(padding: VKSpace.md, cornerRadius: VKRadius.md)
    }

    private var actionCard: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Action on Trigger", systemImage: "bolt.shield")
            Picker("When duress passcode is entered", selection: $action) {
                Text("Open Decoy Vault").tag(DuressAction.decoyVault)
                Text("Show Password Error").tag(DuressAction.fakeError)
                Text("Wipe Local Vault").tag(DuressAction.wipeLocal)
            }
            .pickerStyle(.segmented)

            Text(actionDescription(for: action))
                .font(.callout)
                .foregroundStyle(.secondary)

            if action == .wipeLocal {
                HStack(alignment: .top, spacing: VKSpace.xs) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.primary)
                    Text("Wipe Local Vault permanently deletes the vault file, local backups, and biometric key on this device. Paired devices keep their own copies and are not wiped.")
                        .font(.caption)
                        .foregroundStyle(.primary)
                }
                .padding(VKSpace.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                .overlay {
                    RoundedRectangle(cornerRadius: VKRadius.sm)
                        .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
                }
            }
        }
        .vkCard(padding: VKSpace.md, cornerRadius: VKRadius.md)
    }

    private var decoyItemsCard: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            HStack {
                VKSectionHeader(title: "Decoy Entries", systemImage: "tray.full")
                Spacer()
                Text("\(decoyItems.count) / \(DuressConfig.maxDecoyItems)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Text("These entries appear only in memory when the duress passcode opens a decoy session. No decoy file is ever created on disk.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if !decoyItems.isEmpty {
                VStack(spacing: VKSpace.xs) {
                    ForEach(decoyItems) { item in
                        HStack(spacing: VKSpace.xs) {
                            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                                Text(item.title.isEmpty ? "Untitled" : item.title)
                                    .font(.callout.weight(.medium))
                                if !item.username.isEmpty {
                                    Text(item.username)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button("Remove decoy entry", systemImage: "trash") {
                                withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                                    decoyItems.removeAll { $0.id == item.id }
                                }
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .frame(width: hitTargetSize, height: hitTargetSize)
                            .vkHoverFill(cornerRadius: VKRadius.xs)
                            .help("Remove decoy entry")
                            .accessibilityLabel("Remove \(item.title)")
                        }
                        .padding(.horizontal, VKSpace.sm)
                        .padding(.vertical, VKSpace.xs)
                        .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                    }
                }
            }

            if decoyItems.count < DuressConfig.maxDecoyItems {
                VStack(alignment: .leading, spacing: VKSpace.xs) {
                    TextField("Title (e.g. Webmail)", text: $newTitle)
                        .textFieldStyle(.roundedBorder)
                    TextField("Website (optional)", text: $newURL)
                        .urlEntry()
                        .textFieldStyle(.roundedBorder)
                    TextField("Username", text: $newUsername)
                        .plainTextEntry()
                        .textFieldStyle(.roundedBorder)
                    RevealableField(title: "Password", text: $newPassword)
                    TextField("Notes (optional)", text: $newNotes)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        Spacer()
                        Button("Add Decoy Entry", action: addDecoyItem)
                            .buttonStyle(.bordered)
                            .disabled(!canAddDecoyItem)
                    }
                }
                .padding(VKSpace.sm)
                .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.concentric(outer: VKRadius.md, inset: VKSpace.xs)))
            }
        }
        .vkCard(padding: VKSpace.md, cornerRadius: VKRadius.md)
    }

    private var passcodeCard: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: isConfigured ? "Update Duress Passcode" : "Set Duress Passcode", systemImage: "key.fill")

            SecureField("Current master password", text: $masterPassword)
                .plainTextEntry()
                .textFieldStyle(.roundedBorder)
                .disabled(isWorking)

            SecureField("Duress passcode", text: $duressPasscode)
                .plainTextEntry()
                .textFieldStyle(.roundedBorder)
                .disabled(isWorking)

            SecureField("Confirm duress passcode", text: $confirmPasscode)
                .plainTextEntry()
                .textFieldStyle(.roundedBorder)
                .disabled(isWorking)

            if !confirmPasscode.isEmpty && duressPasscode != confirmPasscode {
                Text("Duress passcodes do not match.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                if isWorking {
                    ProgressView()
                        .controlSize(.small)
                }
                Button(isConfigured ? "Update Duress Passcode" : "Save Duress Passcode") {
                    Task { await savePolicy() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSave)
            }
        }
        .vkCard(padding: VKSpace.md, cornerRadius: VKRadius.md)
    }

    private var removeCard: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Remove Duress Passcode", systemImage: "trash")
            Text("Verify your current master password to remove the duress passcode from this device.")
                .font(.callout)
                .foregroundStyle(.secondary)
            SecureField("Current master password", text: $removeMasterPassword)
                .plainTextEntry()
                .textFieldStyle(.roundedBorder)
                .disabled(isWorking)
            HStack {
                Spacer()
                Button("Remove Duress Passcode", role: .destructive) {
                    showingRemoveConfirmation = true
                }
                .buttonStyle(.bordered)
                .disabled(removeMasterPassword.isEmpty || isWorking)
            }
        }
        .vkCard(padding: VKSpace.md, cornerRadius: VKRadius.md)
    }

    private var hitTargetSize: CGFloat {
        #if os(macOS)
        VKLayout.macControlHitArea
        #else
        44
        #endif
    }

    private func actionDescription(for action: DuressAction) -> String {
        switch action {
        case .decoyVault:
            "Opens a temporary in-memory vault containing only your decoy entries. Your real vault stays untouched on disk, and syncing and backups are disabled during the session."
        case .fakeError:
            "Displays the standard wrong-password error without unlocking or modifying your vault."
        case .wipeLocal:
            "Deletes the local vault, backups, biometric key, and Travel Mode file immediately on this device."
        }
    }

    private func loadExistingConfiguration() {
        guard let existing = model.session.loadDuressConfig() else { return }
        action = existing.action
        decoyItems = existing.decoyItems
    }

    private func addDecoyItem() {
        guard canAddDecoyItem else { return }
        let urls = newURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [newURL]
        let item = DecoyItem(title: newTitle,
                             urls: urls,
                             username: newUsername,
                             password: newPassword,
                             notes: newNotes)
        withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
            decoyItems.append(item)
        }
        newTitle = ""
        newURL = ""
        newUsername = ""
        newPassword = ""
        newNotes = ""
    }

    private func savePolicy() async {
        guard canSave else { return }
        isWorking = true
        defer { isWorking = false }
        let currentMaster = masterPassword
        let chosenDuress = duressPasscode
        masterPassword = ""
        duressPasscode = ""
        confirmPasscode = ""
        do {
            try await model.session.configureDuress(masterPassword: currentMaster,
                                                    duressPasscode: chosenDuress,
                                                    action: action,
                                                    decoyItems: decoyItems)
            dismiss()
        } catch {
            errorMessage = Self.errorMessage(for: error)
        }
    }

    private func removePolicy() async {
        guard !removeMasterPassword.isEmpty, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        let currentMaster = removeMasterPassword
        removeMasterPassword = ""
        do {
            try await model.session.removeDuress(masterPassword: currentMaster)
            decoyItems = []
            dismiss()
        } catch {
            errorMessage = Self.errorMessage(for: error)
        }
    }

    private func clearSensitiveState() {
        masterPassword = ""
        duressPasscode = ""
        confirmPasscode = ""
        removeMasterPassword = ""
        newPassword = ""
        newNotes = ""
    }

    private static func errorMessage(for error: any Error) -> String {
        switch error {
        case let error as DuressError:
            switch error {
            case .emptyPasscode:
                "Enter a duress passcode."
            case .matchesMasterPassword:
                "The duress passcode must be different from your master password."
            case .unsupportedKDF:
                "Key derivation parameters are out of range."
            case .tooManyDecoyItems(let limit):
                "You can configure at most \(limit) decoy entries."
            }
        case let error as DuressStoreError:
            switch error {
            case .missingEntitlement:
                "This build has no Keychain entitlement, so duress passcodes are unavailable."
            case .corrupted:
                "The stored duress configuration could not be read."
            case .keychain(let status):
                "Keychain error: \((SecCopyErrorMessageString(status, nil) as String?) ?? "status \(status)")"
            }
        default:
            ErrorText.message(for: error)
        }
    }
}
