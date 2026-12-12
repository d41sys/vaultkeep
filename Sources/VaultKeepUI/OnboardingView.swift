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
            VStack(spacing: 24) {
                Spacer()
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 72))
                    .foregroundStyle(.tint)
                VStack(spacing: 8) {
                    Text("Welcome to VaultKeep")
                        .font(.largeTitle.bold())
                    Text("Your passwords stay on your devices and sync directly between them. No account, no server.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                VStack(spacing: 12) {
                    NavigationLink(value: Route.create) {
                        Text("Create a new vault").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    NavigationLink(value: Route.join) {
                        Text("Join from another device").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .controlSize(.large)
            }
            .frame(maxWidth: 420)
            .padding(32)
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .create: CreateVaultView(model: model)
                case .join: JoinVaultView(model: model)
                }
            }
        }
    }
}

struct CreateVaultView: View {
    let model: AppModel
    @State private var password = ""
    @State private var confirmation = ""
    @State private var enableBiometrics = BiometricKeyStore.isBiometryAvailable
    @State private var isCreating = false
    @State private var errorMessage: String?

    private static let minimumLength = 8
    private let biometryAvailable = BiometricKeyStore.isBiometryAvailable

    private var isValid: Bool {
        password.count >= Self.minimumLength && password == confirmation
    }

    var body: some View {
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
                if !password.isEmpty, password.count < Self.minimumLength {
                    Text("Use at least \(Self.minimumLength) characters. A few unrelated words make a strong, memorable password.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
                let message = ErrorText.message(for: error)
                if model.session.vault != nil {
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
        VStack(spacing: 20) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 64))
                .foregroundStyle(.tint)
            Text("VaultKeep is locked")
                .font(.title2.bold())
            SecureField("Master password", text: $password)
                .textContentType(.password)
                .textFieldStyle(.roundedBorder)
                .focused($passwordFocused)
                .onSubmit(unlockWithPassword)
                .disabled(isUnlocking)
            Button(action: unlockWithPassword) {
                HStack {
                    if isUnlocking { ProgressView().controlSize(.small) }
                    Text("Unlock")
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
                }
                .disabled(isUnlocking)
            }
        }
        .frame(maxWidth: 360)
        .padding(32)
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
            } catch BiometricError.cancelled, BiometricError.userFallback {
                passwordFocused = true
            } catch {
                errorMessage = ErrorText.message(for: error)
                passwordFocused = true
            }
        }
    }
}
