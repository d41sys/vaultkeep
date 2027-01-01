#if os(macOS)
import AppKit
#endif
import SwiftUI
import VaultCore
import VaultPlatform

struct OnboardingView: View {
    let model: AppModel

    private enum Route: Hashable {
        case create, join
        #if os(macOS)
        case backup(URL)
        #endif
    }

    #if os(macOS)
    @State private var route: Route?
    @State private var isPickingBackup = false
    @State private var errorMessage: String?

    var body: some View {
        Group {
            switch route {
            case nil:
                welcome {
                    Button("Create a New Vault") { route = .create }
                        .buttonStyle(.vk(isPrimary: true, fillsWidth: true))
                    Button("Start from a Backup File…") { isPickingBackup = true }
                        .buttonStyle(.vk(isPrimary: false, fillsWidth: true))
                    Button { route = .join } label: { experimental("Join from Another Device") }
                        .buttonStyle(.vk(isPrimary: false, fillsWidth: true))
                }
            case .create: CreateVaultView(model: model, onBack: { route = nil })
            case .join: JoinVaultView(model: model, onBack: { route = nil })
            case .backup(let file): StartFromBackupView(model: model, file: file, onBack: { route = nil })
            }
        }
        // Any file can be picked, as a copy may have any name. The next screen says when one is no vault file.
        .fileImporter(isPresented: $isPickingBackup, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let file): route = .backup(file)
            case .failure(let error): errorMessage = ErrorText.message(for: error)
            }
        }
        .errorAlert($errorMessage)
        .ignoresSafeArea(.container, edges: .top)
    }
    #else
    var body: some View {
        NavigationStack {
            welcome {
                NavigationLink("Create a new vault", value: Route.create)
                    .buttonStyle(.vk(isPrimary: true, fillsWidth: true))
                NavigationLink(value: Route.join) { experimental("Join from another device") }
                    .buttonStyle(.vk(isPrimary: false, fillsWidth: true))
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .create: CreateVaultView(model: model)
                case .join: JoinVaultView(model: model)
                }
            }
        }
    }
    #endif

    /// Joining needs sync, which the first screen already has to say is experimental.
    private func experimental(_ title: String) -> some View {
        HStack(spacing: VKSpace.xs) {
            Text(title)
            ExperimentalPill()
        }
    }

    private func welcome(@ViewBuilder buttons: () -> some View) -> some View {
        VStack(spacing: VKSpace.xl) {
            VaultShieldEmblem(symbol: "lock.shield.fill", size: 72)
            VStack(spacing: VKSpace.xs) {
                Text("Welcome to VaultKeep")
                    .font(.title.weight(.semibold))
                Text("Your passwords stay on your devices. No account, no server.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.center)
            VStack(spacing: VKSpace.xs, content: buttons)
        }
        .frame(maxWidth: VKLayout.signInWidth)
        .padding(VKSpace.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct CreateVaultView: View {
    let model: AppModel
    #if os(macOS)
    let onBack: () -> Void
    #endif
    @State private var password = ""
    @State private var confirmation = ""
    @State private var enableBiometrics = BiometricKeyStore.isBiometryAvailable
    @State private var isCreating = false
    @State private var errorMessage: String?
    #if os(macOS)
    @FocusState private var passwordFocused: Bool
    #endif

    static let minimumLength = 8
    private let biometryAvailable = BiometricKeyStore.isBiometryAvailable

    private var isValid: Bool {
        password.count >= Self.minimumLength && password == confirmation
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
            VKPageHeader(title: "Create a Vault", onBack: onBack) {}
                .disabled(isCreating)
            VKPageScroll {
                VStack(alignment: .leading, spacing: VKSpace.lg) {
                    VStack(alignment: .leading, spacing: VKSpace.xs) {
                        Text("Choose a master password")
                            .font(.title2.weight(.semibold))
                        Text("This is the only password you need to remember. It never leaves this device and cannot be recovered: if you forget it, the vault cannot be opened.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: VKSpace.xs) {
                        SecureField("Master password", text: $password)
                            .textContentType(.newPassword)
                            .focused($passwordFocused)
                            .focusedOnAppear($passwordFocused)
                            .vkField("Master password")
                        SecureField("Confirm master password", text: $confirmation)
                            .textContentType(.newPassword)
                            .onSubmit(create)
                            .vkField("Confirm master password")
                        if !password.isEmpty { StrengthMeter(strength: PasswordStrength(password)) }
                        if !password.isEmpty, password.count < Self.minimumLength {
                            Text("Use at least \(Self.minimumLength) characters. A few unrelated words make a strong, memorable password.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if !confirmation.isEmpty, password != confirmation {
                            Label("The passwords do not match.", systemImage: "exclamationmark.circle.fill")
                                .font(.callout)
                                .foregroundStyle(VKTextColor.danger)
                        }
                    }

                    if biometryAvailable {
                        VStack(alignment: .leading, spacing: VKSpace.xxs) {
                            Toggle("Unlock with \(Biometry.name)", isOn: $enableBiometrics)
                            Text("You can change this later in Settings.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        BiometryUnavailableNote()
                    }
                }
                .disabled(isCreating)
                .padding(VKSpace.xl)
                .frame(maxWidth: VKLayout.onboardingWidth + 2 * VKSpace.xl)
                .frame(maxWidth: .infinity)
            }
            .vkBelowHeader()
            VKActionBar(actions: [VKAction(title: "Create Vault", systemImage: "checkmark", shortcut: .defaultAction,
                                           isEnabled: isValid && !isCreating, perform: create)]) {
                VKBarTitle(title: isCreating ? "Creating vault…" : "VaultKeep",
                           systemImage: isCreating ? nil : "lock.shield.fill")
            }
        }
        // The field loses the keyboard while it is disabled.
        .onChange(of: isCreating) { if !isCreating { passwordFocused = true } }
        .errorAlert($errorMessage)
    }
    #endif

    private var iosBody: some View {
        Form {
            Section {
                SecureField("Master password", text: $password)
                    .textContentType(.newPassword)
                SecureField("Confirm master password", text: $confirmation)
                    .textContentType(.newPassword)
                    .onSubmit(create)
                if !password.isEmpty {
                    StrengthMeter(strength: PasswordStrength(password))
                }
                if !password.isEmpty, password.count < Self.minimumLength {
                    Text("Use at least \(Self.minimumLength) characters. A few unrelated words make a strong, memorable password.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !confirmation.isEmpty, password != confirmation {
                    Text("The passwords do not match.")
                        .font(.caption)
                        .foregroundStyle(VKTextColor.danger)
                }
            } header: {
                Text("Master password")
            } footer: {
                Text("This is the only password you need to remember. It never leaves this device and cannot be recovered: if you forget it, the vault cannot be opened.")
                    .vkFooter()
            }
            if biometryAvailable {
                Section {
                    Toggle("Unlock with \(Biometry.name)", isOn: $enableBiometrics)
                } footer: {
                    Text("You can change this later in Settings.")
                        .vkFooter()
                }
            } else if Biometry.unavailableInThisBuild != nil {
                Section { BiometryUnavailableNote() }
            }
            Section {
                Button(action: create) {
                    HStack {
                        Spacer()
                        if isCreating {
                            ProgressView().controlSize(.small)
                            Text("Creating vault…")
                        } else {
                            Text("Create vault")
                        }
                        Spacer()
                    }
                }
                .disabled(!isValid || isCreating)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("New vault")
        .errorAlert($errorMessage)
    }

    private func create() {
        guard isValid, !isCreating else { return }
        isCreating = true
        let password = password, biometrics = enableBiometrics && biometryAvailable
        Task {
            defer { isCreating = false }
            do {
                try await model.session.createVault(password: password, enableBiometrics: biometrics)
            } catch {
                var message = ErrorText.message(for: error)
                if error is BiometricError || error as? VaultSession.SessionError == .locked {
                    // Only the step after saving throws these: the vault exists, unlocked or already locked again.
                    message = "Your vault was created, but \(Biometry.name) could not be turned on: \(message) You can try again in Settings."
                }
                if case .noVault = model.session.state {
                    errorMessage = message
                } else {
                    // There is a vault now, so this screen is gone: report at the root.
                    model.errorMessage = message
                }
            }
        }
    }
}

struct JoinVaultView: View {
    let model: AppModel
    #if os(macOS)
    let onBack: () -> Void
    #endif

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            VKPageHeader(title: "Join a Vault", onBack: onBack) {}
            form
                .scrollContentBackground(.hidden)
                .frame(maxWidth: VKLayout.settingsWidth)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .vkBelowHeader()
        }
        #else
        form
        #endif
    }

    private var form: some View {
        Form {
            Section {
                Text("On a device that already has your vault, open VaultKeep and go to Devices & Sync (Devices on iPhone and iPad), turn on sync and choose Pair a new device. Scan or enter the code it shows. Afterwards this device opens with the same master password, and sync is on here too.")
                    .foregroundStyle(.secondary)
                if !model.sync.keepsPairings { UnkeptPairingsNote() }
            } header: {
                HStack(spacing: VKSpace.xs) {
                    Text("Device sync").accessibilityAddTraits(.isHeader)
                    ExperimentalPill()
                }
            }
            PairingContent(model: model, mode: .join)
        }
        .formStyle(.grouped)
        .navigationTitle("Join a vault")
        .onDisappear { model.sync.cancelPairing() }
    }
}

struct UnlockView: View {
    let model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var password = ""
    @State private var isUnlocking = false
    /// One automatic biometric prompt per return to the foreground; the prompt itself deactivates the scene on
    /// iOS, so prompting on every `.active` would loop after a cancel.
    @State private var didAutoPrompt = false
    #if os(macOS)
    /// The Mac offers Touch ID automatically only on the first lock screen of each launch.
    @MainActor private static var didAutoPromptThisLaunch = false
    #endif
    @State private var errorMessage: String?
    @State private var showsBackups = false
    @FocusState private var passwordFocused: Bool

    var body: some View {
        VStack(spacing: VKSpace.xl) {
            VaultShieldEmblem(symbol: "lock.fill", size: 72)

            VStack(spacing: VKSpace.xxs) {
                Text("VaultKeep is locked")
                    .font(.title2.weight(.semibold))
                // In place of the hint, so that the field stays where it is.
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(VKTextColor.danger)
                } else {
                    Text("Enter your master password to unlock your vault.")
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: VKSpace.xs) {
                SecureField("Master password", text: $password)
                    .textContentType(.password)
                    #if os(iOS)
                    .textFieldStyle(.roundedBorder)
                    #endif
                    .focused($passwordFocused)
                    .onSubmit(unlockWithPassword)
                    .disabled(isUnlocking)
                    .vkField("Master password") {
                        if isUnlocking {
                            ProgressView()
                                .controlSize(.small)
                                .frame(width: VKLayout.iconButton, height: VKLayout.iconButton)
                                .accessibilityLabel("Unlocking")
                        } else {
                            VKIconButton(title: "Unlock", systemImage: "arrow.right",
                                         tint: password.isEmpty ? .secondary : .primary, shortcut: .defaultAction,
                                         action: unlockWithPassword)
                                .disabled(password.isEmpty)
                        }
                    }

                if model.session.isBiometricUnlockEnabled {
                    Button("Unlock with \(Biometry.name)", systemImage: Biometry.symbol, action: unlockWithBiometrics)
                        .buttonStyle(.vk(isPrimary: false, fillsWidth: true))
                        .disabled(isUnlocking)
                }

                if model.session.offersBackup {
                    Button("Open a Backup…") { showsBackups = true }
                        #if os(macOS)
                        .buttonStyle(.link)
                        #endif
                        .disabled(isUnlocking)
                        .padding(.top, VKSpace.xs)
                }
            }
        }
        .frame(maxWidth: VKLayout.signInWidth)
        .padding(VKSpace.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        .focusedOnAppear($passwordFocused)
        #endif
        .onAppear {
            #if os(macOS)
            // On the Mac the lock screen appears right after Lock, idle auto-lock or screen lock, often while
            // another app is in front: prompt only the first time per launch, and only if VaultKeep is active.
            guard !Self.didAutoPromptThisLaunch else {
                passwordFocused = true
                return
            }
            Self.didAutoPromptThisLaunch = true
            if NSApplication.shared.isActive { autoPrompt() } else { passwordFocused = true }
            #else
            if scenePhase == .active { autoPrompt() }
            #endif
        }
        #if os(iOS)
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: autoPrompt()
            case .background: didAutoPrompt = false
            default: break
            }
        }
        #endif
        // The field loses the keyboard while it is disabled.
        .onChange(of: isUnlocking) { if !isUnlocking { passwordFocused = true } }
        .onChange(of: password) { errorMessage = nil }
        .sheet(isPresented: $showsBackups) {
            BackupRecoverySheet(model: model)
                .privacyCover()
        }
    }

    private func autoPrompt() {
        guard !didAutoPrompt else { return }
        didAutoPrompt = true
        if model.session.isBiometricUnlockEnabled {
            unlockWithBiometrics()
        } else {
            passwordFocused = true
        }
    }

    private func unlockWithPassword() {
        guard !password.isEmpty, !isUnlocking else { return }
        isUnlocking = true
        errorMessage = nil
        let entered = password
        Task {
            defer { isUnlocking = false }
            do {
                try await model.session.unlock(password: entered)
                password = ""
            } catch VaultSession.SessionError.locked {
                // Locked meanwhile: this screen already says so. Do not keep the password in the field.
                password = ""
            } catch {
                report(error)
            }
        }
    }

    private func report(_ error: any Error) {
        let message = ErrorText.message(for: error)
        errorMessage = message
        announce(message)
    }

    private func unlockWithBiometrics() {
        guard !isUnlocking else { return }
        isUnlocking = true
        errorMessage = nil
        Task {
            defer { isUnlocking = false }
            do {
                try await model.session.unlockWithBiometrics(reason: "Unlock your passwords")
            } catch BiometricError.cancelled, BiometricError.userFallback, VaultSession.SessionError.locked {
                // Back to the password field.
            } catch {
                report(error)
            }
        }
    }
}
