import SwiftUI
import VaultCore
import VaultPlatform
#if os(macOS)
import VaultBrowser
#endif

public struct SettingsView: View {
    let model: AppModel
    @Environment(\.vkAccent) private var accent
    @State private var errorMessage: String?
    @State private var showingTravelMode = false
    @State private var showingDuressSheet = false
    #if os(macOS)
    private enum SettingsTab: String, Hashable {
        case general
        case appearance
        case browser
        case shortcuts
    }

    @AppStorage("VaultKeepSettingsTab") private var selectedTab = SettingsTab.general.rawValue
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
        #if os(macOS)
        TabView(selection: $selectedTab) {
            Tab("General", systemImage: "gearshape", value: SettingsTab.general.rawValue) {
                Form {
                    security
                    autoFill
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
                .frame(width: VKLayout.settingsWidth)
                .fixedSize(horizontal: false, vertical: true)
            }

            Tab("Appearance", systemImage: "paintpalette", value: SettingsTab.appearance.rawValue) {
                Form {
                    appearance
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
                .frame(width: VKLayout.settingsWidth)
                .fixedSize(horizontal: false, vertical: true)
            }

            Tab("Browser", systemImage: "puzzlepiece.extension", value: SettingsTab.browser.rawValue) {
                Form {
                    browser
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
                .frame(width: VKLayout.settingsWidth)
                .fixedSize(horizontal: false, vertical: true)
            }

            Tab("Shortcuts", systemImage: "keyboard", value: SettingsTab.shortcuts.rawValue) {
                Form {
                    shortcuts
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
                .frame(width: VKLayout.settingsWidth)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .errorAlert($errorMessage)
        .sheet(isPresented: $showingTravelMode) {
            TravelModeSheet(model: model)
                .privacyCover()
        }
        .sheet(isPresented: $showingDuressSheet) {
            DuressPasscodeSheet(model: model)
                .privacyCover()
        }
        .onChange(of: isUnlocked) { _, unlocked in
            if !unlocked {
                showingTravelMode = false
                showingDuressSheet = false
            }
        }
        #else
        Form {
            security
            appearance
            autoFill
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .errorAlert($errorMessage)
        .sheet(isPresented: $showingTravelMode) {
            TravelModeSheet(model: model)
                .privacyCover()
        }
        .sheet(isPresented: $showingDuressSheet) {
            DuressPasscodeSheet(model: model)
                .privacyCover()
        }
        .onChange(of: isUnlocked) { _, unlocked in
            if !unlocked {
                showingTravelMode = false
                showingDuressSheet = false
            }
        }
        #endif
    }

    private var isUnlocked: Bool { model.session.vault != nil }

    private var travelModeEnabled: Bool {
        _ = model.session.revision
        return model.session.travelMode.isEnabled
    }

    private var duressStatusText: String {
        _ = model.session.revision
        guard model.session.isDuressSupported else { return "Unavailable" }
        return model.session.isDuressConfigured ? "Configured" : "Not configured"
    }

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
                    .controlSize(.mini)
                    .disabled(!isUnlocked)
            } else {
                BiometryUnavailableNote()
            }
            Picker("Lock vault automatically", selection: Binding(
                get: { model.autoLockInterval.map { Int($0.components.seconds) } ?? 0 },
                set: { model.autoLockInterval = $0 > 0 ? .seconds($0) : nil })) {
                ForEach(Self.autoLockChoices, id: \.seconds) { choice in
                    Text(choice.label).tag(choice.seconds)
                }
            }
            LabeledContent("Travel Mode") {
                HStack(spacing: VKSpace.xs) {
                    Text(travelModeEnabled ? "On" : "Off")
                        .foregroundStyle(travelModeEnabled ? accent.accentTextColor : Color.secondary)
                    Button("Manage…") { showingTravelMode = true }
                        .disabled(!isUnlocked)
                }
            }
            LabeledContent("Duress Passcode") {
                HStack(spacing: VKSpace.xs) {
                    Text(duressStatusText)
                        .foregroundStyle(.secondary)
                    Button("Configure…") { showingDuressSheet = true }
                        .disabled(!isUnlocked || !model.session.isDuressSupported)
                }
            }
            LabeledContent("Vault state") {
                Button("Lock Vault") { model.session.lock() }
                    .disabled(!isUnlocked)
            }
        } header: {
            Label("Security", systemImage: "lock.shield")
        } footer: {
            Text(isUnlocked || !(biometryAvailable || model.session.isBiometricUnlockEnabled)
                 ? "VaultKeep always locks when the device locks, sleeps or (on iPhone and iPad) leaves the screen."
                 : "Unlock VaultKeep to change \(Biometry.name) unlock.")
        }
    }

    @ViewBuilder
    private var appearance: some View {
        Section {
            LabeledContent("Accent color") {
                HStack(spacing: VKSpace.xs) {
                    ForEach(VKAccent.all) { accent in
                        let isSelected = model.theme.accentID == accent.id
                        Button {
                            model.theme.accentID = accent.id
                        } label: {
                            ZStack {
                                if accent.id == VKAccent.system.id {
                                    Circle()
                                        .fill(
                                            AngularGradient(
                                                colors: [.blue, .purple, .pink, .orange, .green, .blue],
                                                center: .center
                                            )
                                        )
                                } else {
                                    Circle()
                                        .fill(accent.swatchColor)
                                }
                                if isSelected {
                                    Circle()
                                        .strokeBorder(Color.primary, lineWidth: 2)
                                        .padding(-3)
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(accent.onAccentColor)
                                }
                            }
                            .frame(width: 20, height: 20)
                            .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(accent.name)
                        .accessibilityLabel("\(accent.name) accent color")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }
            LabeledContent("Selected") {
                Text(model.theme.accent.name)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Label("Accent Color", systemImage: "paintpalette")
        } footer: {
            Text("System follows the accent color chosen in System Settings. Light and Dark appearance automatically follow macOS.")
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
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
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

    @ViewBuilder
    private var shortcuts: some View {
        Section {
            shortcutRow("New Login", keys: "⌘N")
            shortcutRow("Find Logins", keys: "⌘F")
            shortcutRow("Edit Selected Login", keys: "⌘E")
            shortcutRow("Paste & Parse", keys: "⇧⌘P")
            shortcutRow("Lock Vault", keys: "⌃⌘L")
            shortcutRow("Show or Hide Sidebar", keys: "⌃⌘S")
            shortcutRow("Settings", keys: "⌘,")
        } header: {
            Label("Keyboard Shortcuts", systemImage: "keyboard")
        } footer: {
            Text("Every action is also available from the Vault, File, and View menus in the menu bar.")
        }
    }

    private func shortcutRow(_ action: String, keys: String) -> some View {
        LabeledContent(action) {
            Text(keys)
                .font(.callout.monospaced().weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, VKSpace.xs)
                .padding(.vertical, 2)
                .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.xs))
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
