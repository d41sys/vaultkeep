import AuthenticationServices
import SwiftUI
import VaultCore
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Principal class of the AutoFill extension on iOS and macOS. The system calls one `prepare…` / `provide…` method
/// per request; each sets the model's mode, and the SwiftUI interface (hosted in `viewDidLoad` / `loadView`)
/// unlocks the vault and completes the request through `extensionContext`.
public final class CredentialProviderViewController: ASCredentialProviderViewController {
    private let model = AutoFillModel()

    #if os(iOS)
    public override func viewDidLoad() {
        super.viewDidLoad()
        model.controller = self
        let host = UIHostingController(rootView: AutoFillRootView(model: model))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        model.session.lock()
    }
    #else
    /// No nib: the view is the SwiftUI hierarchy.
    public override func loadView() {
        model.controller = self
        let host = NSHostingController(rootView: AutoFillRootView(model: model))
        addChild(host)
        view = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 540))
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.width, .height]
        view.addSubview(host.view)
        preferredContentSize = view.frame.size
    }

    public override func viewDidDisappear() {
        super.viewDidDisappear()
        model.session.lock()
    }
    #endif

    // MARK: Credential lists

    public override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        show(.passwords(sites: Self.sites(serviceIdentifiers)))
    }

    /// Lists matching passkeys (filtered by RP ID and allowedCredentials) alongside saved passwords.
    /// Locks any cached session first so signing a passkey assertion always requires fresh biometric UV=1.
    public override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier],
                                               requestParameters: ASPasskeyCredentialRequestParameters) {
        model.session.lock()
        show(.passkeysAndPasswords(sites: Self.sites(serviceIdentifiers), parameters: requestParameters))
    }

    public override func prepareOneTimeCodeCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        show(.oneTimeCodes(sites: Self.sites(serviceIdentifiers)))
    }

    // MARK: Chosen identity

    /// Fills passwords/OTPs silently only while this process still holds an unlocked vault.
    /// Passkey assertions ALWAYS require fresh biometric verification (UV=1) via interactive UI.
    public override func provideCredentialWithoutUserInteraction(for credentialRequest: any ASCredentialRequest) {
        if credentialRequest.type == .passkeyAssertion || credentialRequest.type == .passkeyRegistration {
            show(.credential(credentialRequest))
            model.cancel(.userInteractionRequired)
            return
        }
        show(.credential(credentialRequest))
        model.provide(credentialRequest)
    }

    public override func prepareInterfaceToProvideCredential(for credentialRequest: any ASCredentialRequest) {
        if credentialRequest.type == .passkeyAssertion {
            // Require fresh biometric unlock (UV=1); never silently sign from a cached unlocked session.
            model.session.lock()
            show(.credential(credentialRequest))
            return
        }
        show(.credential(credentialRequest))
        if model.session.vault != nil { model.provide(credentialRequest) }
    }

    // MARK: Passkey registration

    public override func prepareInterface(forPasskeyRegistration registrationRequest: any ASCredentialRequest) {
        guard let passkeyRequest = registrationRequest as? ASPasskeyCredentialRequest else {
            show(.credential(registrationRequest))
            model.cancel(.failed)
            return
        }
        let algorithms = passkeyRequest.supportedAlgorithms
        if !algorithms.isEmpty && !algorithms.contains(.ES256) {
            show(.passkeyRegistration(passkeyRequest))
            model.cancel(.failed)
            return
        }
        // Require fresh biometric unlock (UV=1) before checking excluded credentials and creating a passkey.
        model.session.lock()
        show(.passkeyRegistration(passkeyRequest))
    }

    /// Background passkey registration is disabled so UV=1 is never forged without user verification.
    public override func performWithoutUserInteractionIfPossible(passkeyRegistration: ASPasskeyCredentialRequest) {
        show(.passkeyRegistration(passkeyRegistration))
        model.cancel(.failed)
    }

    // MARK: Configuration and text

    public override func prepareInterfaceForExtensionConfiguration() {
        show(.configuration)
    }

    #if os(iOS)
    public override func prepareInterfaceForUserChoosingTextToInsert() {
        show(.textToInsert)
    }
    #endif

    // MARK: Save and generate (iOS 26.2; unavailable on macOS)

    #if os(iOS) && compiler(>=6.2.3)
    @available(iOS 26.2, *)
    public override func performWithoutUserInteractionIfPossible(savePasswordRequest: ASSavePasswordRequest) {
        let draft = Self.draft(savePasswordRequest)
        show(.savePassword(draft))
        model.savePassword(draft)
    }

    @available(iOS 26.2, *)
    public override func prepareInterface(for savePasswordRequest: ASSavePasswordRequest) {
        show(.savePassword(Self.draft(savePasswordRequest)))
    }

    @available(iOS 26.2, *)
    public override func performWithoutUserInteraction(generatePasswordsRequest: ASGeneratePasswordsRequest) {
        let rules = Self.rules(generatePasswordsRequest)
        show(.generatePasswords(site: generatePasswordsRequest.serviceIdentifier.identifier, rules: rules))
        guard let passwords = GeneratedPassword.suggestions(rules: rules) else { return model.cancel(.failed) }
        model.completeGenerated(passwords)
    }

    @available(iOS 26.2, *)
    public override func prepareInterface(for generatePasswordsRequest: ASGeneratePasswordsRequest) {
        show(.generatePasswords(site: generatePasswordsRequest.serviceIdentifier.identifier,
                                rules: Self.rules(generatePasswordsRequest)))
    }

    @available(iOS 26.2, *)
    private static func draft(_ request: ASSavePasswordRequest) -> SavePasswordDraft {
        let site = request.serviceIdentifier.identifier
        return SavePasswordDraft(site: site, title: request.title ?? URLMatcher.site(site)?.host ?? site,
                                 username: request.credential.user, password: request.credential.password)
    }

    @available(iOS 26.2, *)
    private static func rules(_ request: ASGeneratePasswordsRequest) -> String? {
        request.passwordFieldPasswordRules ?? request.passwordRulesFromQuirks
    }
    #endif

    // MARK: Helpers

    private func show(_ mode: AutoFillMode) {
        model.controller = self
        model.begin(mode)
    }

    /// Web domains and URLs only; app bundle identifiers cannot match saved website logins.
    private static func sites(_ identifiers: [ASCredentialServiceIdentifier]) -> [String] {
        identifiers.filter { $0.type == .domain || $0.type == .URL }.map(\.identifier)
    }
}
