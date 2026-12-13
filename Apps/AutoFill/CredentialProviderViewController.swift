import AuthenticationServices
import SwiftUI
import VaultCore
import VaultPlatform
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

    /// Passkeys are not offered (the extension does not declare `ProvidesPasskeys`), so this is the password list.
    public override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier],
                                               requestParameters: ASPasskeyCredentialRequestParameters) {
        show(.passwords(sites: Self.sites(serviceIdentifiers)))
    }

    public override func prepareOneTimeCodeCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        show(.oneTimeCodes(sites: Self.sites(serviceIdentifiers)))
    }

    // MARK: Chosen identity

    /// Fills silently only while this process still holds an unlocked vault; otherwise the system asks again
    /// through `prepareInterfaceToProvideCredential(for:)`.
    public override func provideCredentialWithoutUserInteraction(for credentialRequest: any ASCredentialRequest) {
        show(.credential(credentialRequest))
        model.provide(credentialRequest)
    }

    public override func prepareInterfaceToProvideCredential(for credentialRequest: any ASCredentialRequest) {
        show(.credential(credentialRequest))
        if model.session.vault != nil { model.provide(credentialRequest) }
    }

    // MARK: Credential updates

    /// Handles system reports that a relying party no longer uses a password for `(domain, userName)`.
    /// Runs silently in the background without UI, biometrics, Argon2, or vault modification.
    public override func reportUnusedPasswordCredential(forDomain domain: String, userName: String) {
        Task(priority: .utility) {
            await UnusedCredentialStore.shared.recordUnused(domain: domain, username: userName)
            _ = try? await AutoFillIdentities.removePasswordIdentities(forDomain: domain, userName: userName)
        }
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
        guard let passwords = GeneratedPassword.suggestions(
            primaryRules: generatePasswordsRequest.passwordFieldPasswordRules,
            quirksRules: generatePasswordsRequest.passwordRulesFromQuirks
        ) else { return model.cancel(.failed) }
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
        if let effective = PasswordRules.effectiveRuleText(primary: request.passwordFieldPasswordRules,
                                                           fallback: request.passwordRulesFromQuirks) {
            return effective
        }
        let primary = request.passwordFieldPasswordRules?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let primary, !primary.isEmpty { return request.passwordFieldPasswordRules }
        let quirks = request.passwordRulesFromQuirks?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let quirks, !quirks.isEmpty { return request.passwordRulesFromQuirks }
        return nil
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
