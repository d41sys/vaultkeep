#if os(macOS)
import AppKit
#endif
import SwiftUI
import VaultCore
import VaultPlatform

struct OnboardingView: View {
    let model: AppModel

    private enum Route: Hashable { case create, join }

    var body: some View {
        NavigationStack {
            ZStack {
                #if os(macOS)
                Color(nsColor: .windowBackgroundColor).ignoresSafeArea()
                #endif
                VStack(spacing: VKSpace.xl) {
                    VaultShieldEmblem(symbol: "lock.shield.fill", size: 64)

                    VStack(spacing: VKSpace.xs) {
                        Text("Welcome to VaultKeep")
                            .font(.title.bold())
                        Text("Your passwords stay on your devices and sync directly between them. No account, no server.")
                            .font(.body)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: VKSpace.md) {
                        featurePill("On-device", icon: "lock.fill")
                        featurePill("Peer-to-peer", icon: "laptopcomputer.and.iphone")
                        featurePill("Zero cloud", icon: "checkmark.shield.fill")
                    }

                    VStack(spacing: VKSpace.sm) {
                        NavigationLink(value: Route.create) {
                            Text("Create a new vault")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)

                        NavigationLink(value: Route.join) {
                            Text("Join from another device")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    }
                    .padding(.top, VKSpace.xxs)
                }
                .padding(VKSpace.xl)
                .vkCard(padding: 0, cornerRadius: VKRadius.lg, elevated: true)
                .frame(maxWidth: VKLayout.onboardingCardWidth)
                .padding(VKSpace.xxl)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .create: CreateVaultView(model: model)
                case .join: JoinVaultView(model: model)
                }
            }
        }
    }

    private func featurePill(_ title: String, icon: String) -> some View {
        HStack(spacing: VKSpace.xxs) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tint)
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, VKSpace.xs)
        .padding(.vertical, VKSpace.xxs)
        .background(VKSurface.subtle, in: Capsule())
    }
}

struct CreateVaultView: View {
    let model: AppModel
    @State private var password = ""
    @State private var confirmation = ""
    @State private var enableBiometrics = BiometricKeyStore.isBiometryAvailable
    @State private var isCreating = false
    @State private var errorMessage: String?

    private let biometryAvailable = BiometricKeyStore.isBiometryAvailable

    private var validationError: MasterPasswordPolicy.ValidationError? {
        MasterPasswordPolicy.validate(password: password, confirmation: confirmation)
    }

    private var isValid: Bool {
        validationError == nil
    }

    var body: some View {
        Group {
            #if os(macOS)
            macBody
            #else
            iosBody
            #endif
        }
        .navigationTitle("New vault")
        .errorAlert($errorMessage)
        .onDisappear {
            password = ""
            confirmation = ""
        }
    }

    #if os(macOS)
    private var macBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: VKSpace.lg) {
                HStack(spacing: VKSpace.md) {
                    VaultShieldEmblem(symbol: "key.fill", size: 46)
                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Text("Create a new vault")
                            .font(.title2.bold())
                        Text("Choose a strong master password to protect your logins.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: VKSpace.md) {
                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Text("Master password")
                            .font(.subheadline.weight(.medium))
                        SecureField("Master password", text: $password)
                            .textFieldStyle(.roundedBorder)
                            .textContentType(.newPassword)
                    }

                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Text("Confirm master password")
                            .font(.subheadline.weight(.medium))
                        SecureField("Confirm master password", text: $confirmation)
                            .textFieldStyle(.roundedBorder)
                            .textContentType(.newPassword)
                            .onSubmit(create)
                    }

                    if !password.isEmpty {
                        StrengthMeter(password: password)
                            .padding(.top, VKSpace.xxs)
                    }

                    if !password.isEmpty, validationError == .tooShort {
                        Text("Use at least \(MasterPasswordPolicy.minimumLength) characters. A few unrelated words make a strong, memorable password.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if !password.isEmpty, validationError == .whitespaceOnly {
                        Label("Password cannot be only spaces.", systemImage: "exclamationmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    } else if !confirmation.isEmpty, password != confirmation {
                        Label("The passwords do not match.", systemImage: "exclamationmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .vkCard()

                Text("This is the only password you need to remember. It never leaves this device and cannot be recovered: if you forget it, the vault cannot be opened.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if biometryAvailable {
                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Toggle("Unlock with \(Biometry.name)", isOn: $enableBiometrics)
                        Text("You can change this later in Settings.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .vkCard()
                } else if Biometry.unavailableInThisBuild != nil {
                    BiometryUnavailableNote()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .vkCard()
                }

                Button(action: create) {
                    HStack(spacing: VKSpace.xs) {
                        if isCreating {
                            ProgressView().controlSize(.small)
                            Text("Creating vault…")
                        } else {
                            Text("Create vault")
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!isValid || isCreating)
            }
            .padding(VKSpace.xl)
            .frame(maxWidth: VKLayout.createVaultCardWidth)
            .frame(maxWidth: .infinity)
        }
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
                    StrengthMeter(password: password)
                }
                if !password.isEmpty, validationError == .tooShort {
                    Text("Use at least \(MasterPasswordPolicy.minimumLength) characters. A few unrelated words make a strong, memorable password.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !password.isEmpty, validationError == .whitespaceOnly {
                    Text("Password cannot be only spaces.")
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if !confirmation.isEmpty, password != confirmation {
                    Text("The passwords do not match.")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } header: {
                Text("Master password")
            } footer: {
                Text("This is the only password you need to remember. It never leaves this device and cannot be recovered: if you forget it, the vault cannot be opened.")
            }
            if biometryAvailable {
                Section {
                    Toggle("Unlock with \(Biometry.name)", isOn: $enableBiometrics)
                } footer: {
                    Text("You can change this later in Settings.")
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
    }

    private func create() {
        guard isValid, !isCreating else { return }
        isCreating = true
        let password = password, biometrics = enableBiometrics && biometryAvailable
        Task {
            defer { isCreating = false }
            do {
                try await model.session.createVault(password: password, enableBiometrics: biometrics)
                self.password = ""
                self.confirmation = ""
            } catch {
                let message = ErrorText.message(for: error)
                if model.session.vault != nil {
                    self.password = ""
                    self.confirmation = ""
                    // The vault exists and is open; this screen is gone, so report at the root.
                    model.errorMessage = "Your vault was created, but \(Biometry.name) could not be turned on: \(message) You can try again in Settings."
                } else {
                    errorMessage = message
                }
            }
        }
    }
}

struct JoinVaultView: View {
    let model: AppModel

    var body: some View {
        Form {
            Section {
                Text("On a device that already has your vault, open VaultKeep › Devices › Pair a new device. Scan or paste the code it shows. Afterwards this device opens with the same master password.")
                    .foregroundStyle(.secondary)
            }
            PairingContent(model: model, mode: .join)
        }
        .formStyle(.grouped)
        #if os(macOS)
        .frame(maxWidth: VKLayout.settingsWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #endif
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
    @FocusState private var passwordFocused: Bool

    var body: some View {
        ZStack {
            #if os(macOS)
            Color(nsColor: .windowBackgroundColor).ignoresSafeArea()
            #endif
            VStack(spacing: VKSpace.lg) {
                VaultShieldEmblem(symbol: "lock.fill", size: 60)

                VStack(spacing: VKSpace.xs) {
                    Text("VaultKeep is locked")
                        .font(.title2.bold())
                    Text("Enter your master password to unlock your vault.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                VStack(spacing: VKSpace.sm) {
                    SecureField("Master password", text: $password)
                        .textContentType(.password)
                        .textFieldStyle(.roundedBorder)
                        .focused($passwordFocused)
                        .onSubmit(unlockWithPassword)
                        .disabled(isUnlocking)

                    Button(action: unlockWithPassword) {
                        HStack(spacing: VKSpace.xs) {
                            if isUnlocking { ProgressView().controlSize(.small) }
                            Text(isUnlocking ? "Unlocking…" : "Unlock")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(password.isEmpty || isUnlocking)

                    if model.session.isBiometricUnlockEnabled {
                        Button {
                            unlockWithBiometrics()
                        } label: {
                            Label("Unlock with \(Biometry.name)", systemImage: Biometry.symbol)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .disabled(isUnlocking)
                    }
                }
            }
            .padding(VKSpace.xl)
            .vkCard(padding: 0, cornerRadius: VKRadius.lg, elevated: true)
            .frame(maxWidth: VKLayout.lockCardWidth)
            .padding(VKSpace.xxl)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        .onDisappear {
            password = ""
        }
        .errorAlert($errorMessage)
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
        let entered = password
        Task {
            defer { isUnlocking = false }
            do {
                try await model.session.unlock(password: entered)
                password = ""
            } catch {
                errorMessage = ErrorText.message(for: error)
                passwordFocused = true
            }
        }
    }

    private func unlockWithBiometrics() {
        guard !isUnlocking else { return }
        isUnlocking = true
        Task {
            defer { isUnlocking = false }
            do {
                try await model.session.unlockWithBiometrics(reason: "Unlock your passwords")
                password = ""
            } catch BiometricError.cancelled, BiometricError.userFallback {
                passwordFocused = true
            } catch {
                errorMessage = ErrorText.message(for: error)
                passwordFocused = true
            }
        }
    }
}
