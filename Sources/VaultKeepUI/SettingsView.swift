import SwiftUI
import VaultCore
import VaultPlatform
#if os(macOS)
import VaultBrowser
#endif

public struct SettingsView: View {
    let model: AppModel
    @State private var errorMessage: String?
    #if os(macOS)
    @State private var extensionIDs = ""
    @State private var installedManifests: [URL] = []
    @State private var pendingRevoke: BrowserClient?
    #endif

    private static let autoLockChoices: [(label: String, seconds: Int)] = [
        ("After 1 minute", 60), ("After 5 minutes", 300), ("After 15 minutes", 900),
        ("After 30 minutes", 1800), ("After 1 hour", 3600), ("Only when the device locks", 0),
    ]

    private let biometryAvailable = BiometricKeyStore.isBiometryAvailable

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        Form {
            security
            autoFill
            #if os(macOS)
            browser
            #endif
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .errorAlert($errorMessage)
    }

    private var isUnlocked: Bool { model.session.vault != nil }

    @ViewBuilder
    private var security: some View {
        Section {
            if biometryAvailable || model.session.isBiometricUnlockEnabled {
                Toggle("Unlock with \(Biometry.name)", isOn: Binding(
                    get: { model.session.isBiometricUnlockEnabled },
                    set: { enabled in
                        reportingErrors(to: $errorMessage) {
                            if enabled { try model.session.enableBiometrics() } else { try model.session.disableBiometrics() }
                        }
                    }))
                    .disabled(!isUnlocked)
            } else {
                BiometryUnavailableNote()
            }
            Picker("Lock automatically", selection: Binding(
                get: { model.autoLockInterval.map { Int($0.components.seconds) } ?? 0 },
                set: { model.autoLockInterval = $0 > 0 ? .seconds($0) : nil })) {
                ForEach(Self.autoLockChoices, id: \.seconds) { choice in
                    Text(choice.label).tag(choice.seconds)
                }
            }
            Button("Lock now") { model.session.lock() }
                .disabled(!isUnlocked)
        } header: {
            Label("Security", systemImage: "lock.shield")
        } footer: {
            Text(isUnlocked || !(biometryAvailable || model.session.isBiometricUnlockEnabled)
                 ? "VaultKeep always locks when the device locks, sleeps or (on iPhone and iPad) leaves the screen."
                 : "Unlock VaultKeep to change \(Biometry.name) unlock.")
        }
    }

    @ViewBuilder
    private var autoFill: some View {
        Section {
            #if os(iOS)
            Text("To fill passwords in apps and Safari, open Settings › General › AutoFill & Passwords and turn on VaultKeep.")
            #else
            Text("To fill passwords in apps and Safari, open System Settings › General › AutoFill & Passwords and turn on VaultKeep.")
            #endif
            if let error = model.session.autoFillError {
                Label("AutoFill suggestions could not be updated: \(ErrorText.message(for: error))",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        } header: {
            Label("AutoFill", systemImage: "rectangle.and.pencil.and.ellipsis")
        }
    }

    #if os(macOS)
    @ViewBuilder
    private var browser: some View {
        Section {
            if let serverError = model.browser.serverError {
                Label("Browser connection problem: \(serverError)", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }
            if model.browser.clients.isEmpty {
                Text("No browser extensions are connected.")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.browser.clients) { client in
                HStack {
                    VStack(alignment: .leading) {
                        Text(client.name)
                        Text("Connected \(client.associatedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Revoke", role: .destructive) { pendingRevoke = client }
                }
            }
        } header: {
            Label("Connected Browsers", systemImage: "puzzlepiece.extension")
        }
        .confirmationDialog("Disconnect “\(pendingRevoke?.name ?? "")”?",
                            isPresented: Binding(get: { pendingRevoke != nil }, set: { if !$0 { pendingRevoke = nil } }),
                            presenting: pendingRevoke) { client in
            Button("Revoke", role: .destructive) { model.browser.revoke(client.id) }
        } message: { _ in
            Text("The extension can no longer read logins until you approve it again.")
        }

        Section {
            TextField("Extension ID", text: $extensionIDs, prompt: Text("abcdefghijklmnopabcdefghijklmnop"))
                .font(.body.monospaced())
                .autocorrectionDisabled()
            Button("Install Chrome integration", action: installNativeHost)
                .disabled(parsedExtensionIDs.isEmpty)
            if !installedManifests.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Installed for:", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    ForEach(installedManifests, id: \.self) { url in
                        Text(url.path(percentEncoded: false))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
        } header: {
            Label("Browser Integration", systemImage: "arrow.down.app")
        } footer: {
            Text("Find the VaultKeep extension's ID on chrome://extensions (turn on Developer mode). Separate several IDs with spaces or commas. Restart the browser afterwards.")
        }
    }

    private var parsedExtensionIDs: [String] {
        extensionIDs.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }

    private func installNativeHost() {
        reportingErrors(to: $errorMessage) {
            installedManifests = []
            installedManifests = try model.browser.installNativeHost(extensionIDs: parsedExtensionIDs)
        }
    }
    #endif
}
