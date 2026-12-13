import Foundation
import Security
import SwiftUI
import VaultCore
import VaultPlatform
import VaultSync
#if os(macOS)
import VaultBrowser
#endif

// MARK: Errors

/// Problems with a draft the user is about to save.
enum DraftError: Error {
    case empty
    case invalidTOTP
}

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
            }
        }
        #endif
        switch error {
        case let error as DraftError:
            switch error {
            case .empty: return "Enter a title or at least one detail for this item."
            case .invalidTOTP: return "The one-time code secret is not a valid base32 key or otpauth:// link."
            }
        case let error as VaultError:
            switch error {
            case .wrongPasswordOrCorrupted: return "Wrong master password, or the vault file is damaged."
            case .kdfFailed(let code): return "Key derivation failed (code \(code))."
            case .unsupportedKDF: return "The vault file is damaged: its key settings are out of range."
            case .unsupportedFormat(let format):
                return "This vault was written by a newer version of VaultKeep (format \(format)). Update the app."
            case .unknownRecord: return "That login no longer exists. It may have been deleted on another device."
            }
        case let error as VaultSession.SessionError:
            switch error {
            case .locked: return "The vault is locked. Unlock it first."
            case .noVault: return "There is no vault on this device yet."
            case .vaultExists: return "This device already has a vault."
            }
        case let error as BiometricError:
            return message(for: error)
        case let error as SyncError:
            return message(for: error)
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

struct ErrorAlert: ViewModifier {
    @Binding var message: String?

    func body(content: Content) -> some View {
        content.alert("Something went wrong",
                      isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } }),
                      presenting: message) { _ in
            Button("OK", role: .cancel) {}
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
    /// Copies through the session's clipboard, which clears it again after a while.
    func copy(_ value: String) {
        session.clipboard.copy(value)
        session.noteActivity()
    }
}

extension ItemKind {
    var displayName: String {
        switch self {
        case .login: "Login"
        case .secureNote: "Secure Note"
        case .wifi: "Wi-Fi"
        case .card: "Card"
        case .identity: "Identity"
        case .bankAccount: "Bank Account"
        }
    }

    var pluralName: String {
        switch self {
        case .login: "Logins"
        case .secureNote: "Secure Notes"
        case .wifi: "Wi-Fi Networks"
        case .card: "Cards"
        case .identity: "Identities"
        case .bankAccount: "Bank Accounts"
        }
    }

    var systemImage: String {
        switch self {
        case .login: "key.fill"
        case .secureNote: "doc.text.fill"
        case .wifi: "wifi"
        case .card: "creditcard.fill"
        case .identity: "person.text.rectangle.fill"
        case .bankAccount: "building.columns.fill"
        }
    }
}

extension WiFiDetails.Security {
    var displayName: String {
        switch self {
        case .wpa: "WPA / WPA2 / WPA3"
        case .wep: "WEP"
        case .nopass: "Open (No Password)"
        }
    }
}

extension Credential {
    var displayTitle: String {
        if !title.value.isEmpty { return title.value }
        switch kind.value {
        case .login:
            if let host = urls.value.lazy.compactMap({ URLMatcher.site($0)?.host }).first { return host }
            return username.value.isEmpty ? "Untitled" : username.value
        case .secureNote:
            if let firstLine = notes.value.split(whereSeparator: \.isNewline).first {
                let trimmed = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return String(trimmed.prefix(48)) }
            }
            return "Untitled Note"
        case .wifi:
            if let ssid = wifi.value?.ssid, !ssid.isEmpty { return ssid }
            return "Untitled Wi-Fi"
        case .card:
            if let card = card.value {
                let parts = [card.brand, card.cardholderName].filter { !$0.isEmpty }
                if !parts.isEmpty { return parts.joined(separator: " · ") }
            }
            return "Untitled Card"
        case .identity:
            if let identity = identity.value {
                if !identity.fullName.isEmpty { return identity.fullName }
                if !identity.email.isEmpty { return identity.email }
            }
            return "Untitled Identity"
        case .bankAccount:
            if let bank = bankAccount.value {
                if !bank.bankName.isEmpty { return bank.bankName }
                if !bank.accountHolder.isEmpty { return bank.accountHolder }
            }
            return "Untitled Bank Account"
        }
    }

    /// Non-secret secondary text for list rows. Never displays raw secret values.
    var rowSubtitle: String? {
        switch kind.value {
        case .login:
            if !username.value.isEmpty { return username.value }
            return primaryHost
        case .secureNote:
            return kind.value.displayName
        case .wifi:
            if let wifi = wifi.value {
                if !wifi.ssid.isEmpty && wifi.ssid != displayTitle { return wifi.ssid }
                return wifi.security.displayName
            }
            return kind.value.displayName
        case .card:
            if let card = card.value {
                let parts = [card.brand, card.cardholderName].filter { !$0.isEmpty && $0 != displayTitle }
                if !parts.isEmpty { return parts.joined(separator: " · ") }
            }
            return kind.value.displayName
        case .identity:
            if let identity = identity.value {
                if !identity.email.isEmpty && identity.email != displayTitle { return identity.email }
                if !identity.fullName.isEmpty && identity.fullName != displayTitle { return identity.fullName }
            }
            return kind.value.displayName
        case .bankAccount:
            if let bank = bankAccount.value {
                if !bank.accountHolder.isEmpty && bank.accountHolder != displayTitle { return bank.accountHolder }
                if !bank.bankName.isEmpty && bank.bankName != displayTitle { return bank.bankName }
            }
            return kind.value.displayName
        }
    }

    var totp: TOTP? { totpSecret.value.isEmpty ? nil : TOTP(totpSecret.value) }

    /// Case-insensitive match on non-secret metadata only (never matches passwords, TOTP secrets,
    /// card numbers, CVVs, document numbers, bank account numbers, or IBANs).
    func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        func has(_ s: String?) -> Bool {
            guard let s, !s.isEmpty else { return false }
            return s.localizedCaseInsensitiveContains(q)
        }
        return has(title.value)
            || has(username.value)
            || has(kind.value.displayName)
            || urls.value.contains(where: has)
            || tags.value.contains(where: has)
            || has(wifi.value?.ssid)
            || has(card.value?.cardholderName)
            || has(card.value?.brand)
            || has(identity.value?.fullName)
            || has(identity.value?.email)
            || has(bankAccount.value?.bankName)
            || has(bankAccount.value?.accountHolder)
    }
}

extension CredentialDraft {
    /// Trimmed, empty websites and tags dropped, title defaulted from kind metadata; throws if nothing to save or
    /// the TOTP secret does not parse.
    func cleaned() throws -> CredentialDraft {
        var d = self
        let trim = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines) }
        d.title = trim(d.title)
        d.username = trim(d.username)
        d.urls = d.urls.map(trim).filter { !$0.isEmpty }
        d.totpSecret = trim(d.totpSecret)
        var seen = Set<String>()
        d.tags = d.tags.map(trim).filter { !$0.isEmpty && seen.insert($0).inserted }
        d.customFields = d.customFields.filter { !trim($0.name).isEmpty || !$0.value.isEmpty }

        if var wifi = d.wifi {
            wifi.ssid = trim(wifi.ssid)
            d.wifi = wifi.isEmpty ? nil : wifi
        }
        if var card = d.card {
            card.cardholderName = trim(card.cardholderName)
            card.number = trim(card.number)
            card.cvv = trim(card.cvv)
            card.brand = trim(card.brand)
            if let month = card.expiryMonth, !(1...12).contains(month) { card.expiryMonth = nil }
            if let year = card.expiryYear, year <= 0 { card.expiryYear = nil }
            d.card = card.isEmpty ? nil : card
        }
        if var identity = d.identity {
            identity.fullName = trim(identity.fullName)
            identity.email = trim(identity.email)
            identity.phone = trim(identity.phone)
            identity.address = trim(identity.address)
            identity.documentNumber = trim(identity.documentNumber)
            d.identity = identity.isEmpty ? nil : identity
        }
        if var bank = d.bankAccount {
            bank.bankName = trim(bank.bankName)
            bank.accountHolder = trim(bank.accountHolder)
            bank.accountNumber = trim(bank.accountNumber)
            bank.routingNumber = trim(bank.routingNumber)
            bank.iban = trim(bank.iban)
            bank.swiftBIC = trim(bank.swiftBIC)
            d.bankAccount = bank.isEmpty ? nil : bank
        }
        if let expiresAt = d.expiresAt {
            d.expiresAt = Date(timeIntervalSince1970: floor(expiresAt.timeIntervalSince1970))
        }

        if !d.totpSecret.isEmpty, TOTP(d.totpSecret) == nil { throw DraftError.invalidTOTP }

        if d.title.isEmpty {
            switch d.kind {
            case .login:
                if let host = d.urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first { d.title = host }
            case .secureNote:
                break
            case .wifi:
                if let ssid = d.wifi?.ssid, !ssid.isEmpty { d.title = ssid }
            case .card:
                if let card = d.card {
                    if !card.brand.isEmpty { d.title = card.brand }
                    else if !card.cardholderName.isEmpty { d.title = card.cardholderName }
                }
            case .identity:
                if let identity = d.identity {
                    if !identity.fullName.isEmpty { d.title = identity.fullName }
                    else if !identity.email.isEmpty { d.title = identity.email }
                }
            case .bankAccount:
                if let bank = d.bankAccount {
                    if !bank.bankName.isEmpty { d.title = bank.bankName }
                    else if !bank.accountHolder.isEmpty { d.title = bank.accountHolder }
                }
            }
        }

        let hasContent: Bool
        switch d.kind {
        case .login:
            hasContent = !d.title.isEmpty || !d.username.isEmpty || !d.password.isEmpty || !d.totpSecret.isEmpty
        case .secureNote:
            hasContent = !d.title.isEmpty || !trim(d.notes).isEmpty
        case .wifi:
            hasContent = !d.title.isEmpty || !(d.wifi?.isEmpty ?? true) || !d.password.isEmpty
        case .card:
            hasContent = !d.title.isEmpty || !(d.card?.isEmpty ?? true)
        case .identity:
            hasContent = !d.title.isEmpty || !(d.identity?.isEmpty ?? true)
        case .bankAccount:
            hasContent = !d.title.isEmpty || !(d.bankAccount?.isEmpty ?? true)
        }
        guard hasContent else { throw DraftError.empty }
        return d
    }

    /// `existing` with this draft's non-empty values written over it; websites, tags, fields and notes are added.
    func applied(to existing: Credential) -> CredentialDraft {
        var d = CredentialDraft(existing)
        if d.title.isEmpty { d.title = title }
        if !username.isEmpty { d.username = username }
        if !password.isEmpty { d.password = password }
        if !totpSecret.isEmpty { d.totpSecret = totpSecret }
        d.urls += urls.filter { !d.urls.contains($0) }
        d.tags += tags.filter { !d.tags.contains($0) }
        d.customFields += customFields.filter { !d.customFields.contains($0) }
        if !notes.isEmpty, !d.notes.contains(notes) { d.notes = d.notes.isEmpty ? notes : d.notes + "\n\n" + notes }
        return d
    }

    /// Three-way merge for an edit form: `live` with every field the user changed (`edited` differs from
    /// `original`) replaced by this draft's value. Fields the user left alone keep whatever `live` holds now, so
    /// changes that arrived while the form was open are not reverted.
    func rebased(edited: CredentialDraft, original: CredentialDraft, onto live: CredentialDraft) -> CredentialDraft {
        var result = live
        func take<V: Equatable>(_ field: WritableKeyPath<CredentialDraft, V>) {
            if edited[keyPath: field] != original[keyPath: field] { result[keyPath: field] = self[keyPath: field] }
        }
        take(\.title); take(\.urls); take(\.username); take(\.password); take(\.notes)
        take(\.totpSecret); take(\.customFields); take(\.tags); take(\.favorite)
        take(\.kind); take(\.expiresAt); take(\.wifi); take(\.card); take(\.identity); take(\.bankAccount)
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

    /// Set when the device has biometrics but this build cannot use them (no keychain entitlement, i.e. an
    /// unsigned development build). Shown instead of the toggle, so the option never fails after the fact.
    static var unavailableInThisBuild: String? {
        guard !BiometricKeyStore.hasKeychainEntitlement, BiometricKeyStore.isBiometryHardwareReady else { return nil }
        return "\(name) unlock needs the signed VaultKeep app. This development build is not signed with a keychain entitlement, so it unlocks with the master password only."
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

/// A rough brute-force estimate: length times the bits of the character classes used.
struct PasswordStrength {
    let bits: Double

    init(_ password: String) {
        var pool = 0
        let scalars = password.unicodeScalars
        if scalars.contains(where: { ("a"..."z").contains($0) }) { pool += 26 }
        if scalars.contains(where: { ("A"..."Z").contains($0) }) { pool += 26 }
        if scalars.contains(where: { ("0"..."9").contains($0) }) { pool += 10 }
        if scalars.contains(where: { $0.isASCII && !CharacterSet.alphanumerics.contains($0) }) { pool += 33 }
        if scalars.contains(where: { !$0.isASCII }) { pool += 100 }
        // Repeating one character adds nothing; count distinct characters toward length past the first few.
        let effectiveLength = min(password.count, Set(password).count * 3)
        bits = pool == 0 ? 0 : Double(effectiveLength) * log2(Double(pool))
    }

    var label: String {
        switch bits {
        case ..<40: "Weak"
        case ..<60: "Fair"
        case ..<80: "Good"
        default: "Strong"
        }
    }

    var color: Color {
        switch bits {
        case ..<40: .red
        case ..<60: .orange
        case ..<80: .yellow
        default: .green
        }
    }
}

struct StrengthMeter: View {
    let password: String

    private var activeSegments: Int {
        let bits = PasswordStrength(password).bits
        switch bits {
        case ..<40: return 1
        case ..<60: return 2
        case ..<80: return 3
        default: return 4
        }
    }

    var body: some View {
        let strength = PasswordStrength(password)
        HStack(spacing: 10) {
            HStack(spacing: VKSpace.xxs) {
                ForEach(1...4, id: \.self) { index in
                    Capsule()
                        .fill(index <= activeSegments ? strength.color : VKSurface.subtle)
                        .frame(height: 4)
                }
            }
            Text("\(strength.label) · \(Int(strength.bits)) bits")
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(strength.color)
                .fixedSize()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Password strength: \(strength.label), \(Int(strength.bits)) bits")
    }
}

/// A secret that shows as dots until revealed.
struct SecretText: View {
    let value: String
    let revealed: Bool

    var body: some View {
        Text(revealed ? value : String(repeating: "•", count: min(max(value.count, 8), 16)))
            .font(.body.monospaced())
            .textSelection(.enabled)
            .lineLimit(revealed ? nil : 1)
    }
}

/// A password entry with a reveal toggle.
struct RevealableField: View {
    let title: String
    @Binding var text: String
    @State private var revealed = false

    var body: some View {
        HStack {
            Group {
                if revealed {
                    TextField(title, text: $text).font(.body.monospaced())
                } else {
                    SecureField(title, text: $text)
                }
            }
            .plainTextEntry()
            Button {
                revealed.toggle()
            } label: {
                Image(systemName: revealed ? "eye.slash" : "eye")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(revealed ? "Hide" : "Show")
        }
    }
}

struct CopyButton: View {
    let label: String
    let action: () -> Void

    var body: some View {
        CopyFeedbackButton(label: label, action: action)
    }
}

// MARK: Collection editors

struct URLListEditor: View {
    @Binding var urls: [String]

    var body: some View {
        ForEach(Array(urls.indices), id: \.self) { index in
            HStack {
                TextField("https://example.com", text: $urls.element(index, default: ""))
                    .urlEntry()
                Button(role: .destructive) {
                    if urls.indices.contains(index) { urls.remove(at: index) }
                } label: {
                    Image(systemName: "minus.circle.fill")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove website")
            }
        }
        Button {
            urls.append("")
        } label: {
            Label("Add website", systemImage: "plus.circle")
        }
        .buttonStyle(.borderless)
    }
}

struct TagEditor: View {
    @Binding var tags: [String]
    @State private var newTag = ""

    private var trimmed: String { newTag.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ForEach(tags, id: \.self) { tag in
            HStack {
                Label(tag, systemImage: "tag")
                Spacer()
                Button(role: .destructive) {
                    tags.removeAll { $0 == tag }
                } label: {
                    Image(systemName: "minus.circle.fill")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove tag \(tag)")
            }
        }
        HStack {
            TextField("New tag", text: $newTag)
                .onSubmit(add)
            Button("Add", action: add)
                .disabled(trimmed.isEmpty)
        }
    }

    private func add() {
        let tag = trimmed
        guard !tag.isEmpty else { return }
        if !tags.contains(tag) { tags.append(tag) }
        newTag = ""
    }
}

struct CustomFieldsEditor: View {
    @Binding var fields: [CustomField]

    var body: some View {
        ForEach(Array(fields.indices), id: \.self) { index in
            let field = $fields.element(index, default: CustomField(name: "", value: ""))
            VStack(alignment: .leading) {
                HStack {
                    TextField("Name", text: field.name)
                    Toggle("Secret", isOn: field.isSecret)
                        .fixedSize()
                    Button(role: .destructive) {
                        if fields.indices.contains(index) { fields.remove(at: index) }
                    } label: {
                        Image(systemName: "minus.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove field")
                }
                if field.wrappedValue.isSecret {
                    RevealableField(title: "Value", text: field.value)
                } else {
                    TextField("Value", text: field.value).plainTextEntry()
                }
            }
        }
        Button {
            fields.append(CustomField(name: "", value: ""))
        } label: {
            Label("Add field", systemImage: "plus.circle")
        }
        .buttonStyle(.borderless)
    }
}

/// The current code of a TOTP secret, refreshed every second, with the seconds left.
struct TOTPCodeView: View {
    let totp: TOTP
    var onCopy: ((String) -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.vkAccent) private var accent

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let code = totp.code(at: context.date)
            let remaining = totp.remaining(at: context.date)
            let progress = max(0, min(1, Double(remaining) / Double(max(totp.period, 1))))
            let ringColor: Color = remaining <= 5 ? .red : accent.swatchColor

            HStack(spacing: VKSpace.sm) {
                Text(groupedCode(code))
                    .font(.system(size: 24, weight: .semibold, design: .monospaced))
                    .tracking(0.8)
                    .contentTransition(.numericText())
                    .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: code)
                    .textSelection(.enabled)
                Spacer()
                ZStack {
                    Circle()
                        .stroke(VKSurface.subtle, lineWidth: 3)
                    Circle()
                        .trim(from: 0, to: progress)
                        .stroke(ringColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: remaining)
                    Text("\(remaining)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .contentTransition(.numericText(countsDown: true))
                        .foregroundStyle(remaining <= 5 ? Color.red : Color.secondary)
                }
                .frame(width: 32, height: 32)
                .accessibilityLabel("\(remaining) seconds left")
                if let onCopy {
                    CopyFeedbackButton(label: "code") { onCopy(code) }
                }
            }
        }
    }
}
