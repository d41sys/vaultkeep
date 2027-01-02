import SwiftUI
import VaultCore
import VaultPlatform
#if os(macOS)
import VaultBrowser
#endif

public struct SettingsView: View {
    let model: AppModel
    @State private var errorMessage: String?
    @State private var changesPassword = false
    #if os(macOS)
    private enum SettingsTab: String {
        static let key = "VaultKeepSettingsTab"

        case general
        case appearance
        case backups
        case browser
        case commandLine
        case shortcuts
    }

    @State private var selectedTab: SettingsTab
    @State private var pendingRevoke: BrowserClient?
    @State private var loginItem = LoginItem()
    #endif

    private let biometryAvailable = BiometricKeyStore.isBiometryAvailable

    public init(model: AppModel) {
        self.model = model
        #if os(macOS)
        let last = model.defaults.string(forKey: SettingsTab.key).flatMap(SettingsTab.init)
        _selectedTab = State(initialValue: last ?? .general)
        #endif
    }

    public var body: some View {
        #if os(macOS)
        TabView(selection: $selectedTab) {
            Tab("General", systemImage: "gearshape", value: SettingsTab.general) {
                Form {
                    security
                    // One section: the tab is nearly as tall as a small screen.
                    Section {
                        LoginItemRows(item: loginItem, errorMessage: $errorMessage)
                        ShortcutActionsToggle(actions: model.shortcutActions)
                    }
                    QuickSearchKeysSection(panel: model.quickSearch, recent: model.recentItems)
                    autoFill
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
                .frame(width: VKLayout.settingsWidth)
                .fixedSize(horizontal: false, vertical: true)
            }

            Tab("Appearance", systemImage: "paintpalette", value: SettingsTab.appearance) {
                Form {
                    appearance
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
                .frame(width: VKLayout.settingsWidth)
                .fixedSize(horizontal: false, vertical: true)
            }

            Tab("Backups", systemImage: "clock.arrow.circlepath", value: SettingsTab.backups) {
                BackupsForm(model: model)
            }

            Tab("Browser", systemImage: "puzzlepiece.extension", value: SettingsTab.browser) {
                Form {
                    browser
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
                .frame(width: VKLayout.settingsWidth)
                .fixedSize(horizontal: false, vertical: true)
            }

            Tab("Command Line", systemImage: "terminal", value: SettingsTab.commandLine) {
                Form {
                    CommandLineSettings(model: model)
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
                .frame(width: VKLayout.settingsWidth)
                .fixedSize(horizontal: false, vertical: true)
            }

            Tab("Shortcuts", systemImage: "keyboard", value: SettingsTab.shortcuts) {
                Form {
                    shortcuts
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
                .frame(width: VKLayout.settingsWidth)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: selectedTab) { model.defaults.set(selectedTab.rawValue, forKey: SettingsTab.key) }
        .sheet(isPresented: $changesPassword) { passwordSheet }
        .errorAlert($errorMessage)
        #else
        Form {
            security
            appearance
            autoFill
            Section {
                NavigationLink {
                    BackupsForm(model: model)
                } label: {
                    Label("Backups", systemImage: "clock.arrow.circlepath")
                }
                NavigationLink {
                    RecentlyDeletedView(model: model)
                } label: {
                    Label("Recently Deleted", systemImage: "trash")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .sheet(isPresented: $changesPassword) { passwordSheet }
        .errorAlert($errorMessage)
        #endif
    }

    private var isUnlocked: Bool { model.session.vault != nil }

    #if os(macOS)
    private static let alwaysLocks = "VaultKeep always locks when the Mac locks or sleeps."
    /// See `CaptureShield` for what was measured.
    private static let captureNote = if #available(macOS 26, *) {
        "You still see it. Turn this off to take a picture of VaultKeep."
    } else {
        "You still see it. On this version of macOS, an app that shares your screen can sometimes show it anyway."
    }
    #else
    private static let alwaysLocks = "VaultKeep always locks when the device locks or VaultKeep leaves the screen."
    #endif

    private var passwordSheet: some View {
        ChangeMasterPasswordView(model: model)
            .privacyCover()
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
                    .disabled(!isUnlocked)
            } else {
                BiometryUnavailableNote()
            }
            LabeledContent("Master password") {
                Button("Change…") { changesPassword = true }
                    .accessibilityLabel("Change the master password")
                    .disabled(!isUnlocked)
            }
            AutoLockPicker(model: model)
            #if os(macOS)
            Toggle(isOn: Binding(get: { model.hidesFromCaptures }, set: { model.hidesFromCaptures = $0 })) {
                Text("Hide VaultKeep in screenshots and shared screens")
                Text(Self.captureNote)
            }
            #endif
            LabeledContent("Vault state") {
                Button("Lock Vault", action: model.lockVault)
                    .disabled(!isUnlocked)
            }
        } header: {
            Text("Security")
        } footer: {
            Text(isUnlocked || !(biometryAvailable || model.session.isBiometricUnlockEnabled)
                 ? Self.alwaysLocks
                 : "Unlock VaultKeep to change \(Biometry.name) unlock.")
                .vkFooter()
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
                // The circles, not the room around them, end where the other values do.
                .padding(.trailing, -VKSpace.xxs)
            }
            LabeledContent("Selected") {
                Text(model.theme.accent.name)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Accent Color")
        } footer: {
            Text("System follows the accent color chosen in System Settings. Light and Dark appearance automatically follow macOS.")
                .vkFooter()
        }
    }

    @ViewBuilder
    private var autoFill: some View {
        Section {
            if model.session.publishesAutoFillIdentities {
                #if os(iOS)
                Text("To fill passwords in apps and Safari, open Settings › General › AutoFill & Passwords and turn on VaultKeep.")
                #else
                Text("To fill passwords in apps and Safari, open System Settings › General › AutoFill & Passwords and turn on VaultKeep.")
                #endif
            } else {
                Text("Filling passwords in apps and Safari needs a signed build of VaultKeep. This build cannot do it.")
            }
            if let error = model.session.autoFillError {
                Label("AutoFill suggestions could not be updated: \(ErrorText.message(for: error))",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(VKTextColor.warning)
            }
        } header: {
            HStack(spacing: VKSpace.xs) {
                Text("AutoFill")
                    .accessibilityAddTraits(.isHeader)
                ExperimentalPill()
            }
        }
    }

    #if os(macOS)
    @ViewBuilder
    private var browser: some View {
        Section {
            if let serverError = model.browser.serverError {
                Label("Browser connection problem: \(serverError)", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(VKTextColor.danger)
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
            Text("Connected Browsers")
        }
        .confirmationDialog("Disconnect “\(pendingRevoke?.name ?? "")”?",
                            isPresented: Binding(get: { pendingRevoke != nil }, set: { if !$0 { pendingRevoke = nil } }),
                            presenting: pendingRevoke) { client in
            Button("Revoke", role: .destructive) { model.browser.revoke(client.id) }
        } message: { _ in
            Text("The extension can no longer read logins until you approve it again.")
        }

        ChromeConnectionSection(register: model.browser.installNativeHost, errorMessage: $errorMessage)
    }

    @ViewBuilder
    private var shortcuts: some View {
        Section {
            shortcutRow("Move through the list", .init(.upArrow, modifiers: []), .init(.downArrow, modifiers: []))
            shortcutRow("Copy the password, card number or text", .init(.return, modifiers: []))
            shortcutRow("Copy the username or name on card", .init(.return, modifiers: .command))
            shortcutRow("Show all actions", .init("k", modifiers: .command))
            ForEach(ItemKind.allCases, id: \.self) { shortcutRow("New \($0.title)", $0.newShortcut) }
            shortcutRow("Find Items", .init("f", modifiers: .command))
            shortcutRow("Paste & Parse", .init("p", modifiers: [.shift, .command]))
            shortcutRow("Lock Vault", .init("l", modifiers: [.control, .command]))
            shortcutRow("Settings", .init(",", modifiers: .command))
        } header: {
            Text("Keyboard Shortcuts")
        } footer: {
            Text("The Item menu in the menu bar lists every action for the selected item.")
                .vkFooter()
        }
    }

    private func shortcutRow(_ action: String, _ shortcuts: KeyboardShortcut...) -> some View {
        LabeledContent(action) {
            HStack(spacing: VKLayout.keyCapGap) {
                ForEach(shortcuts, id: \.self) { KeyCaps(shortcut: $0) }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(action)
        .accessibilityValue(shortcuts.flatMap(\.keyNames).joined(separator: " "))
    }

    #endif
}
