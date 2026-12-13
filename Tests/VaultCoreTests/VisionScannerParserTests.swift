import Foundation
import Testing
import VaultCore

@Suite struct VisionScannerParserTests {
    private static let sampleSecret = "JBSWY3DPEHPK3PXP"

    @Test func extractTOTPDecodesIssuerAndAccountCleanly() throws {
        let uri = "otpauth://totp/GitHub:alice%40example.com?secret=\(Self.sampleSecret)&issuer=GitHub&digits=6&period=30"
        let scanned = try #require(PasteParser.extractTOTP(from: ["https://github.com", uri]))
        #expect(scanned == ScannedTOTP(uri: uri, issuer: "GitHub", account: "alice@example.com"))

        // Percent-encoded colon in label and missing query issuer.
        let labelOnly = "otpauth://totp/Acme%20Corp%3Abob%40acme.example?secret=\(Self.sampleSecret)"
        let scannedLabelOnly = try #require(PasteParser.extractTOTP(from: [labelOnly]))
        #expect(scannedLabelOnly == ScannedTOTP(uri: labelOnly, issuer: "Acme Corp", account: "bob@acme.example"))

        // Empty query issuer falls back to label issuer.
        let emptyQueryIssuer = "otpauth://totp/CloudHost:dev@cloud.example?secret=\(Self.sampleSecret)&issuer="
        let scannedFallback = try #require(PasteParser.extractTOTP(from: [emptyQueryIssuer]))
        #expect(scannedFallback == ScannedTOTP(uri: emptyQueryIssuer, issuer: "CloudHost", account: "dev@cloud.example"))

        // Account-only path with issuer query param.
        let accountOnlyPath = "otpauth://totp/alice@example.com?secret=\(Self.sampleSecret)&issuer=Example"
        let scannedAccountOnly = try #require(PasteParser.extractTOTP(from: [accountOnlyPath]))
        #expect(scannedAccountOnly == ScannedTOTP(uri: accountOnlyPath, issuer: "Example", account: "alice@example.com"))

        // Path identical to query issuer does not duplicate issuer into account.
        let issuerOnlyPath = "otpauth://totp/VaultKeep?secret=\(Self.sampleSecret)&issuer=VaultKeep"
        let scannedIssuerOnly = try #require(PasteParser.extractTOTP(from: [issuerOnlyPath]))
        #expect(scannedIssuerOnly == ScannedTOTP(uri: issuerOnlyPath, issuer: "VaultKeep", account: nil))
    }

    @Test func extractTOTPAcceptsValidSteamAndRejectsEmptySecrets() throws {
        // Rejects empty-secret steam:// and otpauth:// payloads (critical guard!).
        #expect(PasteParser.extractTOTP(from: ["steam://"]) == nil)
        #expect(PasteParser.extractTOTP(from: ["steam://   "]) == nil)
        #expect(PasteParser.extractTOTP(from: ["otpauth://totp/Example:alice?secret="]) == nil)
        #expect(PasteParser.extractTOTP(from: ["otpauth://totp/Example:alice?secret=   &issuer=Example"]) == nil)

        // Rejects non-TOTP schemes and bare Base32 strings (avoids false positives on non-TOTP QR codes).
        #expect(PasteParser.extractTOTP(from: ["otpauth://hotp/Example:alice?secret=\(Self.sampleSecret)"]) == nil)
        #expect(PasteParser.extractTOTP(from: [Self.sampleSecret]) == nil)
        #expect(PasteParser.extractTOTP(from: ["https://example.com"]) == nil)

        // Accepts valid non-empty steam:// URI.
        let steamURI = "steam://\(Self.sampleSecret)"
        let scanned = try #require(PasteParser.extractTOTP(from: ["steam://", steamURI]))
        #expect(scanned == ScannedTOTP(uri: steamURI, issuer: "Steam", account: nil))
        let totp = try #require(TOTP(scanned.uri))
        #expect(!totp.secret.isEmpty)
        #expect(totp.isSteam)
    }

    @Test func pasteParserRejectsEmptySecretURIs() {
        #expect(PasteParser.parse("steam://").isEmpty)
        #expect(PasteParser.parse("otpauth://totp/Example:alice?secret=&issuer=Example").isEmpty)

        let steam = PasteParser.parse("steam://\(Self.sampleSecret)")
        #expect(steam.count == 1)
        #expect(steam[0].totpSecret == "steam://\(Self.sampleSecret)")
        #expect(steam[0].title == "Steam")
    }

    @Test func parseScannedContentCreatesDraftFromQROnly() {
        let uri = "otpauth://totp/VaultKeep:alice@example.com?secret=\(Self.sampleSecret)&issuer=VaultKeep"
        let drafts = PasteParser.parseScannedContent(
            qrPayloads: [uri],
            ocrLines: ["Scan this QR code with your authenticator app", "Next"]
        )
        #expect(drafts == [
            CredentialDraft(title: "VaultKeep", username: "alice@example.com", totpSecret: uri),
        ])
    }

    @Test func parseScannedContentMergesQRIntoOCRCredentialWithoutOverwritingUserFields() {
        let uri = "otpauth://totp/Acme:alice@acme.example?secret=\(Self.sampleSecret)&issuer=Acme"
        let ocr = [
            "Website: https://portal.acme.example",
            "Username: custom-user@acme.example",
            "Password: Correct-Horse-Battery-99!",
        ]
        let drafts = PasteParser.parseScannedContent(qrPayloads: [uri], ocrLines: ocr)
        #expect(drafts == [
            CredentialDraft(
                title: "portal.acme.example",
                urls: ["https://portal.acme.example"],
                username: "custom-user@acme.example",
                password: "Correct-Horse-Battery-99!",
                totpSecret: uri
            ),
        ])
    }

    @Test func parseScannedContentFillsMissingMetadataFromQRWhenOCRLacksTitleOrUsername() {
        let uri = "otpauth://totp/Forge:alice@forge.example?secret=\(Self.sampleSecret)&issuer=Forge"
        let ocr = ["Password: S3cure-Pass-Word!"]
        let drafts = PasteParser.parseScannedContent(qrPayloads: [uri], ocrLines: ocr)
        #expect(drafts == [
            CredentialDraft(
                title: "Forge",
                username: "alice@forge.example",
                password: "S3cure-Pass-Word!",
                totpSecret: uri
            ),
        ])
    }

    @Test func parseScannedContentHandlesNoisyOCRAndSplitLabelLines() {
        let ocr = [
            "9:41",
            "   ",
            "Website",
            "https://acme.example/login",
            "Username",
            "alice@acme.example",
            "Password",
            "Tr0ub4dor&3!",
        ]
        let drafts = PasteParser.parseScannedContent(qrPayloads: [], ocrLines: ocr)
        #expect(drafts == [
            CredentialDraft(
                title: "acme.example",
                urls: ["https://acme.example/login"],
                username: "alice@acme.example",
                password: "Tr0ub4dor&3!"
            ),
        ])
    }

    @Test func parseScannedContentUpgradesDuplicateOCRSecretWithoutDuplicatingDraft() {
        let uri = "otpauth://totp/Example:alice@example.com?secret=\(Self.sampleSecret)&issuer=Example&digits=8&period=60"
        let ocr = [
            "Email: alice@example.com",
            "Password: hunter2-password",
            "2FA: \(Self.sampleSecret)",
        ]
        let drafts = PasteParser.parseScannedContent(qrPayloads: [uri], ocrLines: ocr)
        #expect(drafts.count == 1)
        #expect(drafts[0].totpSecret == uri)
        #expect(drafts[0].title == "Example")
        #expect(drafts[0].username == "alice@example.com")
        #expect(drafts[0].password == "hunter2-password")
    }

    @Test func parseScannedContentReturnsEmptyForInvalidQRAndNoise() {
        let drafts = PasteParser.parseScannedContent(
            qrPayloads: ["steam://", "otpauth://totp/X?secret=", "https://example.com"],
            ocrLines: ["9:41", "Scan this code", "Cancel"]
        )
        #expect(drafts.isEmpty)
    }
}
