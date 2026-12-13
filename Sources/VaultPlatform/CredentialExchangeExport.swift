import AuthenticationServices
import Foundation
import VaultCore
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Exports credentials to another credential manager through the FIDO Credential Exchange flow (iOS / macOS 26).
///
/// The payload is constructed in memory from `CredentialExchangeExportPayload` and handed directly to
/// `ASCredentialExportManager`. Nothing is written to disk or the clipboard.
@available(iOS 26.0, macOS 26.0, *)
public enum CredentialExchangeExport {
    public enum Failure: Error, Equatable, LocalizedError, Sendable {
        case emptyVault
        case missingPresentationAnchor
        case unsupportedFormatVersion(String)

        public var errorDescription: String? {
            switch self {
            case .emptyVault:
                "There are no logins to export."
            case .missingPresentationAnchor:
                "No active window is available to present the Credential Exchange sheet."
            case .unsupportedFormatVersion(let version):
                "The receiving app requested an unsupported Credential Exchange format (\(version))."
            }
        }
    }

    /// Presents the system Credential Exchange export flow for `payload`.
    ///
    /// Callers MUST re-verify the master password before calling this method.
    @MainActor
    public static func export(
        _ payload: CredentialExchangeExportPayload,
        presentationAnchor: ASPresentationAnchor? = nil
    ) async throws {
        guard !payload.account.items.isEmpty else {
            throw Failure.emptyVault
        }
        guard let anchor = presentationAnchor ?? currentPresentationAnchor() else {
            throw Failure.missingPresentationAnchor
        }

        let manager = ASCredentialExportManager(presentationAnchor: anchor)
        let options = try await manager.requestExport(for: nil)
        guard options.formatVersion == .v1 else {
            throw Failure.unsupportedFormatVersion(options.formatVersion.rawValue)
        }

        let exportedData = makeExportData(from: payload)
        try await manager.exportCredentials(exportedData)
    }

    /// Bridges the pure `VaultCore` intermediate payload into `ASExportedCredentialData` (OS 26.0 baseline APIs).
    public static func makeExportData(from payload: CredentialExchangeExportPayload) -> ASExportedCredentialData {
        let items = payload.account.items.map(makeItem(from:))
        let account = ASImportableAccount(
            id: payload.account.id,
            userName: payload.account.userName,
            email: payload.account.email,
            fullName: payload.account.fullName,
            collections: [],
            items: items
        )
        return ASExportedCredentialData(
            accounts: [account],
            formatVersion: .v1,
            exporterRelyingPartyIdentifier: payload.exporterRelyingPartyIdentifier,
            exporterDisplayName: payload.exporterDisplayName,
            timestamp: payload.timestamp
        )
    }

    /// Resolves the best visible window for presenting `ASCredentialExportManager`, without force-unwrapping.
    @MainActor
    public static func currentPresentationAnchor() -> ASPresentationAnchor? {
        #if os(macOS)
        return NSApp.keyWindow
            ?? NSApp.mainWindow
            ?? NSApp.windows.first(where: { $0.isVisible })
        #elseif canImport(UIKit)
        let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = windowScenes.first(where: { $0.activationState == .foregroundActive })
            ?? windowScenes.first(where: { $0.activationState == .foregroundInactive })
            ?? windowScenes.first
        return activeScene?.windows.first(where: \.isKeyWindow)
            ?? activeScene?.windows.first(where: { !$0.isHidden })
        #else
        return nil
        #endif
    }

    // MARK: Mapping

    private static func makeItem(from item: CredentialExchangeExportPayload.Item) -> ASImportableItem {
        let scope = item.urls.isEmpty ? nil : ASImportableCredentialScope(urls: item.urls)
        let credentials = item.credentials.map(makeCredential(from:))
        // Explicitly invoke the OS 26.0 baseline overload with non-optional `created` and `lastModified`.
        return ASImportableItem(
            id: item.id,
            created: item.created,
            lastModified: item.lastModified,
            title: item.title,
            subtitle: item.subtitle,
            favorite: item.favorite,
            scope: scope,
            credentials: credentials,
            tags: item.tags
        )
    }

    private static func makeCredential(from entry: CredentialExchangeExportPayload.CredentialEntry) -> ASImportableCredential {
        switch entry {
        case .basicAuthentication(let username, let password):
            let userField = username.map {
                ASImportableEditableField(id: nil, fieldType: .string, value: $0, label: "Username")
            }
            let passwordField = password.map {
                ASImportableEditableField(id: nil, fieldType: .concealedString, value: $0, label: "Password")
            }
            return .basicAuthentication(ASImportableCredential.BasicAuthentication(
                userName: userField,
                password: passwordField
            ))

        case .totp(let totp):
            let algorithm: ASImportableCredential.TOTP.Algorithm = switch totp.algorithm {
            case .sha1: .sha1
            case .sha256: .sha256
            case .sha512: .sha512
            }
            return .totp(ASImportableCredential.TOTP(
                secret: totp.secret,
                period: totp.period,
                digits: totp.digits,
                userName: totp.userName,
                algorithm: algorithm,
                issuer: totp.issuer
            ))

        case .note(let content):
            return .note(ASImportableCredential.Note(
                content: ASImportableEditableField(id: nil, fieldType: .string, value: content, label: "Notes")
            ))

        case .customFields(let fields):
            let editableFields = fields.map { field in
                ASImportableEditableField(
                    id: nil,
                    fieldType: field.isConcealed ? .concealedString : .string,
                    value: field.value,
                    label: field.label
                )
            }
            return .customFields(ASImportableCredential.CustomFields(
                id: nil,
                label: "Custom Fields",
                fields: editableFields
            ))
        }
    }
}
