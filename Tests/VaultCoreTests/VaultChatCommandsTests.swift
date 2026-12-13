import CryptoKit
import Foundation
import Testing
@testable import VaultCore

private let validBase32Secret = "JBSWY3DPEHPK3PXP"

private func makeCredential(
    id: UUID = UUID(),
    title: String = "",
    urls: [String] = [],
    username: String = "",
    password: String = "",
    totpSecret: String = "",
    tags: [String] = [],
    deleted: Bool = false,
    passwordDate: Date = Date(timeIntervalSince1970: 1_750_000_000)
) -> Credential {
    let millis = UInt64(max(0, passwordDate.timeIntervalSince1970 * 1000))
    let stamp = Stamp(millis: millis, counter: 0, node: UUID())
    let draft = CredentialDraft(
        title: title,
        urls: urls,
        username: username,
        password: password,
        totpSecret: totpSecret,
        tags: tags
    )
    var credential = Credential(id: id, draft: draft, stamp: stamp)
    if deleted {
        credential.markDeleted(stamp: Stamp(millis: millis + 1, counter: 0, node: stamp.node))
    }
    return credential
}

@Suite struct VaultChatCommandsParsingTests {
    @Test func parsesLookupCommands() {
        #expect(VaultChatCommands.parse("show my github login") == .lookup(query: "github"))
        #expect(VaultChatCommands.parse("find stripe") == .lookup(query: "stripe"))
        #expect(VaultChatCommands.parse("/find aws") == .lookup(query: "aws"))
        #expect(VaultChatCommands.parse("lookup gmail") == .lookup(query: "gmail"))
        #expect(VaultChatCommands.parse("look up github.com") == .lookup(query: "github.com"))
        #expect(VaultChatCommands.parse("search for example") == .lookup(query: "example"))
        #expect(VaultChatCommands.parse("show password for aws") == .lookup(query: "aws"))
    }

    @Test func parsesTOTPCommands() {
        #expect(VaultChatCommands.parse("code for github") == .totp(query: "github"))
        #expect(VaultChatCommands.parse("2fa aws") == .totp(query: "aws"))
        #expect(VaultChatCommands.parse("otp stripe") == .totp(query: "stripe"))
        #expect(VaultChatCommands.parse("/totp github") == .totp(query: "github"))
        #expect(VaultChatCommands.parse("/2fa aws") == .totp(query: "aws"))
        #expect(VaultChatCommands.parse("show my 2fa code for github") == .totp(query: "github"))
    }

    @Test func parsesSecurityAuditCommands() {
        #expect(VaultChatCommands.parse("which accounts share a password") == .reusedPasswords)
        #expect(VaultChatCommands.parse("which accounts share a password?") == .reusedPasswords)
        #expect(VaultChatCommands.parse("reused passwords") == .reusedPasswords)
        #expect(VaultChatCommands.parse("/reused") == .reusedPasswords)

        #expect(VaultChatCommands.parse("weak passwords") == .weakPasswords)
        #expect(VaultChatCommands.parse("show weak logins") == .weakPasswords)
        #expect(VaultChatCommands.parse("/weak") == .weakPasswords)

        #expect(VaultChatCommands.parse("old passwords") == .oldPasswords(days: 365))
        #expect(VaultChatCommands.parse("stale passwords") == .oldPasswords(days: 365))
        #expect(VaultChatCommands.parse("/old") == .oldPasswords(days: 365))
        #expect(VaultChatCommands.parse("/old 90") == .oldPasswords(days: 90))
        #expect(VaultChatCommands.parse("passwords older than 180 days") == .oldPasswords(days: 180))

        #expect(VaultChatCommands.parse("http logins") == .insecureHTTP)
        #expect(VaultChatCommands.parse("insecure urls") == .insecureHTTP)
        #expect(VaultChatCommands.parse("/http") == .insecureHTTP)

        #expect(VaultChatCommands.parse("missing 2fa") == .missingTOTP)
        #expect(VaultChatCommands.parse("without 2fa") == .missingTOTP)
        #expect(VaultChatCommands.parse("/no2fa") == .missingTOTP)
    }

    @Test func parsesTagGeneratorAndHelpCommands() {
        #expect(VaultChatCommands.parse("tag work") == .tag(name: "work"))
        #expect(VaultChatCommands.parse("/tag finance") == .tag(name: "finance"))
        #expect(VaultChatCommands.parse("/tag #infra") == .tag(name: "infra"))
        #expect(VaultChatCommands.parse("show logins tagged billing") == .tag(name: "billing"))

        #expect(VaultChatCommands.parse("generate password") == .generatePassword(length: 20))
        #expect(VaultChatCommands.parse("generate 24 char password") == .generatePassword(length: 24))
        #expect(VaultChatCommands.parse("generate 32-character password") == .generatePassword(length: 32))
        #expect(VaultChatCommands.parse("/gen") == .generatePassword(length: 20))
        #expect(VaultChatCommands.parse("/gen 28") == .generatePassword(length: 28))

        #expect(VaultChatCommands.parse("generate passphrase") == .generatePassphrase(words: 5))
        #expect(VaultChatCommands.parse("generate 6 word passphrase") == .generatePassphrase(words: 6))
        #expect(VaultChatCommands.parse("generate 7-word passphrase") == .generatePassphrase(words: 7))
        #expect(VaultChatCommands.parse("/passphrase") == .generatePassphrase(words: 5))
        #expect(VaultChatCommands.parse("/passphrase 8") == .generatePassphrase(words: 8))

        #expect(VaultChatCommands.parse("/help") == .help)
        #expect(VaultChatCommands.parse("help") == .help)
    }

    @Test func clampsNumericParameters() {
        #expect(VaultChatCommands.parse("/gen 4") == .generatePassword(length: 8))
        #expect(VaultChatCommands.parse("/gen -10") == .generatePassword(length: 8))
        #expect(VaultChatCommands.parse("/gen 500") == .generatePassword(length: 128))
        #expect(VaultChatCommands.parse("/gen 999999999999999999999999") == .generatePassword(length: 128))
        #expect(VaultChatCommands.parse("generate 3 char password") == .generatePassword(length: 8))
        #expect(VaultChatCommands.parse("generate 256 char password") == .generatePassword(length: 128))

        #expect(VaultChatCommands.parse("/passphrase 1") == .generatePassphrase(words: 3))
        #expect(VaultChatCommands.parse("/passphrase -5") == .generatePassphrase(words: 3))
        #expect(VaultChatCommands.parse("/passphrase 25") == .generatePassphrase(words: 12))
        #expect(VaultChatCommands.parse("generate -5 word passphrase") == .generatePassphrase(words: 3))
        #expect(VaultChatCommands.parse("generate 20 word passphrase") == .generatePassphrase(words: 12))

        #expect(VaultChatCommands.parse("/old 0") == .oldPasswords(days: 1))
        #expect(VaultChatCommands.parse("/old -30") == .oldPasswords(days: 1))
        #expect(VaultChatCommands.parse("/old 9999") == .oldPasswords(days: 3650))
        #expect(VaultChatCommands.parse("passwords older than 5000 days") == .oldPasswords(days: 3650))
    }

    @Test func rejectsPastedCredentialsAndInvalidInputs() {
        let mustFallThrough = [
            "",
            "   ",
            "user: alice\npass: secret",
            "find github\nmore text",
            "https://github.com alice hunter2",
            "http://example.com/login",
            "otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP",
            "steam://JBSWY3DPEHPK3PXP",
            "alice@example.com:hunter2",
            "user:pass",
            "alice / hunter2",
            "user / pass",
            "user | pass",
            "user|pass",
            "password: correct-horse-battery-staple",
            "pass: hunter2",
            "username: alice",
            "user: alice",
            "email: alice@example.com",
            "secret: JBSWY3DPEHPK3PXP",
            "totp: JBSWY3DPEHPK3PXP",
            "url: github.com",
            "pass = hunter2",
            "alice\thunter2",
            "find alice / hunter2",
            "alice/hunter2",
            "/find",
            "/find   ",
            "/totp",
            "/tag",
            "/unknown",
            "/etc/passwd",
            "find " + String(repeating: "a", count: 160),
        ]

        for input in mustFallThrough {
            #expect(VaultChatCommands.parse(input) == nil, "Expected nil for: \(input)")
        }
    }

    @Test func everyHelpAndStarterExampleParsesCleanly() {
        for example in VaultChatCommands.starterExamples + VaultChatCommands.helpExamples {
            #expect(VaultChatCommands.parse(example) != nil, "Example failed to parse: \(example)")
        }
    }
}

@Suite struct VaultChatCommandsExecutionTests {
    @Test func excludesTombstonesAcrossAllQueries() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let staleDate = now.addingTimeInterval(-400 * 86_400)

        let deletedA = makeCredential(
            title: "GitHub",
            urls: ["http://legacy.example.com"],
            username: "ghost1",
            password: "123",
            totpSecret: validBase32Secret,
            tags: ["work"],
            deleted: true,
            passwordDate: staleDate
        )
        let deletedB = makeCredential(
            title: "GitHub Two",
            urls: ["http://legacy2.example.com"],
            username: "ghost2",
            password: "123",
            totpSecret: "",
            tags: ["work"],
            deleted: true,
            passwordDate: staleDate
        )
        let credentials = [deletedA, deletedB]

        if case .credentials(_, let items, _) = VaultChatCommands.execute(.lookup(query: "github"), credentials: credentials, now: now) {
            #expect(items.isEmpty)
        } else { Issue.record("Expected .credentials") }

        if case .totpMatches(_, let items, _) = VaultChatCommands.execute(.totp(query: "github"), credentials: credentials, now: now) {
            #expect(items.isEmpty)
        } else { Issue.record("Expected .totpMatches") }

        if case .reusedGroups(_, let groups) = VaultChatCommands.execute(.reusedPasswords, credentials: credentials, now: now) {
            #expect(groups.isEmpty)
        } else { Issue.record("Expected .reusedGroups") }

        if case .credentials(_, let items, _) = VaultChatCommands.execute(.weakPasswords, credentials: credentials, now: now) {
            #expect(items.isEmpty)
        } else { Issue.record("Expected .credentials") }

        if case .credentials(_, let items, _) = VaultChatCommands.execute(.oldPasswords(days: 365), credentials: credentials, now: now) {
            #expect(items.isEmpty)
        } else { Issue.record("Expected .credentials") }

        if case .credentials(_, let items, _) = VaultChatCommands.execute(.insecureHTTP, credentials: credentials, now: now) {
            #expect(items.isEmpty)
        } else { Issue.record("Expected .credentials") }

        if case .credentials(_, let items, _) = VaultChatCommands.execute(.missingTOTP, credentials: credentials, now: now) {
            #expect(items.isEmpty)
        } else { Issue.record("Expected .credentials") }

        if case .credentials(_, let items, _) = VaultChatCommands.execute(.tag(name: "work"), credentials: credentials, now: now) {
            #expect(items.isEmpty)
        } else { Issue.record("Expected .credentials") }
    }

    @Test func lookupAndTOTPAndTagMatchDeterministically() {
        let gh = makeCredential(title: "GitHub", urls: ["https://github.com"], username: "alice", password: "Strong!Password#2026", totpSecret: validBase32Secret, tags: ["Dev"])
        let stripe = makeCredential(title: "Stripe", urls: ["https://dashboard.stripe.com"], username: "billing@example.com", password: "Another!Strong#Password2", totpSecret: "not-valid-base32!!!", tags: ["Finance"])
        let aws = makeCredential(title: "AWS", urls: ["https://console.aws.amazon.com"], username: "ops", password: "Third!Strong#Password3", totpSecret: "", tags: ["dev", "Ops"])
        let creds = [stripe, aws, gh]

        if case .credentials(_, let items, _) = VaultChatCommands.execute(.lookup(query: "github"), credentials: creds) {
            #expect(items == [gh.id])
        } else { Issue.record("Expected .credentials") }

        if case .totpMatches(_, let items, _) = VaultChatCommands.execute(.totp(query: "github"), credentials: creds) {
            #expect(items == [gh.id])
        } else { Issue.record("Expected .totpMatches") }

        // Invalid TOTP secret must not appear in totpMatches and must appear in missingTOTP.
        if case .totpMatches(_, let items, _) = VaultChatCommands.execute(.totp(query: "stripe"), credentials: creds) {
            #expect(items.isEmpty)
        } else { Issue.record("Expected .totpMatches") }

        if case .credentials(_, let items, _) = VaultChatCommands.execute(.missingTOTP, credentials: creds) {
            #expect(items == [aws.id, stripe.id])
        } else { Issue.record("Expected .credentials") }

        if case .credentials(_, let items, _) = VaultChatCommands.execute(.tag(name: "DEV"), credentials: creds) {
            #expect(items == [aws.id, gh.id])
        } else { Issue.record("Expected .credentials") }
    }

    @Test func reusedGroupsUseOpaqueSHA256OfSortedIDsAndIgnoreEmptyPasswords() {
        let id1 = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let id2 = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let id3 = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        let id4 = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        let id5 = UUID(uuidString: "00000000-0000-0000-0000-000000000005")!
        let idEmptyA = UUID(uuidString: "00000000-0000-0000-0000-000000000006")!
        let idEmptyB = UUID(uuidString: "00000000-0000-0000-0000-000000000007")!

        let sharedThree = "SharedSecret-Three-Accounts!"
        let sharedTwo = "SharedSecret-Two-Accounts!"

        let creds = [
            makeCredential(id: id3, title: "C", password: sharedThree),
            makeCredential(id: id1, title: "A", password: sharedThree),
            makeCredential(id: id2, title: "B", password: sharedThree),
            makeCredential(id: id5, title: "E", password: sharedTwo),
            makeCredential(id: id4, title: "D", password: sharedTwo),
            makeCredential(id: idEmptyA, title: "Empty1", password: ""),
            makeCredential(id: idEmptyB, title: "Empty2", password: ""),
        ]

        guard case .reusedGroups(_, let groups) = VaultChatCommands.execute(.reusedPasswords, credentials: creds) else {
            Issue.record("Expected .reusedGroups")
            return
        }

        #expect(groups.count == 2)
        // Largest group first, IDs sorted deterministically.
        #expect(groups[0].credentialIDs == [id1, id2, id3])
        #expect(groups[1].credentialIDs == [id4, id5])

        // Verify SHA-256 of sorted UUIDs and zero password leakage.
        let expectedDigest = SHA256.hash(data: Data([id1, id2, id3].map(\.uuidString).joined(separator: ",").utf8))
            .map { String(format: "%02x", $0) }.joined()
        #expect(groups[0].id == expectedDigest)
        #expect(!groups[0].id.contains(sharedThree))
        #expect(!groups[1].id.contains(sharedTwo))

        // Same IDs with a different shared password produce the exact same opaque group ID.
        let differentPasswordSameAccounts = [
            makeCredential(id: id2, title: "B", password: "CompletelyDifferentSharedPassword!"),
            makeCredential(id: id1, title: "A", password: "CompletelyDifferentSharedPassword!"),
            makeCredential(id: id3, title: "C", password: "CompletelyDifferentSharedPassword!"),
        ]
        if case .reusedGroups(_, let altGroups) = VaultChatCommands.execute(.reusedPasswords, credentials: differentPasswordSameAccounts) {
            #expect(altGroups.count == 1)
            #expect(altGroups[0].id == groups[0].id)
        } else { Issue.record("Expected .reusedGroups") }
    }

    @Test func weakAndOldPasswordsIgnoreEmptyAndBoundLongScan() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let veryOld = now.addingTimeInterval(-500 * 86_400)
        let recent = now.addingTimeInterval(-10 * 86_400)

        let weak = makeCredential(title: "Weak", password: "password", passwordDate: recent)
        let short = makeCredential(title: "Short", password: "Ab1!c2", passwordDate: recent)
        let emptyOld = makeCredential(title: "Empty", password: "", passwordDate: veryOld)
        let strongOld = makeCredential(title: "StrongOld", password: "K9$mP2!vQ8#xL4@nR7&w", passwordDate: veryOld)
        let hugeRepeated = makeCredential(title: "HugeRepeat", password: String(repeating: "a", count: 5_000), passwordDate: recent)
        let hugeStrong = makeCredential(title: "HugeStrong", password: String(repeating: "Ab1!Cd2@Ef3#Gh4$", count: 100), passwordDate: recent)

        let creds = [weak, short, emptyOld, strongOld, hugeRepeated, hugeStrong]

        if case .credentials(_, let weakIDs, _) = VaultChatCommands.execute(.weakPasswords, credentials: creds, now: now) {
            #expect(weakIDs.contains(weak.id))
            #expect(weakIDs.contains(short.id))
            #expect(weakIDs.contains(hugeRepeated.id))
            #expect(!weakIDs.contains(emptyOld.id))
            #expect(!weakIDs.contains(strongOld.id))
            #expect(!weakIDs.contains(hugeStrong.id))
        } else { Issue.record("Expected .credentials") }

        if case .credentials(_, let oldIDs, _) = VaultChatCommands.execute(.oldPasswords(days: 365), credentials: creds, now: now) {
            #expect(oldIDs == [strongOld.id])
        } else { Issue.record("Expected .credentials") }
    }

    @Test func insecureHTTPExcludesLoopbackAndLocalHosts() {
        let insecure = makeCredential(title: "PlainSite", urls: ["http://example.com/login"])
        let insecureSubLocal = makeCredential(title: "SubLocal", urls: ["http://sub.local.example.com"])
        let httpsSite = makeCredential(title: "SecureSite", urls: ["https://example.com"])
        let bareDomain = makeCredential(title: "BareDomain", urls: ["example.com"])
        let localhost = makeCredential(title: "Localhost", urls: ["http://localhost:3000"])
        let ipv4Loopback = makeCredential(title: "LoopbackV4", urls: ["http://127.0.0.1:8080/admin"])
        let ipv6Loopback = makeCredential(title: "LoopbackV6", urls: ["http://[::1]:8000"])
        let dotLocal = makeCredential(title: "Router", urls: ["http://router.local"])
        let dotLocalhost = makeCredential(title: "DevApp", urls: ["http://app.localhost:5173"])

        let creds = [insecure, insecureSubLocal, httpsSite, bareDomain, localhost, ipv4Loopback, ipv6Loopback, dotLocal, dotLocalhost]

        if case .credentials(_, let items, _) = VaultChatCommands.execute(.insecureHTTP, credentials: creds) {
            #expect(items == [insecure.id, insecureSubLocal.id])
        } else { Issue.record("Expected .credentials") }
    }

    @Test func generatesClampedPasswordsAndPassphrasesAndHelp() {
        if case .generated(let secret, let detail) = VaultChatCommands.execute(.generatePassword(length: 2), credentials: []) {
            #expect(secret.count == 8)
            #expect(detail.contains("8"))
        } else { Issue.record("Expected .generated") }

        if case .generated(let secret, let detail) = VaultChatCommands.execute(.generatePassword(length: 200), credentials: []) {
            #expect(secret.count == 128)
            #expect(detail.contains("128"))
        } else { Issue.record("Expected .generated") }

        if case .generated(let secret, let detail) = VaultChatCommands.execute(.generatePassphrase(words: 1), credentials: []) {
            #expect(secret.split(separator: "-").count == 3)
            #expect(detail.contains("3"))
        } else { Issue.record("Expected .generated") }

        if case .generated(let secret, let detail) = VaultChatCommands.execute(.generatePassphrase(words: 99), credentials: []) {
            #expect(secret.split(separator: "-").count == 12)
            #expect(detail.contains("12"))
        } else { Issue.record("Expected .generated") }

        if case .help(let examples) = VaultChatCommands.execute(.help, credentials: []) {
            #expect(!examples.isEmpty)
        } else { Issue.record("Expected .help") }
    }
}
