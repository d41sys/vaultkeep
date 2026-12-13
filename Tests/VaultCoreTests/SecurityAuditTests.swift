import Foundation
import Testing
@testable import VaultCore

@Suite struct SecurityAuditTests {
    // MARK: - Helpers

    private static let referenceNow = Date(timeIntervalSince1970: 1_800_000_000)

    private static func makeCredential(
        id: UUID = UUID(),
        title: String = "Example",
        urls: [String] = ["https://example.com"],
        username: String = "alice",
        password: String? = nil,
        totpSecret: String = "JBSWY3DPEHPK3PXP",
        passwordAgeDays: Double = 10,
        deleted: Bool = false
    ) -> Credential {
        let resolvedPassword = password ?? "K9#mP2$vL8@qR5!w-\(id.uuidString.prefix(8))"
        let stampDate = referenceNow.addingTimeInterval(-passwordAgeDays * 86_400)
        let stamp = Stamp(millis: UInt64(stampDate.timeIntervalSince1970 * 1000), counter: 0, node: id)
        let draft = CredentialDraft(
            title: title,
            urls: urls,
            username: username,
            password: resolvedPassword,
            totpSecret: totpSecret
        )
        var credential = Credential(id: id, draft: draft, stamp: stamp)
        if deleted {
            // Simulate an incoming tombstone whose deleted flag is true without relying on wipe().
            credential.deleted = Versioned(value: true, stamp: stamp)
        }
        return credential
    }

    // MARK: - PasswordStrength

    @Test func emptyPasswordIsZeroBitsWeak() {
        let strength = PasswordStrength("")
        #expect(strength.bits == 0)
        #expect(strength.level == .weak)
        #expect(strength.label == "Weak")
    }

    @Test func levelOrderingAndLabels() {
        #expect(PasswordStrength.Level.weak < .fair)
        #expect(PasswordStrength.Level.fair < .good)
        #expect(PasswordStrength.Level.good < .strong)

        #expect(PasswordStrength("1234").label == "Weak")
        #expect(PasswordStrength("Kx9mP2vL8q").label == "Fair")
        #expect(PasswordStrength("K9#mP2$vL8@q").label == "Good")
        #expect(PasswordStrength("K9#mP2$vL8@qR5!w").label == "Strong")
    }

    @Test(arguments: [
        "123456",
        "1234567890",
        "9876543210",
        "abcdef",
        "abcdefghij",
        "zyxwvutsrq",
        "aaaa",
        "aaaaaaaaaaaa",
        "aaaaBBBB1111",
        "abababababab",
        "aB1!aB1!aB1!",
        "qwertyuiop",
        "asdfghjkl",
        "password",
        "Password123!",
        "Ab1!xY2",
    ])
    func weakPatternsNeverScoreGoodOrStrong(candidate: String) {
        let strength = PasswordStrength(candidate)
        #expect(strength.level == .weak, "Expected \(candidate) to score .weak, got \(strength.level) (\(strength.bits) bits)")
        #expect(strength.level < .good)
    }

    @Test(arguments: [
        "abcdefgh",
        "8392017465",
        "kqzjxmwpvr",
        "kqzjxmwpvrz",
    ])
    func shortSingleClassPasswordsNeverScoreGoodOrStrong(candidate: String) {
        let strength = PasswordStrength(candidate)
        #expect(strength.level < .good, "Expected single-class \(candidate) < .good, got \(strength.level)")
    }

    @Test func strongPasswordsAndPassphrasesScoreStrong() throws {
        let generated = try PasswordGenerator.password(PasswordOptions(length: 20))
        let passphrase = try PasswordGenerator.passphrase(PassphraseOptions(wordCount: 6))

        #expect(PasswordStrength(generated).level == .strong)
        #expect(PasswordStrength(passphrase).level == .strong)
        #expect(PasswordStrength("K9#mP2$vL8@qR5!w").level == .strong)
    }

    @Test func hugeMultiKilobyteInputsStayBoundedAndSafe() {
        let repeated = String(repeating: "a", count: 20_000)
        let repeatedStrength = PasswordStrength(repeated)
        #expect(repeatedStrength.bits.isFinite)
        #expect(repeatedStrength.level == .weak)

        let periodic = String(repeating: "Ab1!", count: 5_000)
        let periodicStrength = PasswordStrength(periodic)
        #expect(periodicStrength.bits.isFinite)
        #expect(periodicStrength.level == .weak)

        var mixed = ""
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!@#$%^&*()-_=+")
        for i in 0..<10_000 {
            mixed.append(alphabet[(i * 37 + i / 7) % alphabet.count])
        }
        let mixedStrength = PasswordStrength(mixed)
        #expect(mixedStrength.bits.isFinite)
        #expect(mixedStrength.level == .strong)
    }

    // MARK: - VaultSecurityAudit

    @Test func emptyVaultScores100WithNoIssues() {
        let audit = VaultSecurityAudit.analyze([], now: Self.referenceNow)
        #expect(audit.totalCredentials == 0)
        #expect(audit.score == 100)
        #expect(audit.highPriorityIssueCount == 0)
        #expect(audit.advisoryIssueCount == 0)
        #expect(audit.weakCredentialIDs.isEmpty)
        #expect(audit.reusedGroups.isEmpty)
        #expect(audit.insecureHTTPCredentialIDs.isEmpty)
        #expect(audit.staleCredentialIDs.isEmpty)
        #expect(audit.missingTOTPCredentialIDs.isEmpty)
    }

    @Test func tombstonedCredentialsAreStrictlyIgnored() {
        let healthy = Self.makeCredential(title: "Healthy")
        let deletedWeak1 = Self.makeCredential(
            title: "Deleted 1",
            urls: ["http://insecure.example.com"],
            password: "123",
            totpSecret: "",
            passwordAgeDays: 500,
            deleted: true
        )
        let deletedWeak2 = Self.makeCredential(
            title: "Deleted 2",
            urls: ["http://insecure.example.com"],
            password: "123",
            totpSecret: "",
            passwordAgeDays: 500,
            deleted: true
        )

        let audit = VaultSecurityAudit.analyze([healthy, deletedWeak1, deletedWeak2], now: Self.referenceNow)
        #expect(audit.totalCredentials == 1)
        #expect(audit.score == 100)
        #expect(audit.highPriorityIssueCount == 0)
        #expect(audit.advisoryIssueCount == 0)
        #expect(audit.weakCredentialIDs.isEmpty)
        #expect(audit.reusedGroups.isEmpty)
        #expect(audit.insecureHTTPCredentialIDs.isEmpty)
        #expect(audit.staleCredentialIDs.isEmpty)
        #expect(audit.missingTOTPCredentialIDs.isEmpty)
    }

    @Test func weakPasswordDetectionRules() {
        let shortFair = Self.makeCredential(title: "Short 9", password: "K9#mP2$vL") // 9 chars (< 10)
        let weakLong = Self.makeCredential(title: "Weak 12", password: "123456789012")
        let empty = Self.makeCredential(title: "No Password", password: "")
        let strong = Self.makeCredential(title: "Strong", password: "K9#mP2$vL8@qR5!w")

        let audit = VaultSecurityAudit.analyze([shortFair, weakLong, empty, strong], now: Self.referenceNow)
        #expect(Set(audit.weakCredentialIDs) == Set([shortFair.id, weakLong.id]))
        #expect(!audit.weakCredentialIDs.contains(empty.id))
        #expect(!audit.weakCredentialIDs.contains(strong.id))
    }

    @Test func reusedGroupsAreDeterministicAndNeverExposePlaintextPassword() {
        let idA = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let idB = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let idC = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        let idD = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        let idE = UUID(uuidString: "00000000-0000-0000-0000-000000000005")!

        let secret1 = "SuperSecret-Shared-Password-Alpha-99!"
        let secret2 = "AnotherSecret-Shared-Password-Beta-88!"

        let cA = Self.makeCredential(id: idA, title: "A", password: secret1)
        let cB = Self.makeCredential(id: idB, title: "B", password: secret1)
        let cC = Self.makeCredential(id: idC, title: "C", password: secret1)
        let cD = Self.makeCredential(id: idD, title: "D", password: secret2)
        let cE = Self.makeCredential(id: idE, title: "E", password: secret2)
        let empty1 = Self.makeCredential(title: "Empty 1", password: "")
        let empty2 = Self.makeCredential(title: "Empty 2", password: "")

        let forward = VaultSecurityAudit.analyze([cC, cE, cA, empty1, cD, cB, empty2], now: Self.referenceNow)
        let reversed = VaultSecurityAudit.analyze([empty2, cB, cD, empty1, cA, cE, cC], now: Self.referenceNow)

        #expect(forward == reversed)
        #expect(forward.reusedGroups.count == 2)
        // Largest group first
        #expect(forward.reusedGroups[0].credentialIDs == [idA, idB, idC])
        #expect(forward.reusedGroups[1].credentialIDs == [idD, idE])

        // Reused group IDs and string representations never contain plaintext secrets.
        let dump = "\(forward)"
        #expect(!dump.contains(secret1))
        #expect(!dump.contains(secret2))

        // Group ID depends strictly on sorted credentialIDs, NOT on password text.
        let differentSecretAudit = VaultSecurityAudit.analyze([
            Self.makeCredential(id: idA, title: "A", password: "CompletelyDifferentStrongPassword#123"),
            Self.makeCredential(id: idB, title: "B", password: "CompletelyDifferentStrongPassword#123"),
            Self.makeCredential(id: idC, title: "C", password: "CompletelyDifferentStrongPassword#123"),
        ], now: Self.referenceNow)
        #expect(differentSecretAudit.reusedGroups.first?.id == forward.reusedGroups[0].id)
    }

    @Test func insecureHTTPDetectionAndLoopbackExclusions() {
        let httpOnly = Self.makeCredential(title: "HTTP Only", urls: ["http://legacy.example.com/login"])
        let httpAndHTTPS = Self.makeCredential(
            title: "Upgraded",
            urls: ["http://example.com", "https://example.com"]
        )
        let mixedHosts = Self.makeCredential(
            title: "Mixed Hosts",
            urls: ["http://insecure.example.com", "https://secure.example.com"]
        )
        let schemeless = Self.makeCredential(title: "Schemeless", urls: ["example.org"])
        let localhost = Self.makeCredential(title: "Localhost", urls: ["http://localhost:3000"])
        let subLocalhost = Self.makeCredential(title: "Sub Localhost", urls: ["http://api.localhost:3000"])
        let ipv4Loopback = Self.makeCredential(title: "IPv4 Loopback", urls: ["http://127.0.0.1:8080"])
        let ipv6Loopback = Self.makeCredential(title: "IPv6 Loopback", urls: ["http://[::1]:8080"])
        let dotLocal = Self.makeCredential(title: "mDNS Local", urls: ["http://nas.local:5000"])

        let all = [httpOnly, httpAndHTTPS, mixedHosts, schemeless, localhost, subLocalhost, ipv4Loopback, ipv6Loopback, dotLocal]
        let audit = VaultSecurityAudit.analyze(all, now: Self.referenceNow)

        #expect(Set(audit.insecureHTTPCredentialIDs) == Set([httpOnly.id, mixedHosts.id]))
        #expect(VaultSecurityAudit.insecureHTTPHosts(for: mixedHosts) == ["insecure.example.com"])
        #expect(VaultSecurityAudit.insecureHTTPHosts(for: httpAndHTTPS).isEmpty)
        #expect(VaultSecurityAudit.insecureHTTPHosts(for: localhost).isEmpty)
        #expect(VaultSecurityAudit.insecureHTTPHosts(for: ipv4Loopback).isEmpty)
        #expect(VaultSecurityAudit.insecureHTTPHosts(for: ipv6Loopback).isEmpty)
        #expect(VaultSecurityAudit.insecureHTTPHosts(for: dotLocal).isEmpty)
    }

    @Test func staleAndMissingTOTPFindingDetection() {
        let stale = Self.makeCredential(title: "Old", passwordAgeDays: 400)
        let fresh = Self.makeCredential(title: "Fresh", passwordAgeDays: 100)
        let emptyOld = Self.makeCredential(title: "Empty Old", password: "", passwordAgeDays: 500)
        let no2FA = Self.makeCredential(title: "No 2FA", urls: ["https://bank.example.com"], totpSecret: "   ")
        let noURLNo2FA = Self.makeCredential(title: "Local Note", urls: [], totpSecret: "")
        let emptyNo2FA = Self.makeCredential(title: "Empty No 2FA", urls: ["https://bank.example.com"], password: "", totpSecret: "")

        let audit = VaultSecurityAudit.analyze(
            [stale, fresh, emptyOld, no2FA, noURLNo2FA, emptyNo2FA],
            now: Self.referenceNow,
            staleAfterDays: 365
        )

        #expect(audit.staleCredentialIDs == [stale.id])
        #expect(audit.missingTOTPCredentialIDs == [no2FA.id])
        #expect(audit.highPriorityIssueCount == 0)
        #expect(audit.advisoryIssueCount == 2)
    }

    @Test func highPriorityIssueCountDeduplicatesMultiIssueCredential() {
        let sharedWeak = "123456"
        let multi = Self.makeCredential(
            title: "Multi",
            urls: ["http://bad.example.com"],
            password: sharedWeak,
            totpSecret: "",
            passwordAgeDays: 450
        )
        let peer = Self.makeCredential(
            title: "Peer",
            urls: ["https://good.example.com"],
            password: sharedWeak
        )
        let advisoryOnly = Self.makeCredential(
            title: "Advisory",
            urls: ["https://ok.example.com"],
            password: "K9#mP2$vL8@qR5!w",
            totpSecret: "",
            passwordAgeDays: 450
        )

        let audit = VaultSecurityAudit.analyze([multi, peer, advisoryOnly], now: Self.referenceNow)
        #expect(audit.highPriorityIssueCount == 2) // multi + peer, NOT 4
        #expect(audit.advisoryIssueCount == 2)     // multi + advisoryOnly
    }

    @Test func scoreImprovesMonotonicallyAndDoesNotFlatlineOnManyIssues() {
        // 10 credentials sharing a weak password on HTTP (not all 5 issues, so score > 0 even with 10 affected entries).
        var creds: [Credential] = (0..<10).map { i in
            Self.makeCredential(
                title: "Site \(i)",
                urls: ["http://site\(i).example.com"],
                password: "password",
                totpSecret: "JBSWY3DPEHPK3PXP",
                passwordAgeDays: 10
            )
        }

        let initialAudit = VaultSecurityAudit.analyze(creds, now: Self.referenceNow)
        #expect(initialAudit.score > 0)
        #expect(initialAudit.highPriorityIssueCount == 10)

        var previousScore = initialAudit.score

        // Fix weak & reused passwords one by one -> score monotonically improves.
        for i in creds.indices {
            creds[i] = Self.makeCredential(
                id: creds[i].id,
                title: "Site \(i)",
                urls: creds[i].urls.value,
                password: "Unique!Strong#Password\(i)@\(100 + i)xY",
                totpSecret: "JBSWY3DPEHPK3PXP",
                passwordAgeDays: 10
            )
            let nextAudit = VaultSecurityAudit.analyze(creds, now: Self.referenceNow)
            #expect(nextAudit.score >= previousScore)
            #expect(nextAudit.score > previousScore || i == 0)
            previousScore = nextAudit.score
        }

        let afterPasswordsScore = previousScore
        #expect(afterPasswordsScore > initialAudit.score)

        // Upgrade HTTP -> HTTPS one by one -> score monotonically improves to 100.
        for i in creds.indices {
            creds[i] = Self.makeCredential(
                id: creds[i].id,
                title: "Site \(i)",
                urls: ["https://site\(i).example.com"],
                password: creds[i].password.value,
                totpSecret: "JBSWY3DPEHPK3PXP",
                passwordAgeDays: 10
            )
            let nextAudit = VaultSecurityAudit.analyze(creds, now: Self.referenceNow)
            #expect(nextAudit.score >= previousScore)
            previousScore = nextAudit.score
        }

        let finalAudit = VaultSecurityAudit.analyze(creds, now: Self.referenceNow)
        #expect(finalAudit.score == 100)
        #expect(finalAudit.highPriorityIssueCount == 0)
    }

    @Test func singleHighPriorityIssueInLargeVaultNeverClaimsPerfect100() {
        var creds: [Credential] = (0..<200).map { i in
            Self.makeCredential(
                title: "Healthy \(i)",
                urls: ["https://healthy\(i).example.com"],
                password: "Unique#Strong$Pass\(i)@\(500 + i)Ab"
            )
        }
        creds.append(Self.makeCredential(title: "One Weak", password: "123456"))

        let audit = VaultSecurityAudit.analyze(creds, now: Self.referenceNow)
        #expect(audit.highPriorityIssueCount == 1)
        #expect(audit.score == 99)
    }
}
