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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var password = ""
    @State private var isUnlocking = false
    @State private var cooldownRemainingSeconds = 0
    /// One automatic biometric prompt per return to the foreground; the prompt itself deactivates the scene on
    /// iOS, so prompting on every `.active` would loop after a cancel.
    @State private var didAutoPrompt = false
    #if os(macOS)
    /// The Mac offers Touch ID automatically only on the first lock screen of each launch.
    @MainActor private static var didAutoPromptThisLaunch = false
    #endif
    @State private var errorMessage: String?
    @FocusState private var passwordFocused: Bool

    private var isCoolingDown: Bool { cooldownRemainingSeconds > 0 }

    var body: some View {
        ZStack {
            #if os(macOS)
            Color(nsColor: .windowBackgroundColor).ignoresSafeArea()
            #endif
            VStack(spacing: VKSpace.lg) {
                VaultShieldEmblem(symbol: "lock.fill", size: 60)

                VStack(spacing: VKSpace.xxs) {
                    Text("VaultKeep is locked")
                        .font(.title2.bold())
                    Text("Enter your master password to unlock your vault.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if model.wipeThreshold != .off,
                   model.failedUnlockAttempts > 0,
                   let remaining = model.remainingAttemptsBeforeWipe {
                    HStack(alignment: .top, spacing: VKSpace.xs) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.primary)
                        VStack(alignment: .leading, spacing: VKSpace.xxs) {
                            Text(remaining == 1
                                 ? "1 attempt remaining before local vault erase"
                                 : "\(remaining) attempts remaining before local vault erase")
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.primary)
                                .contentTransition(.numericText(countsDown: true))
                                .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: remaining)
                            Text("After \(model.wipeThreshold.rawValue) failed passwords, the local vault copy on this device will be erased.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(VKSpace.sm)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.row))
                    .overlay {
                        RoundedRectangle(cornerRadius: VKRadius.row)
                            .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
                    }
                }

                VStack(spacing: VKSpace.sm) {
                    SecureField("Master password", text: $password)
                        .textContentType(.password)
                        .textFieldStyle(.roundedBorder)
                        .focused($passwordFocused)
                        .onSubmit(unlockWithPassword)
                        .disabled(isUnlocking || isCoolingDown)

                    if isCoolingDown {
                        HStack(spacing: VKSpace.xs) {
                            Image(systemName: "clock")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Text("Try again in \(formattedCooldown(cooldownRemainingSeconds))")
                                .font(.callout.monospacedDigit().weight(.medium))
                                .foregroundStyle(.secondary)
                                .contentTransition(.numericText(countsDown: true))
                                .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: cooldownRemainingSeconds)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, VKSpace.sm)
                        .padding(.vertical, VKSpace.xs)
                        .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                        .overlay {
                            RoundedRectangle(cornerRadius: VKRadius.sm)
                                .strokeBorder(VKSurface.hairline, lineWidth: 1)
                        }
                    }

                    Button(action: unlockWithPassword) {
                        HStack(spacing: VKSpace.xs) {
                            if isUnlocking { ProgressView().controlSize(.small) }
                            if isCoolingDown {
                                Text("Wait \(formattedCooldown(cooldownRemainingSeconds))")
                                    .monospacedDigit()
                                    .contentTransition(.numericText(countsDown: true))
                                    .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: cooldownRemainingSeconds)
                            } else {
                                Text(isUnlocking ? "Unlocking…" : "Unlock")
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(password.isEmpty || isUnlocking || isCoolingDown)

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
            .padding(VKSpace.xl + VKSpace.xxs)
            .vkCard(padding: 0, cornerRadius: VKRadius.lg, elevated: true)
            .frame(maxWidth: VKLayout.lockCardWidth)
            .padding(VKSpace.xxl)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: model.unlockLockedUntil) {
            while !Task.isCancelled {
                let remaining = Int(ceil(model.remainingUnlockCooldown(at: Date())))
                if remaining != cooldownRemainingSeconds {
                    cooldownRemainingSeconds = remaining
                }
                guard remaining > 0 else { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        .onAppear {
            model.refreshUnlockGuard()
            cooldownRemainingSeconds = Int(ceil(model.remainingUnlockCooldown(at: Date())))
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

    private func formattedCooldown(_ seconds: Int) -> String {
        if seconds >= 60 {
            let minutes = seconds / 60
            let remainder = seconds % 60
            return remainder == 0 ? "\(minutes)m" : "\(minutes)m \(remainder)s"
        }
        return "\(seconds)s"
    }

    private func unlockWithPassword() {
        guard !password.isEmpty, !isUnlocking, !isCoolingDown else { return }
        isUnlocking = true
        let entered = password
        Task {
            defer { isUnlocking = false }
            do {
                try await model.session.unlock(password: entered)
                password = ""
            } catch {
                if let vaultError = error as? VaultError, vaultError == .wrongPasswordOrCorrupted {
                    password = ""
                    let wiped = await model.recordFailedPasswordAttempt()
                    if wiped { return }
                    cooldownRemainingSeconds = Int(ceil(model.remainingUnlockCooldown(at: Date())))
                }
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
