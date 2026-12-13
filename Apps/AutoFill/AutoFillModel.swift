import AuthenticationServices
import Foundation
import Observation
import VaultCore
import VaultPlatform

/// The extension's one vault session, shared by every view controller the system creates in this process.
/// Reads the same Info.plist keys as the app's `AppConfiguration.fromBundle()` so both open one vault file and one
/// biometric key. It never publishes AutoFill identities asynchronously on save: `AutoFillModel` republishes them
/// explicitly before finishing a request, because a fire-and-forget publish can be cut off when the system suspends
/// the extension. AutoFill is strictly biometry-only and never runs Argon2.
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
    /// Pick a passkey for `parameters` or fall back to a saved password for `sites`.
    case passkeysAndPasswords(sites: [String], parameters: ASPasskeyCredentialRequestParameters)
    case oneTimeCodes(sites: [String])
    /// Unlock, then return the credential the user already chose in the QuickType bar or password menu.
    case credential(any ASCredentialRequest)
    /// Unlock with fresh biometrics, confirm, and create a new passkey.
    case passkeyRegistration(ASPasskeyCredentialRequest)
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

    // MARK: Unlock (biometry-only)

    func unlockWithBiometrics() async {
        guard !isWorking, case .locked = session.state else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            try await session.unlockWithBiometrics(reason: biometricReason)
            unlockError = nil
        } catch let error as BiometricError {
            unlockError = switch error {
            case .cancelled, .userFallback: nil
            case .keyInvalidated: "\(biometryName) changed since it was set up. Open VaultKeep to re-enable \(biometryName)."
            case .lockout: "\(biometryName) is locked. Unlock your device and try again."
            default: "\(biometryName) is unavailable. Open VaultKeep to check your unlock settings."
            }
            return
        } catch {
            unlockError = message(for: error)
            return
        }
        await didUnlock()
    }

    private var biometricReason: String {
        switch mode {
        case .passkeyRegistration:
            "Authenticate to create a passkey in VaultKeep"
        case .passkeysAndPasswords:
            "Authenticate to use your passkey or login"
        case .credential(let request) where request.type == .passkeyAssertion:
            "Authenticate to sign in with your passkey"
        default:
            "Unlock VaultKeep to fill your login"
        }
    }

    private func message(for error: any Error) -> String {
        switch error {
        case VaultError.wrongPasswordOrCorrupted:
            "Couldn't unlock the vault. Open VaultKeep to re-enable \(biometryName)."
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
        case .passkeyRegistration(let request):
            try? session.reloadFromDisk()
            if hasExcludedCredential(for: request) {
                cancel(.matchedExcludedCredential)
            }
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

    /// Passkeys matching `parameters.relyingPartyIdentifier` and `parameters.allowedCredentials`, filtered by `query`.
    func passkeys(for parameters: ASPasskeyCredentialRequestParameters, query: String = "") -> [Credential] {
        guard let vault = session.vault else { return [] }
        let matching = vault.passkeys(forRelyingParty: parameters.relyingPartyIdentifier,
                                      allowedCredentialIDs: parameters.allowedCredentials)
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return matching }
        return matching.filter { c in
            let passkeyUser = c.passkey.value?.userName ?? ""
            return c.title.value.localizedStandardContains(needle)
                || c.username.value.localizedStandardContains(needle)
                || passkeyUser.localizedStandardContains(needle)
                || c.urls.value.contains { $0.localizedStandardContains(needle) }
        }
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

    func fillPasskey(_ credential: Credential, parameters: ASPasskeyCredentialRequestParameters) {
        guard !finished, !isFinishing else { return }
        guard let passkey = credential.passkey.value,
              passkey.relyingPartyID.lowercased() == parameters.relyingPartyIdentifier.lowercased()
        else { return cancel(.credentialIdentityNotFound) }
        if !parameters.allowedCredentials.isEmpty, !parameters.allowedCredentials.contains(passkey.credentialID) {
            return cancel(.credentialIdentityNotFound)
        }
        isFinishing = true
        do {
            let output = try WebAuthn.signAssertion(passkey: passkey, clientDataHash: parameters.clientDataHash)
            complete(passkeyAssertion: output, relyingParty: parameters.relyingPartyIdentifier)
        } catch {
            cancel(.failed)
        }
    }

    /// Creates, persists, publishes, and returns a new ES256 passkey after fresh biometric verification.
    func confirmPasskeyRegistration(_ request: ASPasskeyCredentialRequest) async {
        guard !finished, !isFinishing else { return }
        guard let identity = request.credentialIdentity as? ASPasskeyCredentialIdentity else {
            return cancel(.failed)
        }
        let algorithms = request.supportedAlgorithms
        guard algorithms.isEmpty || algorithms.contains(.ES256) else {
            return cancel(.failed)
        }
        guard session.vault != nil else { return cancel(.userInteractionRequired) }
        isFinishing = true
        do {
            try session.reloadFromDisk()
            if hasExcludedCredential(for: request) {
                cancel(.matchedExcludedCredential)
                return
            }
            let created = try WebAuthn.createPasskey(
                relyingPartyID: identity.relyingPartyIdentifier,
                userHandle: identity.userHandle,
                userName: identity.userName,
                userDisplayName: identity.userName,
                clientDataHash: request.clientDataHash
            )
            let draft = CredentialDraft(
                title: identity.relyingPartyIdentifier,
                urls: ["https://\(identity.relyingPartyIdentifier)"],
                username: identity.userName,
                passkey: created.credential
            )
            try session.add(draft)
            if let vault = session.vault {
                _ = try? await AutoFillIdentities.rebuild(from: vault.credentials)
            }
            let credential = ASPasskeyRegistrationCredential(
                relyingParty: identity.relyingPartyIdentifier,
                clientDataHash: request.clientDataHash,
                credentialID: created.output.credentialID,
                attestationObject: created.output.attestationObject
            )
            finish { $0.completeRegistrationRequest(using: credential, completionHandler: nil) }
        } catch {
            cancel(.failed)
        }
    }

    /// Answers a request for a credential the user picked from a system suggestion. Requires an unlocked vault.
    func provide(_ request: any ASCredentialRequest) {
        guard let vault = session.vault else { return cancel(.userInteractionRequired) }
        switch request.type {
        case .password:
            guard let id = request.credentialIdentity.recordIdentifier.flatMap(UUID.init(uuidString:)),
                  let credential = vault[id]
            else { return cancel(.credentialIdentityNotFound) }
            complete(password: credential)
        case .oneTimeCode:
            guard let id = request.credentialIdentity.recordIdentifier.flatMap(UUID.init(uuidString:)),
                  let credential = vault[id],
                  let totp = TOTP(credential.totpSecret.value)
            else { return cancel(.credentialIdentityNotFound) }
            complete(oneTimeCode: totp)
        case .passkeyAssertion:
            guard let passkeyRequest = request as? ASPasskeyCredentialRequest,
                  let identity = passkeyRequest.credentialIdentity as? ASPasskeyCredentialIdentity
            else { return cancel(.failed) }
            try? session.reloadFromDisk()
            guard let latestVault = session.vault else { return cancel(.userInteractionRequired) }
            let byRecord = identity.recordIdentifier
                .flatMap(UUID.init(uuidString:))
                .flatMap { latestVault[$0] }
                .flatMap { c -> PasskeyCredential? in
                    guard let pk = c.passkey.value,
                          pk.credentialID == identity.credentialID,
                          pk.relyingPartyID.lowercased() == identity.relyingPartyIdentifier.lowercased()
                    else { return nil }
                    return pk
                }
            let passkey = byRecord
                ?? latestVault.passkey(credentialID: identity.credentialID,
                                       relyingPartyID: identity.relyingPartyIdentifier)?.passkey.value
            guard let passkey else { return cancel(.credentialIdentityNotFound) }
            do {
                let output = try WebAuthn.signAssertion(passkey: passkey, clientDataHash: passkeyRequest.clientDataHash)
                complete(passkeyAssertion: output, relyingParty: identity.relyingPartyIdentifier)
            } catch {
                cancel(.failed)
            }
        case .passkeyRegistration:
            cancel(.failed)
        @unknown default:
            cancel(.failed)
        }
    }

    private func hasExcludedCredential(for request: ASPasskeyCredentialRequest) -> Bool {
        guard let vault = session.vault,
              let identity = request.credentialIdentity as? ASPasskeyCredentialIdentity,
              let excluded = request.excludedCredentials,
              !excluded.isEmpty
        else { return false }
        let excludedIDs = Set(excluded.map(\.credentialID))
        return vault.passkeys(forRelyingParty: identity.relyingPartyIdentifier).contains { credential in
            credential.passkey.value.map { excludedIDs.contains($0.credentialID) } ?? false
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

    private func complete(passkeyAssertion output: WebAuthn.AssertionOutput, relyingParty: String) {
        let credential = ASPasskeyAssertionCredential(
            userHandle: output.userHandle,
            relyingParty: relyingParty,
            signature: output.signature,
            clientDataHash: output.clientDataHash,
            authenticatorData: output.authenticatorData,
            credentialID: output.credentialID
        )
        finish { $0.completeAssertionRequest(using: credential, completionHandler: nil) }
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
    /// Saves the login the system captured: updates the password of an existing login with the same username on
    /// the site, otherwise adds a new login.
    func savePassword(_ draft: SavePasswordDraft) {
        guard #available(iOS 26.2, *) else { return cancel(.failed) }
        guard !finished, !isFinishing else { return }
        guard session.vault != nil else { return cancel(.userInteractionRequired) }
        do {
            try session.reloadFromDisk()
            if let existing = existingLogin(for: draft) {
                var updated = CredentialDraft(existing)
                updated.password = draft.password
                try session.update(existing.id, to: updated)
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
