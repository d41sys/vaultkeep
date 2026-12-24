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
                VStack(spacing: 24) {
                    VaultShieldEmblem(symbol: "lock.shield.fill", size: 64)

                    VStack(spacing: 8) {
                        Text("Welcome to VaultKeep")
                            .font(.title.bold())
                        Text("Your passwords stay on your devices and sync directly between them. No account, no server.")
                            .font(.body)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 16) {
                        featurePill("On-device", icon: "lock.fill")
                        featurePill("Peer-to-peer", icon: "laptopcomputer.and.iphone")
                        featurePill("Zero cloud", icon: "checkmark.shield.fill")
                    }

                    VStack(spacing: 10) {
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
                    .padding(.top, 4)
                }
                .padding(VKSpace.xl + VKSpace.xxs)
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
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tint)
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, VKSpace.sm - 2)
        .padding(.vertical, VKSpace.xxs + 1)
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

    private static let minimumLength = 8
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
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 14) {
                    VaultShieldEmblem(symbol: "key.fill", size: 46)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Create a new vault")
                            .font(.title2.bold())
                        Text("Choose a strong master password to protect your logins.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Master password")
                            .font(.subheadline.weight(.medium))
                        SecureField("Master password", text: $password)
                            .textFieldStyle(.roundedBorder)
                            .textContentType(.newPassword)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Confirm master password")
                            .font(.subheadline.weight(.medium))
                        SecureField("Confirm master password", text: $confirmation)
                            .textFieldStyle(.roundedBorder)
                            .textContentType(.newPassword)
                            .onSubmit(create)
                    }

                    if !password.isEmpty {
                        StrengthMeter(password: password)
                            .padding(.top, 2)
                    }

                    if !password.isEmpty, password.count < Self.minimumLength {
                        Text("Use at least \(Self.minimumLength) characters. A few unrelated words make a strong, memorable password.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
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
                    VStack(alignment: .leading, spacing: 6) {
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
                    HStack(spacing: 8) {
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
            .padding(28)
            .frame(maxWidth: 460)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("New vault")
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

    var body: some View {
        Form {
            Section {
                Text("On a device that already has your vault, open VaultKeep › Devices, turn on sync and choose Pair a new device. Scan or enter the code it shows. Afterwards this device opens with the same master password, and sync is on here too.")
                    .foregroundStyle(.secondary)
                if !model.sync.keepsPairings { UnkeptPairingsNote() }
            } header: {
                HStack(spacing: VKSpace.xs) {
                    Text("Device sync")
                    ExperimentalPill()
                }
            }
            PairingContent(model: model, mode: .join)
        }
        .formStyle(.grouped)
        #if os(macOS)
        .frame(maxWidth: 520)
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
    @State private var showsBackups = false
    @FocusState private var passwordFocused: Bool

    var body: some View {
        ZStack {
            #if os(macOS)
            Color(nsColor: .windowBackgroundColor).ignoresSafeArea()
            #endif
            VStack(spacing: 20) {
                VaultShieldEmblem(symbol: "lock.fill", size: 60)

                VStack(spacing: 6) {
                    Text("VaultKeep is locked")
                        .font(.title2.bold())
                    Text("Enter your master password to unlock your vault.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                VStack(spacing: 12) {
                    SecureField("Master password", text: $password)
                        .textContentType(.password)
                        .textFieldStyle(.roundedBorder)
                        .focused($passwordFocused)
                        .onSubmit(unlockWithPassword)
                        .disabled(isUnlocking)

                    Button(action: unlockWithPassword) {
                        HStack(spacing: 8) {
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

                    if model.session.offersBackup {
                        Button("Open a Backup…") { showsBackups = true }
                            #if os(macOS)
                            .buttonStyle(.link)
                            #endif
                            .disabled(isUnlocking)
                    }
                }
            }
            .padding(28)
            .vkCard(padding: 0, cornerRadius: VKRadius.lg, elevated: true)
            .frame(maxWidth: 400)
            .padding(32)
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
        .errorAlert($errorMessage)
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
            } catch BiometricError.cancelled, BiometricError.userFallback, VaultSession.SessionError.locked {
                passwordFocused = true
            } catch {
                errorMessage = ErrorText.message(for: error)
                passwordFocused = true
            }
        }
    }
}
