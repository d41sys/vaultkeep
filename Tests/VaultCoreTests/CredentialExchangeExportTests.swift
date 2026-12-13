import Foundation
import Testing
@testable import VaultCore

private func fastExportTestKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

@Suite struct CredentialExchangeExportTests {
    @Test func excludesTombstonedCredentials() throws {
        let vault = try UnlockedVault.create(password: "master-pass", kdf: fastExportTestKDF())
        let kept = vault.add(CredentialDraft(
            title: "Active Account",
            urls: ["https://active.example.com"],
            username: "alice",
            password: "active-password"
        ))
        let removed = vault.add(CredentialDraft(
            title: "Deleted Account",
            urls: ["https://deleted.example.com"],
            username: "bob",
            password: "deleted-secret"
        ))
        try vault.delete(removed.id)

        // Include tombstones explicitly via `changes(since: 0)` to verify the builder filters them out.
        let allRecordsIncludingTombstones = vault.changes(since: 0)
        #expect(allRecordsIncludingTombstones.count == 2)
        #expect(allRecordsIncludingTombstones.contains { $0.deleted.value })

        let payload = CredentialExchangeExportBuilder.build(
            from: allRecordsIncludingTombstones,
            vaultID: vault.vaultID
        )

        #expect(payload.account.items.count == 1)
        #expect(payload.summary.itemCount == 1)
        #expect(payload.account.items.first?.title == "Active Account")
        #expect(payload.account.items.first?.id == withUnsafeBytes(of: kept.id.uuid) { Data($0) })
    }

    @Test func ordersItemsDeterministicallyByTitleThenID() {
        var clock = HybridClock(node: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let idA = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let idB = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let idC = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!

        let cZ = Credential(id: idC, draft: CredentialDraft(title: "Zeta", username: "z"), stamp: clock.now(wallMillis: 1_700_000_000_000))
        let cDup2 = Credential(id: idB, draft: CredentialDraft(title: "Alpha", username: "a2"), stamp: clock.now(wallMillis: 1_700_000_001_000))
        let cDup1 = Credential(id: idA, draft: CredentialDraft(title: "Alpha", username: "a1"), stamp: clock.now(wallMillis: 1_700_000_002_000))

        let vaultID = UUID()
        let first = CredentialExchangeExportBuilder.build(from: [cZ, cDup2, cDup1], vaultID: vaultID)
        let second = CredentialExchangeExportBuilder.build(from: [cDup1, cZ, cDup2], vaultID: vaultID)

        #expect(first.account.items == second.account.items)
        #expect(first.account.items.map(\.title) == ["Alpha", "Alpha", "Zeta"])
        #expect(first.account.items.map(\.id) == [
            withUnsafeBytes(of: idA.uuid) { Data($0) },
            withUnsafeBytes(of: idB.uuid) { Data($0) },
            withUnsafeBytes(of: idC.uuid) { Data($0) },
        ])
    }

    @Test func validatesURLSchemesAndCountsSkippedInvalidURLs() throws {
        let vault = try UnlockedVault.create(password: "master-pass", kdf: fastExportTestKDF())
        vault.add(CredentialDraft(
            title: "Mixed URLs",
            urls: [
                "https://github.com/login",
                "http://localhost:8080/admin",
                "example.com",
                "example.com:8443/app",
                "https://github.com/login", // duplicate valid URL
                "javascript:alert(1)",
                "javascript:123",
                "file:///etc/passwd",
                "ftp://files.example.com",
                "data:text/html,<script>alert(1)</script>",
                "mailto:user@example.com",
                "tel:5551234",
                "   ",
                "not a valid url",
            ],
            username: "dev"
        ))

        let payload = CredentialExchangeExportBuilder.build(from: vault.credentials, vaultID: vault.vaultID)
        let item = try #require(payload.account.items.first)

        #expect(item.urls.map(\.absoluteString) == [
            "https://github.com/login",
            "http://localhost:8080/admin",
            "https://example.com",
            "https://example.com:8443/app",
        ])
        #expect(item.urls.allSatisfy { $0.scheme == "http" || $0.scheme == "https" })
        #expect(payload.summary.skippedInvalidURLCount == 9)
    }

    @Test func mapsStandardTOTPWithRawSecretDataAndAlgorithms() throws {
        let base32Secret = "JBSWY3DPEHPK3PXP"
        let expectedRawSecret = try #require(Base32.decode(base32Secret))
        let base32ASCIIBytes = Data(base32Secret.utf8)
        #expect(expectedRawSecret != base32ASCIIBytes)

        let vault = try UnlockedVault.create(password: "master-pass", kdf: fastExportTestKDF())
        vault.add(CredentialDraft(
            title: "SHA256 Service",
            username: "fallback@example.com",
            password: "pw",
            totpSecret: "otpauth://totp/Acme:alice@example.com?secret=\(base32Secret)&algorithm=SHA256&digits=8&period=60&issuer=Acme"
        ))
        vault.add(CredentialDraft(
            title: "Plain Base32 SHA1",
            username: "bob@example.com",
            password: "pw",
            totpSecret: base32Secret
        ))
        vault.add(CredentialDraft(
            title: "SHA512 Service",
            username: "carol@example.com",
            password: "pw",
            totpSecret: "otpauth://totp/carol@example.com?secret=\(base32Secret)&algorithm=SHA512&digits=6&period=30"
        ))

        let payload = CredentialExchangeExportBuilder.build(from: vault.credentials, vaultID: vault.vaultID)
        #expect(payload.summary.itemCount == 3)
        #expect(payload.summary.totpCount == 3)
        #expect(payload.summary.steamFallbackCount == 0)

        let byTitle = Dictionary(uniqueKeysWithValues: payload.account.items.map { ($0.title, $0) })

        let sha256Item = try #require(byTitle["SHA256 Service"])
        let sha256TOTP = try #require(sha256Item.credentials.compactMap { entry -> CredentialExchangeExportPayload.TOTPExport? in
            if case .totp(let totp) = entry { return totp }
            return nil
        }.first)
        // CRITICAL: secret MUST be raw bytes, never double-Base32-encoded ASCII.
        #expect(sha256TOTP.secret == expectedRawSecret)
        #expect(sha256TOTP.secret != base32ASCIIBytes)
        #expect(sha256TOTP.algorithm == .sha256)
        #expect(sha256TOTP.digits == 8)
        #expect(sha256TOTP.period == 60)
        #expect(sha256TOTP.issuer == "Acme")
        #expect(sha256TOTP.userName == "alice@example.com")

        // Verify the exported raw secret produces the exact same OTP code as the original VaultCore.TOTP.
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let originalTOTP = try #require(TOTP("otpauth://totp/Acme:alice@example.com?secret=\(base32Secret)&algorithm=SHA256&digits=8&period=60&issuer=Acme"))
        let reconstructedTOTP = TOTP(secret: sha256TOTP.secret, algorithm: .sha256, digits: Int(sha256TOTP.digits), period: Int(sha256TOTP.period))
        #expect(originalTOTP.code(at: fixedDate) == reconstructedTOTP.code(at: fixedDate))

        let sha1Item = try #require(byTitle["Plain Base32 SHA1"])
        let sha1TOTP = try #require(sha1Item.credentials.compactMap { entry -> CredentialExchangeExportPayload.TOTPExport? in
            if case .totp(let totp) = entry { return totp }
            return nil
        }.first)
        #expect(sha1TOTP.secret == expectedRawSecret)
        #expect(sha1TOTP.algorithm == .sha1)
        #expect(sha1TOTP.digits == 6)
        #expect(sha1TOTP.period == 30)
        #expect(sha1TOTP.userName == "bob@example.com")
        #expect(sha1TOTP.issuer == nil)

        let sha512Item = try #require(byTitle["SHA512 Service"])
        let sha512TOTP = try #require(sha512Item.credentials.compactMap { entry -> CredentialExchangeExportPayload.TOTPExport? in
            if case .totp(let totp) = entry { return totp }
            return nil
        }.first)
        #expect(sha512TOTP.algorithm == .sha512)
        #expect(sha512TOTP.secret == expectedRawSecret)
    }

    @Test func rejectsEmptyTOTPSecretAndOutOfBoundsUInt16Values() throws {
        let vault = try UnlockedVault.create(password: "master-pass", kdf: fastExportTestKDF())
        // `otpauth://` with empty secret parses in `TOTP(_:)` with empty Data; must be rejected on export.
        vault.add(CredentialDraft(
            title: "Empty Secret TOTP",
            username: "u1",
            totpSecret: "otpauth://totp/Empty?secret=&period=30&digits=6"
        ))
        // `period = 70000` exceeds `UInt16.max` (65535); must not crash or export.
        vault.add(CredentialDraft(
            title: "Oversized Period TOTP",
            username: "u2",
            totpSecret: "otpauth://totp/Huge?secret=JBSWY3DPEHPK3PXP&period=70000&digits=6"
        ))
        // Invalid garbage secret.
        vault.add(CredentialDraft(
            title: "Garbage TOTP",
            username: "u3",
            totpSecret: "!!!not-base32!!!"
        ))

        let payload = CredentialExchangeExportBuilder.build(from: vault.credentials, vaultID: vault.vaultID)
        #expect(payload.summary.itemCount == 3)
        #expect(payload.summary.totpCount == 0)
        for item in payload.account.items {
            let hasTOTP = item.credentials.contains {
                if case .totp = $0 { return true }
                return false
            }
            #expect(!hasTOTP)
        }

        // Direct boundary checks on `mapTOTP` for empty secret, 0, UInt16.max, UInt16.max + 1, and Steam.
        let sampleSecret = Data([0x48, 0x65, 0x6C, 0x6C, 0x6F])
        #expect(CredentialExchangeExportBuilder.mapTOTP(TOTP(secret: Data(), digits: 6, period: 30)) == nil)
        #expect(CredentialExchangeExportBuilder.mapTOTP(TOTP(secret: sampleSecret, digits: 0, period: 30)) == nil)
        #expect(CredentialExchangeExportBuilder.mapTOTP(TOTP(secret: sampleSecret, digits: Int(UInt16.max) + 1, period: 30)) == nil)
        #expect(CredentialExchangeExportBuilder.mapTOTP(TOTP(secret: sampleSecret, digits: 6, period: 0)) == nil)
        #expect(CredentialExchangeExportBuilder.mapTOTP(TOTP(secret: sampleSecret, digits: 6, period: Int(UInt16.max) + 1)) == nil)
        #expect(CredentialExchangeExportBuilder.mapTOTP(TOTP(secret: sampleSecret, digits: 5, period: 30, isSteam: true)) == nil)

        let maxBoundary = CredentialExchangeExportBuilder.mapTOTP(
            TOTP(secret: sampleSecret, digits: Int(UInt16.max), period: Int(UInt16.max))
        )
        #expect(maxBoundary?.digits == UInt16.max)
        #expect(maxBoundary?.period == UInt16.max)
        #expect(maxBoundary?.secret == sampleSecret)
    }

    @Test func mapsSteamTOTPToConcealedCustomFieldFallback() throws {
        let vault = try UnlockedVault.create(password: "master-pass", kdf: fastExportTestKDF())
        let steamURI = "steam://JBSWY3DPEHPK3PXP"
        let otpauthSteamURI = "otpauth://totp/Steam:gamer?secret=JBSWY3DPEHPK3PXP&encoder=steam"
        vault.add(CredentialDraft(
            title: "Steam Direct",
            username: "gamer1",
            password: "pw1",
            totpSecret: steamURI
        ))
        vault.add(CredentialDraft(
            title: "Steam OTPAuth",
            username: "gamer2",
            password: "pw2",
            totpSecret: otpauthSteamURI
        ))

        let payload = CredentialExchangeExportBuilder.build(from: vault.credentials, vaultID: vault.vaultID)
        #expect(payload.summary.itemCount == 2)
        #expect(payload.summary.totpCount == 0)
        #expect(payload.summary.steamFallbackCount == 2)

        for (title, expectedURI) in [("Steam Direct", steamURI), ("Steam OTPAuth", otpauthSteamURI)] {
            let item = try #require(payload.account.items.first { $0.title == title })
            let hasStructuredTOTP = item.credentials.contains {
                if case .totp = $0 { return true }
                return false
            }
            #expect(!hasStructuredTOTP)

            let customFields = item.credentials.compactMap { entry -> [CredentialExchangeExportPayload.CustomFieldExport]? in
                if case .customFields(let fields) = entry { return fields }
                return nil
            }.flatMap { $0 }

            #expect(customFields.contains(.init(
                label: CredentialExchangeExportBuilder.steamFallbackFieldLabel,
                value: expectedURI,
                isConcealed: true
            )))
        }
    }

    @Test func mapsCustomFieldsNotesTagsFavoriteAndNonOptionalTimestamps() throws {
        var clock = HybridClock(node: UUID(uuidString: "00000000-0000-0000-0000-000000000099")!)
        let createdMillis: UInt64 = 1_700_000_000_000
        let updatedMillis: UInt64 = 1_700_003_600_000

        let initialDraft = CredentialDraft(
            title: "Bank Portal",
            urls: ["https://bank.example.com"],
            username: "customer",
            password: "initial-password",
            notes: "Security question reminder",
            customFields: [
                CustomField(name: "Branch Code", value: "042", isSecret: false),
                CustomField(name: "Support PIN", value: "9876", isSecret: true),
            ],
            tags: ["Finance", "Important"],
            favorite: true
        )
        var credential = Credential(id: UUID(), draft: initialDraft, stamp: clock.now(wallMillis: createdMillis))

        var editedDraft = initialDraft
        editedDraft.notes = "Updated security notes"
        credential.apply(editedDraft, stamp: clock.now(wallMillis: updatedMillis))

        let exportTime = Date(timeIntervalSince1970: 1_700_010_000)
        let vaultID = UUID()
        let payload = CredentialExchangeExportBuilder.build(
            from: [credential],
            vaultID: vaultID,
            accountName: "Personal Vault",
            now: exportTime
        )

        #expect(payload.exporterDisplayName == "VaultKeep")
        #expect(payload.exporterRelyingPartyIdentifier == "dev.vaultkeep")
        #expect(payload.timestamp == exportTime)
        #expect(payload.account.id == withUnsafeBytes(of: vaultID.uuid) { Data($0) })
        #expect(payload.account.userName == "Personal Vault")

        let item = try #require(payload.account.items.first)
        #expect(item.title == "Bank Portal")
        #expect(item.favorite == true)
        #expect(item.tags == ["Finance", "Important"])
        #expect(item.created == Date(timeIntervalSince1970: Double(createdMillis) / 1000))
        #expect(item.lastModified == Date(timeIntervalSince1970: Double(updatedMillis) / 1000))
        #expect(item.created < item.lastModified)

        #expect(item.credentials.contains(.basicAuthentication(username: "customer", password: "initial-password")))
        #expect(item.credentials.contains(.note("Updated security notes")))
        #expect(item.credentials.contains(.customFields([
            .init(label: "Branch Code", value: "042", isConcealed: false),
            .init(label: "Support PIN", value: "9876", isConcealed: true),
        ])))

        // Secret redaction check on descriptions.
        let secretField = CredentialExchangeExportPayload.CustomFieldExport(label: "Support PIN", value: "9876", isConcealed: true)
        #expect(!secretField.description.contains("9876"))
        let loginEntry = CredentialExchangeExportPayload.CredentialEntry.basicAuthentication(username: "customer", password: "initial-password")
        #expect(!loginEntry.description.contains("initial-password"))
    }

    @Test func exportSummaryAccuratelyCountsMixedVault() throws {
        let vault = try UnlockedVault.create(password: "master-pass", kdf: fastExportTestKDF())
        vault.add(CredentialDraft(
            title: "Login 1",
            urls: ["https://one.example.com", "javascript:void(0)"],
            username: "u1",
            password: "p1",
            totpSecret: "JBSWY3DPEHPK3PXP"
        ))
        vault.add(CredentialDraft(
            title: "Login 2",
            urls: ["file:///tmp/secret", "https://two.example.com"],
            username: "u2",
            password: "p2",
            totpSecret: "steam://JBSWY3DPEHPK3PXP"
        ))
        let deleted = vault.add(CredentialDraft(
            title: "Deleted Login",
            urls: ["ftp://ignored.example.com"],
            username: "u3",
            password: "p3",
            totpSecret: "JBSWY3DPEHPK3PXP"
        ))
        try vault.delete(deleted.id)

        let payload = CredentialExchangeExportBuilder.build(
            from: vault.changes(since: 0),
            vaultID: vault.vaultID
        )

        #expect(payload.summary == .init(
            itemCount: 2,
            totpCount: 1,
            skippedInvalidURLCount: 2,
            steamFallbackCount: 1
        ))
    }
}
