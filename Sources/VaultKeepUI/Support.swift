#if os(macOS)
import AppKit
#endif
import Foundation
import Security
import SwiftUI
import UniformTypeIdentifiers
import VaultCore
import VaultPlatform
import VaultSync
#if os(macOS)
import VaultBrowser
#endif

#if os(macOS)
// MARK: Files

/// The system's save panel, on the front window; nil if the user cancels. Cancelling the task takes it down.
@MainActor
func chooseFileToSave(named name: String, of type: UTType) async -> URL? {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = name
    panel.allowedContentTypes = [type]
    return await withTaskCancellationHandler {
        let response = if let window = NSApp.keyWindow {
            await panel.beginSheetModal(for: window)
        } else {
            await panel.begin()
        }
        return response == .OK ? panel.url : nil
    } onCancel: {
        Task { @MainActor in panel.cancel(nil) }
    }
}
#endif

// MARK: Errors

/// User-facing text for every error the app's APIs throw.
enum ErrorText {
    static func message(for error: any Error) -> String {
        #if os(macOS)
        if let error = error as? NativeHostManifest.Error {
            switch error {
            case .invalidExtensionID(let id):
                return "“\(id)” is not a Chrome extension ID. IDs are 32 letters from a to p, shown on chrome://extensions."
            case .relativeHostPath(let path):
                return "The browser helper path is not absolute: \(path)"
            case .temporaryLocation:
                return "VaultKeep is running from a temporary or read-only location, so Chrome would lose it. Move VaultKeep to the Applications folder, open it from there and try again."
            case .missingHost:
                return "VaultKeep cannot find its browser helper. If you moved the app, quit it and open it from its new place. Otherwise build or download VaultKeep again."
            }
        }
        #endif
        #if os(macOS)
        if let problem = error as? FolderBackup.Problem {
            return switch problem {
            case .folderMissing: "VaultKeep cannot find the folder. Connect its disk, or choose the folder again."
            case .noPermission: "VaultKeep is not allowed to write to the folder."
            case .diskFull: "The disk of the folder is full."
            case .nameTaken: "A file that is not VaultKeep’s copy has the name the next copy needs."
            case .unreadable: "The copy could not be read back and opened."
            case .noAnswer: "The folder does not answer."
            case .vaultFile: "The vault file cannot be opened with your open vault, so it was not copied."
            case .newerVaultFile(let format): ErrorText.message(for: VaultError.unsupportedFormat(format))
            case .passwordChanged: ErrorText.message(for: VaultError.passwordChanged)
            case .other(let message): message
            }
        }
        #endif
        switch error {
        case let error as OnePasswordFileError:
            let again = "Export it from 1Password again."
            switch error {
            case .damagedArchive: return "This file is damaged or not a .1pux file. \(again)"
            case .noItems: return "No item in this .1pif file can be read. \(again)"
            case .noDataFile: return "This folder has no data.1pif file in it. Pick the .1pif file or folder 1Password 7 exported. From Dashlane, pick the ZIP file, or the CSV files in the folder one at a time."
            case .encrypted: return "This file is encrypted. VaultKeep imports the .1pux file as 1Password exports it, without a password."
            case .notAnExport: return "This ZIP file has no data of 1Password, Proton Pass or Dashlane in it. Pick the .1pux file 1Password exported, or the .zip file of Proton Pass or Dashlane. From Bitwarden, export a .json file. From Safari, open the ZIP file and pick Passwords.csv in it."
            case .damagedData: return "The data in this file is damaged. \(again)"
            case .tooLarge:
                return "This file is too large. The limit is \(LoginImport.onePasswordDataLimit / 1_048_576) MB of data, not counting attached files."
            case .fileTooLarge:
                return "This file is too large. A .1pux file can be at most 4 GB, attached files included."
            case .tooManyItems:
                return "This file has too many items. The limit is \(LoginImport.rowLimit.formatted())."
            }
        case let error as BitwardenFileError:
            switch error {
            case .encrypted:
                return "This Bitwarden export is encrypted. Export again and choose .json as the file format, not .json (Encrypted). That file shows your passwords to anyone who opens it, so delete it after the import."
            case .damaged: return "This .json file is damaged or cut short. Export it again."
            case .notAnExport: return "This .json file has no items of Bitwarden or Proton Pass in it. Pick the file the program exported."
            case .tooLarge: return "This file is too large. The limit is \(LoginImport.bitwardenDataLimit / 1_048_576) MB."
            case .tooManyItems:
                return "This file has too many items. The limit is \(LoginImport.rowLimit.formatted())."
            }
        case let error as ProtonPassFileError:
            switch error {
            case .encrypted:
                return "This Proton Pass export is encrypted. Export again and choose ZIP without encryption as the file format. That file shows your passwords to anyone who opens it, so delete it after the import."
            case .damaged: return "This file is damaged or cut short. Export it from Proton Pass again."
            case .noItems: return "This Proton Pass export has no items in it. Choose at least one vault with items when you export."
            case .tooLarge:
                return "This file is too large. The limit is \(LoginImport.protonPassDataLimit / 1_048_576) MB of data, not counting attached files."
            case .tooManyItems:
                return "This file has too many items. The limit is \(LoginImport.rowLimit.formatted())."
            }
        case let error as DashlaneFileError:
            let again = "Export it from Dashlane again."
            switch error {
            case .encrypted:
                return "This Dashlane export is encrypted. In Dashlane on the web, open Settings, choose Export data and then Export to CSV, and pick the ZIP file it saves. That file shows your passwords to anyone who opens it, so delete it after the import."
            case .damaged(let file): return "“\(file)” in this ZIP file is damaged or cut short. \(again)"
            case .notText(let file): return "“\(file)” in this ZIP file is not UTF-8 text. \(again)"
            case .badQuotes(let file, let row):
                return "Row \(row) of “\(file)” in this ZIP file has a quotation mark that is not closed or not doubled, so the file cannot be read reliably. \(again)"
            case .unknownColumns(let file): return "“\(file)” in this ZIP file does not have the columns of a Dashlane export. Pick the ZIP file Dashlane saved."
            case .noItems: return "This Dashlane export has no items in it."
            case .tooLarge(let file):
                return "“\(file)” in this ZIP file is too large. The limit is \(LoginImport.byteLimit / 1_048_576) MB for each file in it."
            case .tooManyItems:
                return "This file has too many items. The limit is \(LoginImport.rowLimit.formatted())."
            }
        case let error as KeePassFileError:
            let instead = "save a copy of it with AES-256 or ChaCha20 as its encryption and Argon2 or AES-KDF as its key derivation, or export it as CSV, and import that."
            switch error {
            case .damaged: return "This KeePass file is damaged or cut short, or is not a KeePass file."
            case .wrongKey:
                return "Wrong password or key file. VaultKeep cannot open a file that also needs a YubiKey or another security key."
            case .keePass1:
                return "This is a file of KeePass 1 (.kdb). Open it in KeePass 2 or KeePassXC, save it as a .kdbx file, and import that."
            case .version(let major, let minor):
                return "This file has version \(major).\(minor) of the KeePass format. VaultKeep reads 3.1, 4.0 and 4.1. Save it in your KeePass app in one of these, or export it as CSV, and import that."
            case .twofish: return "This file is encrypted with Twofish, which VaultKeep cannot read. In your KeePass app, \(instead)"
            case .unknownCipher: return "This file is encrypted in a way VaultKeep cannot read, maybe by a KeePass plugin. In your KeePass app, \(instead)"
            case .unknownKeyDerivation: return "This file makes its key in a way VaultKeep cannot read, maybe by a KeePass plugin. In your KeePass app, \(instead)"
            case .unknownProtection: return "The passwords in this file are protected in a way VaultKeep cannot read. Save the file again in your KeePass app, and import that."
            case .tooCostly: return "Opening this file takes more memory or time than VaultKeep allows. In your KeePass app, lower the key derivation settings, and import that file."
            case .tooLarge:
                return "This file is too large. A KeePass file can be at most \(KeePassFile.maxBytes / 1_048_576) MB, and about twice that once it is unpacked."
            case .tooManyEntries: return "This file has too many entries or groups. The limit is \(LoginImport.rowLimit.formatted()) of each."
            case .tooDeep: return "The groups in this file are inside each other too many times."
            case .tooManyParts: return "This file has more than VaultKeep can import: very long text, groups or tags, or very many fields, earlier versions, websites or attached files. In your KeePass app, remove what you do not need from a copy of the file, and import that."
            case .damagedKeyFile: return "This key file is damaged."
            case .keyFileTooLarge: return "This key file is too large. The limit is \(KeePassKeyFile.maxBytes / 1_048_576) MB."
            }
        case let error as ImportError:
            let supported = "VaultKeep imports KeePass’s .kdbx files, 1Password’s .1pux and .1pif files, Bitwarden’s .json file, Proton Pass’s .zip and .json files, Dashlane’s .zip file and the CSV files in it, the CSV file exported by \(ImportSource.all.map(\.name).formatted(.list(type: .or))), and other CSV files whose first row names the columns."
            switch error {
            case .tooLarge, .tooManyRows:
                return "This file is too large. \(supported) The limit is \(LoginImport.byteLimit / 1_048_576) MB and \(LoginImport.rowLimit.formatted()) rows."
            case .notText: return "This is not a UTF-8 text file. \(supported)"
            case .badQuotes(let row):
                return "Row \(row) has a quotation mark that is not closed or not doubled, so the file cannot be read reliably."
            case .empty: return "The file is empty. \(supported)"
            case .noLogins: return "The file has column names and no logins."
            case .unknownColumns, .noHeader:
                return "This file does not start with a row of column names, such as “title,website,username,password”, with its values separated by commas. \(supported)"
            }
        case let error as KeptSearchProblem:
            return error.message
        case let error as DraftError:
            switch error {
            case .empty: return "Enter at least a title, a username or a password."
            case .invalidTOTP:
                return "VaultKeep cannot make codes from this one-time code secret. It needs a base32 key, or an otpauth://totp link using SHA1, SHA256 or SHA512 with 6 to 10 digits and a period in whole seconds."
            }
        case let error as VaultError:
            switch error {
            case .wrongPasswordOrCorrupted: return "Wrong master password, or the file is damaged."
            case .damaged: return "The vault file is damaged."
            case .otherVault: return "The vault file on this device is of a different vault. It was not replaced."
            case .passwordChanged: return "The master password was changed meanwhile. Try again."
            case .kdfFailed(let code): return "Key derivation failed (code \(code))."
            case .unsupportedKDF: return "The vault file is damaged: its key settings are out of range."
            case .unsupportedFormat(let format):
                return "This vault was written by a newer version of VaultKeep (format \(format)). Update the app."
            case .unknownRecord: return "That item no longer exists. It may have been deleted on another device."
            }
        case let error as VaultSession.SessionError:
            switch error {
            case .locked: return "The vault is locked. Unlock it first."
            case .noVault: return "There is no vault on this device yet."
            case .unreachable: return "VaultKeep cannot reach its folder."
            case .vaultExists: return "This device already has a vault."
            case .needsRecovery: return "Your vault file is missing. Open a backup in the VaultKeep window."
            case .fileChanged: return "The vault file changed meanwhile. Open the backup again."
            case .inVaultFolder: return "Choose a place outside VaultKeep’s own folder."
            case .notAVaultFile: return VaultError.notAVaultFile
            }
        case let error as BiometricError:
            return message(for: error)
        case let error as SyncError:
            return message(for: error)
        case is SyncCoordinator.SyncIsOff:
            #if os(macOS)
            return "Sync is off. Turn it on in Devices & Sync first."
            #else
            return "Sync is off. Turn it on in Devices first."
            #endif
        case let error as UsernameGenerator.Failure:
            switch error {
            case .invalidAddress: return "This is not an email address, such as name@example.com."
            case .invalidDomain: return "This is not a domain, such as example.com."
            case .publicProvider(let domain):
                return "Everyone can have an address at \(domain), so this one may belong to someone else. Use a domain of your own."
            }
        case let error as PasswordGenerator.Failure:
            switch error {
            case .invalidLength: return "Choose a length of at least 1."
            case .emptyCharacterSet: return "Choose at least one kind of character."
            case .unsatisfiable: return "No password can meet these options. Make it longer or allow more characters."
            }
        default:
            return error.localizedDescription
        }
    }

    static func message(for error: BiometricError) -> String {
        switch error {
        case .cancelled: "Cancelled."
        case .userFallback: "Use your master password."
        case .keyInvalidated:
            "Your \(Biometry.name) settings changed. Unlock with your master password, then turn \(Biometry.name) on again in Settings."
        case .keyDoesNotFit: "\(Biometry.name) could not open the vault. Use your master password."
        case .notAvailable: "\(Biometry.name) is not available on this device right now."
        case .notEnrolled: "Set up \(Biometry.name) in the system settings first."
        case .lockout: "\(Biometry.name) is locked after too many attempts. Use your master password."
        case .authenticationFailed: "Not recognized. Try again or use your master password."
        case .missingEntitlement: "This build has no keychain entitlement, so \(Biometry.name) unlock is unavailable."
        case .keychain(let status):
            "Keychain error: \((SecCopyErrorMessageString(status, nil) as String?) ?? "status \(status)")"
        }
    }

    static func message(for error: SyncError) -> String {
        switch error {
        case .invalidInvite: "That is not a VaultKeep pairing code."
        case .inviteExpired: "The pairing code expired. Show a new one on the other device."
        case .authenticationFailed, .rejectedByPeer(.authenticationFailed):
            "The devices could not verify each other. Scan the code again."
        case .vaultMismatch, .rejectedByPeer(.vaultMismatch): "This device already holds a different vault."
        case .unsupportedVersion, .rejectedByPeer(.protocolViolation): SyncCoordinator.differentVersions
        case .rejectedByPeer(let reason): "The other device refused the connection (\(reason.rawValue))."
        case .channelClosed: "The connection closed."
        default: "Sync failed: \(error)"
        }
    }
}

/// Runs `work`, putting the message of anything it throws into `message`.
@MainActor
func reportingErrors(to message: Binding<String?>, _ work: () throws -> Void) {
    do { try work() } catch { message.wrappedValue = ErrorText.message(for: error) }
}

/// Has VoiceOver say what only the screen shows. It waits a moment: when the button that was pressed goes away,
/// VoiceOver moves elsewhere, and what it says there cuts off a message that came first.
@MainActor
func announce(_ message: String) {
    Task {
        try? await Task.sleep(for: .seconds(0.7))
        var message = AttributedString(message)
        message.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(message).post()
    }
}

struct ErrorAlert: ViewModifier {
    @Binding var message: String?

    func body(content: Content) -> some View {
        content.alert("Something went wrong",
                      isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } }),
                      presenting: message) { _ in
            // Without the cancel role: with it, Return does nothing.
            Button("OK") {}
        } message: { text in
            Text(text)
        }
    }
}

/// Hides the screen behind a cover while the scene is not active (iOS app switcher snapshots). Apply to the
/// root and to the root view of every sheet, which the system snapshots separately.
struct PrivacyCoverModifier: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        #if os(iOS)
        content.overlay {
            if scenePhase != .active { PrivacyCover() }
        }
        #else
        content
        #endif
    }
}

extension View {
    func privacyCover() -> some View {
        modifier(PrivacyCoverModifier())
    }

    /// Gives a field the keyboard when it appears, also on the first screen after launch and inside a scroll view, where
    /// focus set in `onAppear` is lost: the field takes it only once the update that shows it is over.
    func focusedOnAppear(_ focus: FocusState<Bool>.Binding) -> some View {
        task {
            await Task.yield()
            focus.wrappedValue = true
        }
    }

    func errorAlert(_ message: Binding<String?>) -> some View {
        modifier(ErrorAlert(message: message))
    }

    /// Usernames, codes and other values that must be typed exactly.
    @ViewBuilder
    func plainTextEntry() -> some View {
        #if os(iOS)
        textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        autocorrectionDisabled()
        #endif
    }

    @ViewBuilder
    func urlEntry() -> some View {
        #if os(iOS)
        plainTextEntry().keyboardType(.URL)
        #else
        plainTextEntry()
        #endif
    }
}

extension Binding {
    /// A binding to one array element that tolerates the element having been removed meanwhile.
    func element<Element: Sendable>(_ index: Int, default fallback: Element) -> Binding<Element> where Value == [Element] {
        Binding<Element>(
            get: { wrappedValue.indices.contains(index) ? wrappedValue[index] : fallback },
            set: { if wrappedValue.indices.contains(index) { wrappedValue[index] = $0 } })
    }
}

// MARK: Model helpers

extension AppModel {
    /// Copies through the session's clipboard, which clears it again after a while. False if that failed, and then
    /// nothing may say that it was copied.
    @discardableResult
    func copy(_ value: String) -> Bool {
        session.noteActivity()
        guard session.clipboard.copy(value) else {
            errorMessage = "VaultKeep could not write to the clipboard."
            return false
        }
        return true
    }
}

/// Shown next to a one-time-code secret or link that `TOTP` refuses.
struct UnusableSecretLabel: View {
    var text = "VaultKeep cannot make codes from this secret or link."

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(VKTextColor.warning)
    }
}

extension Credential {
    var totp: TOTP? { totpSecret.value.isEmpty ? nil : TOTP(totpSecret.value) }

    func titleStarts(with query: SearchQuery) -> Bool { query.begins(displayTitle) }
}

extension LoginOrder {
    var title: String {
        switch self {
        case .title: "Title"
        case .dateChanged: "Date Changed"
        // Imported and restored logins count from then, not from when they were first saved elsewhere.
        case .dateAdded: "Date Added to VaultKeep"
        }
    }

    var systemImage: String {
        switch self {
        case .title: "textformat"
        case .dateChanged: "pencil"
        case .dateAdded: "calendar.badge.plus"
        }
    }
}

extension UserDefaults {
    /// The order of the list of logins.
    var loginOrder: LoginOrder {
        get { string(forKey: "VaultKeepLoginOrder").flatMap(LoginOrder.init) ?? .title }
        set { set(newValue.rawValue, forKey: "VaultKeepLoginOrder") }
    }
}

/// "Sort By" with its choices, for a menu.
struct LoginOrderPicker: View {
    @Binding var order: LoginOrder

    var body: some View {
        Picker("Sort By", selection: $order) {
            ForEach(LoginOrder.allCases, id: \.self) { Label($0.title, systemImage: $0.systemImage).tag($0) }
        }
    }
}

extension [Credential] {
    /// The logins that match, those whose title starts with the words of the search first.
    func matching(_ query: ItemSearch) -> [Credential] {
        guard !query.isEmpty else { return self }
        var named: [Credential] = [], others: [Credential] = []
        for login in self where login.matches(query) {
            if login.titleStarts(with: query.words) { named.append(login) } else { others.append(login) }
        }
        return named + others
    }
}

extension CredentialDraft {
    /// Three-way merge for an edit form: `live` with every field the user changed (`edited` differs from
    /// `original`) replaced by this draft's value. Fields the user left alone keep whatever `live` holds now, so
    /// changes that arrived while the form was open are not reverted.
    func rebased(edited: CredentialDraft, original: CredentialDraft, onto live: CredentialDraft) -> CredentialDraft {
        var result = live
        func take<V>(_ field: WritableKeyPath<CredentialDraft, V>, isSame: (V, V) -> Bool) {
            if !isSame(edited[keyPath: field], original[keyPath: field]) { result[keyPath: field] = self[keyPath: field] }
        }
        func take(_ field: WritableKeyPath<CredentialDraft, String>) { take(field) { $0.hasSameBytes(as: $1) } }
        take(\.title); take(\.urls) { $0.hasSameBytes(as: $1) }; take(\.notes)
        take(\.username); take(\.password); take(\.totpSecret)
        take(\.customFields) { $0.hasSameBytes(as: $1) }; take(\.tags) { $0.hasSameBytes(as: $1) }
        take(\.favorite, isSame: ==); take(\.archived, isSame: ==)
        take(\.card.holder); take(\.card.number); take(\.card.expiry); take(\.card.code); take(\.card.pin)
        return result
    }
}

/// An http(s) URL for a saved website string, adding https:// when the scheme is missing.
func openableURL(_ string: String) -> URL? {
    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let url = URL(string: trimmed.contains("://") ? trimmed : "https://\(trimmed)")
    guard let scheme = url?.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
    return url
}

/// "123456" as "123 456", for reading a code aloud or typing it.
func groupedCode(_ code: String) -> String {
    guard code.count == 6 || code.count == 8 else { return code }
    let middle = code.index(code.startIndex, offsetBy: code.count / 2)
    return code[..<middle] + " " + code[middle...]
}

// MARK: Biometrics

enum Biometry {
    static var name: String {
        switch BiometricKeyStore.biometryKind {
        case .faceID: "Face ID"
        case .touchID: "Touch ID"
        case .opticID: "Optic ID"
        case .none: "Biometrics"
        }
    }

    static var symbol: String {
        switch BiometricKeyStore.biometryKind {
        case .faceID: "faceid"
        case .touchID: "touchid"
        case .opticID: "opticid"
        case .none: "lock.shield"
        }
    }

    /// Set when the device has biometrics but this build cannot use them (no keychain entitlement: it is not
    /// signed for one). Shown instead of the toggle, so the option never fails after the fact.
    static var unavailableInThisBuild: String? {
        guard !BiometricKeyStore.hasKeychainEntitlement, BiometricKeyStore.isBiometryHardwareReady else { return nil }
        return "\(name) unlock needs the signed VaultKeep app. This build is not signed with a keychain entitlement, so it unlocks with the master password only."
    }
}

/// The note `Biometry.unavailableInThisBuild` describes, or nothing.
struct BiometryUnavailableNote: View {
    var body: some View {
        if let note = Biometry.unavailableInThisBuild {
            Label(note, systemImage: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: Password strength

extension PasswordStrength {
    var label: String {
        switch level {
        case .weak: "Weak"
        case .fair: "Fair"
        case .good: "Good"
        case .strong: "Strong"
        }
    }

    /// What the label rests on. The estimate says nothing about a password that is guessed first.
    var reason: String {
        switch guess {
        case .commonPassword: "common password"
        case .ownName: "username or site name"
        case nil: "\(Int(bits)) bits"
        }
    }

    fileprivate var color: Color {
        switch level {
        case .weak: .red
        case .fair: .orange
        case .good: .yellow
        case .strong: .green
        }
    }

    fileprivate var textColor: Color {
        switch level {
        case .weak: VKTextColor.danger
        case .fair: VKTextColor.warning
        case .good: VKTextColor.caution
        case .strong: VKTextColor.success
        }
    }

    fileprivate var segments: Int {
        switch level {
        case .weak: 1
        case .fair: 2
        case .good: 3
        case .strong: 4
        }
    }
}

struct StrengthMeter: View {
    /// Of a login where there is one: its username and site are the first guesses for its password.
    let strength: PasswordStrength

    var body: some View {
        HStack(spacing: VKSpace.xs) {
            HStack(spacing: VKSpace.xxs) {
                ForEach(1...4, id: \.self) { index in
                    Capsule()
                        .fill(index <= strength.segments ? strength.color : VKSurface.subtle)
                        .frame(height: 4)
                }
            }
            Text("\(strength.label) · \(strength.reason)")
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(strength.textColor)
                .fixedSize()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Password strength: \(strength.label), \(strength.reason)")
    }
}

/// A secret that shows as dots until revealed. Not selectable: ⌘C on selected text would bypass `AppModel.copy`, so
/// the secret would reach other devices and never be cleared. The same goes for every other secret shown as text;
/// one that can be edited uses `SecretTextField`.
struct SecretText: View {
    let value: String
    let revealed: Bool

    var body: some View {
        Text(revealed ? value : String(repeating: "•", count: min(max(value.count, 8), 16)))
            .font(.body.monospaced())
            .lineLimit(revealed ? nil : 1)
    }
}

/// A password entry with a reveal toggle.
struct RevealableField: View {
    let title: String
    /// What VoiceOver and the button call it, where the title is only a placeholder.
    var spokenTitle: String?
    @Binding var text: String
    /// The text as it is written while it can be seen, where that differs: a card number in groups.
    var shown: Binding<String>?
    let onCopy: (String) -> Bool
    @State private var revealed = false

    /// Within a sentence. A name such as PIN stays as it is.
    private var name: String {
        let title = spokenTitle ?? title
        return title == title.uppercased() ? title : title.lowercased()
    }

    var body: some View {
        Group {
            if revealed {
                SecretTextField(title: title, text: shown ?? $text, onCopy: onCopy)
            } else {
                SecureField(title, text: $text).plainTextEntry()
            }
        }
        .vkField(spokenTitle ?? title) { RevealButton(label: name, isRevealed: $revealed) }
    }
}

// MARK: Collection editors

/// Adds another entry to a list of fields.
private struct AddEntryButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        #if os(macOS)
        Button(title, systemImage: "plus", action: action)
            .buttonStyle(.vkSecondary)
        #else
        Button(title, systemImage: "plus.circle", action: action)
            .buttonStyle(.borderless)
        #endif
    }
}

struct URLListEditor: View {
    @Binding var urls: [String]
    @FocusState private var focused: Int?

    var body: some View {
        ForEach(Array(urls.indices), id: \.self) { index in
            TextField("https://example.com", text: $urls.element(index, default: ""))
                .urlEntry()
                .focused($focused, equals: index)
                .vkField("Website") {
                    VKIconButton(title: "Remove website", systemImage: "minus.circle") {
                        if urls.indices.contains(index) { urls.remove(at: index) }
                    }
                }
        }
        AddEntryButton(title: "Add Website") {
            urls.append("")
            // The new field takes the keyboard once it is there.
            Task { focused = urls.indices.last }
        }
    }
}

struct TagEditor: View {
    let tags: [String]
    /// What is typed and not added yet. The form owns it, so that saving does not lose it.
    @Binding var newTag: String
    /// Receives what was typed, as it was typed.
    let onAdd: (String) -> Void
    let onRemove: (String) -> Void

    var body: some View {
        if !tags.isEmpty {
            TagFlowLayout(spacing: VKSpace.xxs) {
                ForEach(tags, id: \.self) { tag in
                    Button { onRemove(tag) } label: {
                        TagPill(text: tag, systemImage: "xmark")
                    }
                    .buttonStyle(.plain)
                    .help("Remove tag \(tag)")
                    .accessibilityLabel("Remove tag \(tag)")
                }
            }
            #if os(macOS)
            // Level with the label of the row, like a field.
            .frame(minHeight: VKLayout.fieldHeight)
            #endif
        }
        TextField("New tag, then Return", text: $newTag)
            .onSubmit(add)
            .vkField("New tag") {
                VKIconButton(title: "Add tag", systemImage: "plus", action: add)
                    .disabled(newTag.allSatisfy(\.isWhitespace))
            }
    }

    private func add() {
        onAdd(newTag)
        newTag = ""
    }
}

extension TagEditor {
    /// For the tags of one item.
    init(tags: Binding<[String]>, newTag: Binding<String>) {
        self.init(tags: tags.wrappedValue, newTag: newTag, onAdd: { tags.wrappedValue.addTag($0) },
                  onRemove: { tag in tags.wrappedValue.removeAll { $0 == tag } })
    }
}

extension [String] {
    /// Adds what was typed as a tag, unless it is blank or there already.
    mutating func addTag(_ typed: String) {
        let tag = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tag.isEmpty, !contains(tag) { append(tag) }
    }
}

struct CustomFieldsEditor: View {
    @Binding var draft: CredentialDraft
    let model: AppModel
    let status: VKStatus
    @FocusState private var focused: Part?
    /// How often a field was removed. Each makes the rows new, so that a shown secret does not pass its place to the next.
    @State private var removals = 0

    private enum Part: Hashable {
        case name(Int), value(Int)
    }

    var body: some View {
        let fields = draft.customFields
        ForEach(Array(fields.indices), id: \.self) { index in
            let field = $draft.customFields.element(index, default: CustomField(name: "", value: ""))
            // Of several values, each is called by its name.
            let spokenTitle = field.wrappedValue.name.allSatisfy(\.isWhitespace) ? "Value" : field.wrappedValue.name
            // Closer than one field is to the next.
            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                HStack(spacing: VKSpace.sm) {
                    TextField("Name", text: field.name)
                        .focused($focused, equals: .name(index))
                        .vkField("Name") {
                            VKIconButton(title: "Remove field", systemImage: "minus.circle") {
                                guard draft.customFields.indices.contains(index) else { return }
                                draft.customFields.remove(at: index)
                                removals += 1
                            }
                        }
                    Toggle("Secret", isOn: field.isSecret)
                        .fixedSize()
                }
                if field.wrappedValue.isSecret {
                    RevealableField(title: "Value", spokenTitle: spokenTitle, text: field.value) { model.copy($0) }
                        .focused($focused, equals: .value(index))
                } else {
                    TextField("Value", text: field.value)
                        .plainTextEntry()
                        .focused($focused, equals: .value(index))
                        .vkField(spokenTitle)
                }
            }
            .id([removals, index])
        }
        #if os(macOS)
        HStack(spacing: VKSpace.xs) { buttons }
        #else
        buttons
        #endif
    }

    @ViewBuilder
    private var buttons: some View {
        AddEntryButton(title: "Add Field") {
            draft.customFields.append(CustomField(name: "", value: ""))
            Task { focused = draft.customFields.indices.last.map(Part.name) }
        }
        // A card has fields of its own.
        if draft.kind != .card {
            AddFieldsMenu(draft: $draft, model: model, status: status) { first in
                // The names are there, so the first value is what to type.
                Task { focused = .value(first) }
            }
        }
    }
}

/// The current code of a TOTP secret, refreshed every second, with the seconds left.
struct TOTPCodeView: View {
    let totp: TOTP
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(TOTP.clock) { context in
            let code = totp.code(at: context.date)
            let remaining = totp.remaining(at: context.date)

            HStack(spacing: VKSpace.xs) {
                Text(groupedCode(code))
                    .font(.title3.monospaced().weight(.semibold))
                    .contentTransition(.numericText())
                    .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: code)
                TOTPCountdown(remaining: remaining, period: totp.period)
            }
        }
    }
}

/// The time a code still has: a ring that empties, and the seconds.
struct TOTPCountdown: View {
    let remaining: Int
    let period: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.vkAccent) private var accent

    var body: some View {
        let isEnding = remaining <= TOTP.endingSeconds
        HStack(spacing: VKSpace.xxs) {
            ZStack {
                Circle()
                    .stroke(VKSurface.hover, lineWidth: 2.5)
                Circle()
                    .trim(from: 0, to: max(0, min(1, Double(remaining) / Double(period))))
                    .stroke(isEnding ? .red : accent.swatchColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: remaining)
            }
            .frame(width: 14, height: 14)
            Text("\(remaining)s")
                .font(.callout.monospacedDigit())
                .contentTransition(.numericText(countsDown: true))
                .foregroundStyle(isEnding ? VKTextColor.danger : Color.secondary)
                // Two digits' room, so that the code does not move at nine seconds.
                .frame(minWidth: VKSpace.xl, alignment: .trailing)
        }
        .accessibilityElement()
        .accessibilityLabel("\(remaining) seconds left")
    }
}

extension TOTP {
    /// A code is about to change when it has no more than this left.
    static let endingSeconds = 5

    /// Ticks as each second begins, which is when a code changes.
    static var clock: PeriodicTimelineSchedule {
        .init(from: Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down)), by: 1)
    }
}
