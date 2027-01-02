import AuthenticationServices
import Foundation
import Observation
import VaultCore
import VaultPlatform

/// The extension's one vault session, shared by every view controller the system creates in this process.
/// Reads the same Info.plist keys as the app's `AppConfiguration.fromBundle()` so both open one vault file and one
/// biometric key. It never publishes AutoFill identities on save: `AutoFillModel` republishes them itself after it
/// writes (a learned URL, or a login the system captured), before finishing the request, because a fire-and-forget
/// publish can be cut off when the system suspends the extension.
@MainActor
enum ExtensionSession {
    static let shared: VaultSession = {
        let bundle = Bundle.main
        let keychain = (bundle.object(forInfoDictionaryKey: "VaultKeepKeychainGroup") as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
        let group = VaultSession.appGroup(in: bundle)
        return VaultSession(store: VaultStore(directory: VaultSession.vaultDirectory(appGroup: group)),
                            biometrics: BiometricKeyStore(accessGroup: keychain),
                            publishesAutoFillIdentities: false)
    }()
}

/// What the system asked the extension to do.
enum AutoFillMode {
    /// Pick a login; `sites` are the requesting URLs, or else domains, most specific first.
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
}

@MainActor
@Observable
final class AutoFillModel {
    private(set) var mode: AutoFillMode = .passwords(sites: [])
    private(set) var isWorking = false
    private(set) var unlockError: String?
    /// The captured login could not be written. The screen stays, so that the password can still be copied from it.
    private(set) var saveError: String?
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
        saveError = nil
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
            case .keyInvalidated: "\(biometryName) changed since it was set up. Unlock with your master password."
            case .lockout: "\(biometryName) is locked. Unlock with your master password."
            default: "\(biometryName) is unavailable. Unlock with your master password."
            }
            return
        } catch {
            unlockError = message(for: error)
            return
        }
        await didUnlock()
    }

    /// Runs Argon2 with the vault's stored parameters (32 MiB for the standard KDF), which fits the extension's
    /// memory limit. Only ever called when the user types the master password; biometrics never derive a key.
    func unlock(password: String) async {
        guard !isWorking, !password.isEmpty, case .locked = session.state else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            try await session.unlock(password: password)
            unlockError = nil
        } catch {
            unlockError = message(for: error)
            return
        }
        await didUnlock()
    }

    private func message(for error: any Error) -> String {
        switch error {
        case VaultError.wrongPasswordOrCorrupted: "Wrong master password, or the file is damaged."
        case VaultError.damaged, VaultError.unsupportedKDF:
            "The vault file is damaged. Open the VaultKeep app to recover it."
        case VaultSession.SessionError.unreachable: "VaultKeep cannot reach its folder. Open the VaultKeep app."
        case VaultSession.SessionError.noVault: "There is no vault yet. Create one in the VaultKeep app."
        case VaultSession.SessionError.locked: "The vault was locked. Unlock it again."
        default: "Couldn't unlock the vault: \(error.localizedDescription)"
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

    /// `UnlockedVault.logins(offeredOn:)`, filtered by `query` and `include`. `leftOut` says whether a login that passes
    /// both is missing because the page is plain http.
    func sections(sites: [String], query: String,
                  include: (Credential) -> Bool = { _ in true })
        -> (matches: [Credential], others: [Credential], leftOut: Bool) {
        guard let vault = session.vault else { return ([], [], false) }
        let offered = vault.logins(offeredOn: sites)
        let matches = offered.matching.filter(include), others = offered.others.filter(include)
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return (matches, others, offered.leftOut.contains(where: include)) }
        let found = { (c: Credential) in
            c.title.value.localizedStandardContains(needle) || c.username.value.localizedStandardContains(needle)
                || c.urls.value.contains { $0.localizedStandardContains(needle) }
        }
        return (matches.filter(found), others.filter(found), offered.leftOut.contains { include($0) && found($0) })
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
              let credential = vault.login(id, suggestedFor: request.credentialIdentity.serviceIdentifier.identifier)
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
              !sites.contains(where: credential.fills(on:))
        else { return }
        do {
            try session.reloadFromDisk()
            try session.learn(url: site, for: credential.id)
        } catch {
            return
        }
        guard session.failedSave == nil else { return }
        if let vault = session.vault { _ = try? await AutoFillIdentities.rebuild(from: vault.credentials) }
    }

    /// The logins a save may be a change to, and the one of them that needs no choice by the user.
    func existingLogins(for draft: SavePasswordDraft) -> (all: [Credential], only: Credential?) {
        let login = draft.credentialDraft
        let all = session.vault?.logins(changedBy: login, on: draft.site) ?? []
        return (all, all.onlyLogin(for: login, on: draft.site))
    }

    #if os(iOS)
    func insert(_ text: String) {
        finish { $0.completeRequest(withTextToInsert: text, completionHandler: nil) }
    }
    #endif

    #if os(iOS) && compiler(>=6.2.3)
    /// Saves the login the system captured without a screen, unless the user has to unlock the vault or choose the
    /// login it changes.
    func savePasswordWithoutAsking(_ draft: SavePasswordDraft) {
        guard session.vault != nil else { return cancel(.userInteractionRequired) }
        do { try session.reloadFromDisk() } catch { return cancel(.failed) }
        let existing = existingLogins(for: draft)
        guard existing.all.isEmpty || existing.only != nil else { return cancel(.userInteractionRequired) }
        savePassword(draft, updating: existing.only?.id, isAsked: false)
    }

    /// Saves the login the system captured: as the new password of the login `id`, or as a new login.
    func savePassword(_ draft: SavePasswordDraft, updating id: UUID?, isAsked: Bool = true) {
        guard #available(iOS 26.2, *) else { return cancel(.failed) }
        guard !finished, !isFinishing else { return }
        guard session.vault != nil else { return cancel(.userInteractionRequired) }
        do {
            try session.reloadFromDisk()
            if let id {
                guard let existing = session.vault?[id] else { return cancel(.failed) }
                var updated = CredentialDraft(existing)
                updated.password = draft.password
                updated.archived = false
                try session.update(existing.id, to: updated)
            } else {
                try session.add(draft.credentialDraft)
            }
            // This process ends with the request, so a change that is not on disk now is as good as lost.
            if let failure = session.failedSave { throw failure.error }
        } catch {
            // Without a screen nothing can be said here: the system then shows one.
            guard isAsked else { return cancel(.userInteractionRequired) }
            saveError = "Couldn't save the login: \(error.localizedDescription) Copy the password before you close this."
            return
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
