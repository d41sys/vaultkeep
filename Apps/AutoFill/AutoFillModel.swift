import AuthenticationServices
import Foundation
import Observation
import VaultCore
import VaultPlatform

/// The extension's one vault session, shared by every view controller the system creates in this process.
/// Reads the same Info.plist keys as the app's `AppConfiguration.fromBundle()` so both open one vault file and one
/// biometric key. It never publishes AutoFill identities on save: the only writes here are learned URLs, and
/// `AutoFillModel` republishes those itself before finishing the request, because a fire-and-forget publish can be
/// cut off when the system suspends the extension.
@MainActor
enum ExtensionSession {
    static let shared: VaultSession = {
        let bundle = Bundle.main
        let group = bundle.object(forInfoDictionaryKey: "VaultKeepAppGroup") as? String ?? "group.dev.vaultkeep"
        let keychain = (bundle.object(forInfoDictionaryKey: "VaultKeepKeychainGroup") as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
        return VaultSession(store: VaultStore(directory: VaultSession.vaultDirectory(appGroup: group)),
                            biometrics: BiometricKeyStore(accessGroup: keychain),
                            publishesAutoFillIdentities: false)
    }()
}

/// What the system asked the extension to do.
enum AutoFillMode {
    /// Pick a login; `sites` are the requesting domains/URLs, most specific first.
    case passwords(sites: [String])
    case oneTimeCodes(sites: [String])
    /// Unlock, then return the credential the user already chose in the QuickType bar or password menu.
    case credential(any ASCredentialRequest)
    case configuration
    #if os(iOS)
    case textToInsert
    #endif
    #if os(iOS) && compiler(>=6.2.3)
    case savePassword(SavePasswordDraft)
    case generatePasswords(site: String, rules: String?)
    #endif
}

/// The fields of a save-password request, copied out so the UI does not depend on the iOS 26.2 request type.
struct SavePasswordDraft {
    var site: String
    var title: String
    var username: String
    var password: String

    /// The site is stored as an origin URL (`https://example.com`), the form the app saves.
    var credentialDraft: CredentialDraft {
        let url = URLMatcher.site(site)?.origin
        return CredentialDraft(title: title, urls: url.map { [$0] } ?? [], username: username, password: password)
    }

    /// Builds an update draft for `existing`, preserving a custom title unless the user explicitly edited it
    /// to a non-empty value, preserving `username`, and appending `site.origin` only when it does not already
    /// match and would not downgrade an existing HTTPS URL to plain HTTP.
    func updating(_ existing: Credential, userEditedTitle: Bool) -> CredentialDraft {
        var updated = CredentialDraft(existing)
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty && (userEditedTitle || existing.title.value.isEmpty) {
            updated.title = trimmedTitle
        }
        updated.username = username
        updated.password = password
        if let parsedSite = URLMatcher.site(site),
           !updated.urls.contains(where: { URLMatcher.match(saved: $0, requested: site) != nil }),
           !URLMatcher.isInsecureDowngrade(adding: parsedSite, to: updated.urls) {
            updated.urls.append(parsedSite.origin)
        }
        return updated
    }
}

@MainActor
@Observable
final class AutoFillModel {
    private(set) var mode: AutoFillMode = .passwords(sites: [])
    private(set) var isWorking = false
    private(set) var unlockError: String?
    /// A pick, save or configuration publish is in flight; Cancel is disabled until it completes the request.
    private(set) var isFinishing = false
    /// The current request was completed or cancelled; the extension context accepts exactly one answer.
    @ObservationIgnored private var finished = false

    @ObservationIgnored let session = ExtensionSession.shared
    @ObservationIgnored weak var controller: ASCredentialProviderViewController?

    private var context: ASCredentialProviderExtensionContext? { controller?.extensionContext }

    /// Starts a new request. Re-reads the vault file's presence and biometric key first: this process may have
    /// started before the app created the vault or enabled biometrics.
    func begin(_ mode: AutoFillMode) {
        try? session.reloadFromDisk()
        self.mode = mode
        finished = false
        isFinishing = false
        unlockError = nil
    }

    var canUseBiometrics: Bool { session.isBiometricUnlockEnabled && BiometricKeyStore.isBiometryAvailable }

    var biometryName: String {
        switch BiometricKeyStore.biometryKind {
        case .faceID: "Face ID"
        case .touchID: "Touch ID"
        case .opticID: "Optic ID"
        case .none: "Biometrics"
        }
    }

    // MARK: Unlock

    func unlockWithBiometrics() async {
        guard !isWorking, case .locked = session.state else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            try await session.unlockWithBiometrics(reason: "Unlock VaultKeep to fill your login")
            unlockError = nil
        } catch let error as BiometricError {
            unlockError = switch error {
            case .cancelled, .userFallback: nil
            case .keyInvalidated: "\(biometryName) changed since it was set up. Open VaultKeep and re-enable \(biometryName) in Settings."
            case .lockout: "\(biometryName) is locked. Unlock your device and try again."
            default: "\(biometryName) is unavailable. Open VaultKeep and check \(biometryName) in Settings."
            }
            return
        } catch {
            unlockError = message(for: error)
            return
        }
        await didUnlock()
    }

    /// Re-reads vault and biometric status from disk and triggers biometric unlock when available.
    func retryBiometricUnlock() async {
        guard !isWorking else { return }
        try? session.reloadFromDisk()
        unlockError = nil
        if canUseBiometrics {
            await unlockWithBiometrics()
        }
    }

    private func message(for error: any Error) -> String {
        switch error {
        case VaultError.wrongPasswordOrCorrupted:
            "Couldn't unlock the vault with \(biometryName). Open VaultKeep and re-enable \(biometryName) in Settings."
        case VaultSession.SessionError.noVault:
            "There is no vault yet. Create one in the VaultKeep app."
        default:
            "Couldn't unlock the vault: \(error.localizedDescription)"
        }
    }

    private func didUnlock() async {
        switch mode {
        case .credential(let request):
            provide(request)
        case .configuration:
            // Fill the system's suggestion list now instead of waiting for the next save in the app.
            guard !finished, !isFinishing else { return }
            isFinishing = true
            if let vault = session.vault { _ = try? await AutoFillIdentities.rebuild(from: vault.credentials) }
            finishConfiguration()
        default:
            break
        }
    }

    // MARK: Lists

    /// Logins matching any of `sites` (in site order, best match first), then every other login, both filtered
    /// by `query` and `include`.
    func sections(sites: [String], query: String,
                  include: (Credential) -> Bool = { _ in true }) -> (matches: [Credential], others: [Credential]) {
        guard let vault = session.vault else { return ([], []) }
        var seen = Set<UUID>()
        var matches: [Credential] = []
        for site in sites {
            for c in vault.credentials(matching: site) where include(c) && seen.insert(c.id).inserted {
                matches.append(c)
            }
        }
        let others = vault.credentials.filter { !seen.contains($0.id) && include($0) }
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return (matches, others) }
        let found = { (c: Credential) in
            c.title.value.localizedStandardContains(needle) || c.username.value.localizedStandardContains(needle)
                || c.urls.value.contains { $0.localizedStandardContains(needle) }
        }
        return (matches.filter(found), others.filter(found))
    }

    // MARK: Completing requests

    func fillPassword(_ credential: Credential, sites: [String]) async {
        guard !finished, !isFinishing else { return }
        isFinishing = true
        await learnIfNeeded(credential, sites: sites)
        complete(password: credential)
    }

    func fillOneTimeCode(_ credential: Credential, sites: [String]) async {
        guard let totp = TOTP(credential.totpSecret.value) else { return cancel(.credentialIdentityNotFound) }
        guard !finished, !isFinishing else { return }
        isFinishing = true
        await learnIfNeeded(credential, sites: sites)
        complete(oneTimeCode: totp)
    }

    /// Answers a request for a credential the user picked from a system suggestion. Requires an unlocked vault.
    func provide(_ request: any ASCredentialRequest) {
        guard let vault = session.vault else { return cancel(.userInteractionRequired) }
        guard let id = request.credentialIdentity.recordIdentifier.flatMap(UUID.init(uuidString:)),
              let credential = vault[id]
        else { return cancel(.credentialIdentityNotFound) }
        switch request.type {
        case .password:
            complete(password: credential)
        case .oneTimeCode:
            guard let totp = TOTP(credential.totpSecret.value) else { return cancel(.credentialIdentityNotFound) }
            complete(oneTimeCode: totp)
        case .passkeyAssertion, .passkeyRegistration:
            cancel(.failed)
        @unknown default:
            cancel(.failed)
        }
    }

    func finishConfiguration() {
        finish { $0.completeExtensionConfigurationRequest() }
    }

    func cancel(_ code: ASExtensionError.Code = .userCanceled) {
        finish { $0.cancelRequest(withError: NSError(domain: ASExtensionErrorDomain, code: code.rawValue)) }
    }

    /// Every answer goes through here, so a request is completed or cancelled at most once.
    private func finish(_ answer: (ASCredentialProviderExtensionContext) -> Void) {
        guard !finished, let context else { return }
        finished = true
        isFinishing = false
        answer(context)
    }

    private func complete(password credential: Credential) {
        let selected = ASPasswordCredential(user: credential.username.value, password: credential.password.value)
        finish { $0.completeRequest(withSelectedCredential: selected, completionHandler: nil) }
    }

    private func complete(oneTimeCode totp: TOTP) {
        let code = ASOneTimeCodeCredential(code: totp.code())
        finish { $0.completeOneTimeCodeRequest(using: code, completionHandler: nil) }
    }

    /// Self-learning AutoFill: a login picked from "All logins" gets the requesting site, so it is suggested there
    /// next time. Picks up the app's latest writes first so the save does not drop them, then republishes the
    /// identities before the request completes. Failures only cost the suggestion, never the fill.
    private func learnIfNeeded(_ credential: Credential, sites: [String]) async {
        guard let site = sites.first,
              !credential.urls.value.contains(where: { saved in
                  sites.contains { URLMatcher.match(saved: saved, requested: $0) != nil }
              })
        else { return }
        do {
            try session.reloadFromDisk()
            try session.learn(url: site, for: credential.id)
        } catch {
            return
        }
        if let vault = session.vault { _ = try? await AutoFillIdentities.rebuild(from: vault.credentials) }
    }

    /// The login a save would update instead of adding: same username on an overlapping site.
    func existingLogin(for draft: SavePasswordDraft) -> Credential? {
        session.vault?.duplicates(of: draft.credentialDraft).first
    }

    #if os(iOS)
    func insert(_ text: String) {
        finish { $0.completeRequest(withTextToInsert: text, completionHandler: nil) }
    }
    #endif

    #if os(iOS) && compiler(>=6.2.3)
    /// Saves the login the system captured: updates an existing login with the same username on an overlapping
    /// site (preserving edited title/username and avoiding HTTP downgrades), otherwise adds a new login.
    func savePassword(_ draft: SavePasswordDraft, userEdited: Bool = false) {
        guard #available(iOS 26.2, *) else { return cancel(.failed) }
        guard !finished, !isFinishing else { return }
        guard session.vault != nil else { return cancel(.userInteractionRequired) }
        do {
            try session.reloadFromDisk()
            if let existing = existingLogin(for: draft) {
                try session.update(existing.id, to: draft.updating(existing, userEditedTitle: userEdited))
            } else {
                try session.add(draft.credentialDraft)
            }
        } catch {
            return cancel(.failed)
        }
        isFinishing = true
        let credentials = session.vault?.credentials ?? []
        Task {
            _ = try? await AutoFillIdentities.rebuild(from: credentials)
            self.finish { $0.completeSavePasswordRequest(completionHandler: nil) }
        }
    }

    func completeGenerated(_ passwords: [GeneratedPassword]) {
        guard #available(iOS 26.2, *) else { return cancel(.failed) }
        let results = passwords.map { password in
            let kind: ASGeneratedPassword.Kind = switch password.kind {
            case .strong: .strong
            case .alphanumeric: .alphanumeric
            case .passphrase: .passphrase
            }
            return ASGeneratedPassword(kind: kind, value: password.value)
        }
        finish { $0.completeGeneratePasswordRequest(results: results, completionHandler: nil) }
    }
    #endif
}

/// A password suggestion for a generate-passwords request, independent of the iOS 26.2 `ASGeneratedPassword`.
struct GeneratedPassword: Hashable {
    enum Kind: Hashable { case strong, alphanumeric, passphrase }
    var kind: Kind
    var value: String

    var label: String {
        switch kind {
        case .strong: "Strong"
        case .alphanumeric: "No symbols"
        case .passphrase: "Passphrase"
        }
    }

    /// Strong, alphanumeric and passphrase suggestions; only a rule-conforming strong password when the site
    /// publishes password rules, since the other kinds could break them. Nil when the rules admit no password.
    static func suggestions(rules: String?) -> [GeneratedPassword]? {
        do {
            if let rules, !rules.isEmpty {
                return [GeneratedPassword(kind: .strong,
                                          value: try PasswordGenerator.password(PasswordRules(parsing: rules).options()))]
            }
            return [
                GeneratedPassword(kind: .strong, value: try PasswordGenerator.password(PasswordOptions())),
                GeneratedPassword(kind: .alphanumeric,
                                  value: try PasswordGenerator.password(PasswordOptions(symbols: false))),
                GeneratedPassword(kind: .passphrase,
                                  value: try PasswordGenerator.passphrase(PassphraseOptions(capitalize: true,
                                                                                            includeDigit: true))),
            ]
        } catch {
            return nil
        }
    }
}
