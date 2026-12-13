import CryptoKit
import Foundation
import Testing
@testable import VaultCore

/// Cheap KDF so tests run fast; production uses KDFParams.standard().
private func fastKDF() -> KDFParams { KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: randomBytes(16)) }

@Suite struct CryptoTests {
    @Test func argon2idMatchesReferenceVector() throws {
        // phc-winner-argon2 src/test.c: Argon2id, t=2, m=2^16, p=1, "password" / "somesalt".
        let params = KDFParams(memoryKiB: 1 << 16, iterations: 2, parallelism: 1, salt: Data("somesalt".utf8))
        let hex = try params.deriveKey(password: "password").rawData.map { String(format: "%02x", $0) }.joined()
        #expect(hex == "09316115d5cf24ed5a15a31a3ba326e5cf32edc24702987c02b6566f61913cf7")
    }

    @Test func composedAndDecomposedPasswordsDeriveSameKey() throws {
        let params = fastKDF()
        let nfc = "mật khẩu".precomposedStringWithCanonicalMapping
        let nfd = "mật khẩu".decomposedStringWithCanonicalMapping
        #expect(Array(nfc.utf8) != Array(nfd.utf8))
        #expect(try params.deriveKey(password: nfc) == params.deriveKey(password: nfd))
    }

    @Test func roundTripsAndRejectsWrongPasswordOrKey() throws {
        let vault = try UnlockedVault.create(password: "correct horse", kdf: fastKDF())
        let c = vault.add(CredentialDraft(title: "GitHub", urls: ["https://github.com"], username: "me", password: "s3cret",
                                          customFields: [CustomField(name: "PIN", value: "1234", isSecret: true)], tags: ["dev"]))
        let data = try vault.serialized()

        #expect(!String(decoding: data, as: UTF8.self).contains("s3cret"))
        let reopened = try UnlockedVault.open(data, password: "correct horse")
        #expect(reopened[c.id] == c)
        #expect(reopened.sequence == vault.sequence)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) { try UnlockedVault.open(data, password: "wrong") }
        #expect(try UnlockedVault.open(data, vaultKey: vault.vaultKeyData)[c.id] == c)
    }

    @Test func wrongVaultKeyIsRejectedEvenForEmptyVault() throws {
        let empty = try UnlockedVault.create(password: "pw", kdf: fastKDF()).serialized()
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(empty, vaultKey: SymmetricKey(size: .bits256).rawData)
        }
    }

    @Test func changePasswordReplacesOldOne() throws {
        let vault = try UnlockedVault.create(password: "old", kdf: fastKDF())
        vault.add(CredentialDraft(title: "x", password: "p"))
        try vault.changePassword(to: "new", kdf: fastKDF())
        let data = try vault.serialized()
        #expect(throws: VaultError.wrongPasswordOrCorrupted) { try UnlockedVault.open(data, password: "old") }
        #expect(try UnlockedVault.open(data, password: "new").credentials.count == 1)
    }

    @Test func detectsTamperingAndRecordSwapping() throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        vault.add(CredentialDraft(title: "a", password: "1"))
        vault.add(CredentialDraft(title: "b", password: "2"))
        let original = try JSONDecoder().decode(VaultFile.self, from: vault.serialized())

        var flipped = original
        flipped.records[0].box[20] ^= 0x01
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(JSONEncoder().encode(flipped), password: "pw")
        }

        var swapped = original
        (swapped.records[0].box, swapped.records[1].box) = (original.records[1].box, original.records[0].box)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(JSONEncoder().encode(swapped), password: "pw")
        }
    }
}

@Suite struct SyncTests {
    /// Two devices that share one vault and one record.
    private func pair() throws -> (UnlockedVault, UnlockedVault, UUID) {
        let a = try UnlockedVault.create(password: "a", kdf: fastKDF())
        let b = try UnlockedVault.join(a.identity)
        let c = a.add(CredentialDraft(title: "Mail", username: "me", password: "one"))
        b.merge(a.changes(since: 0))
        return (a, b, c.id)
    }

    private func sync(_ x: UnlockedVault, _ y: UnlockedVault) {
        let fromX = x.changes(since: 0), fromY = y.changes(since: 0)
        y.merge(fromX); x.merge(fromY)
    }

    private func edit(_ v: UnlockedVault, _ id: UUID, _ change: (inout CredentialDraft) -> Void) throws {
        var d = CredentialDraft(v[id]!); change(&d); try v.update(id, to: d)
    }

    @Test func concurrentEditsToDifferentFieldsBothSurvive() throws {
        let (a, b, id) = try pair()
        try edit(a, id) { $0.password = "two" }
        try edit(b, id) { $0.notes = "recovery codes in drawer" }
        sync(a, b)
        #expect(a[id] == b[id])
        #expect(a[id]?.password.value == "two")
        #expect(a[id]?.notes.value == "recovery codes in drawer")
    }

    @Test func passwordLosingConcurrentEditIsKeptInHistory() throws {
        let (a, b, id) = try pair()
        try edit(a, id) { $0.password = "set-on-mac" }
        try edit(b, id) { $0.password = "set-on-phone" }
        sync(a, b)
        #expect(a[id] == b[id])
        let winner = a[id]!.password.value
        let loser = winner == "set-on-mac" ? "set-on-phone" : "set-on-mac"
        #expect(Set(a[id]!.passwordHistory.map(\.password)) == [loser, "one"])
        #expect(b.merge(a.changes(since: 0)).isEmpty, "repeat sync must not change anything")
    }

    @Test func laterEditOfSameFieldWinsInEitherMergeOrder() throws {
        let (a, b, id) = try pair()
        try edit(a, id) { $0.password = "from-a" }
        b.merge(a.changes(since: 0)) // b has now seen a's edit, so b's next edit is later
        try edit(b, id) { $0.password = "from-b" }

        let aFirst = try UnlockedVault.join(a.identity)
        aFirst.merge(a.changes(since: 0)); aFirst.merge(b.changes(since: 0))
        let bFirst = try UnlockedVault.join(a.identity)
        bFirst.merge(b.changes(since: 0)); bFirst.merge(a.changes(since: 0))
        #expect(aFirst[id]?.password.value == "from-b")
        #expect(bFirst[id] == aFirst[id])
        #expect(aFirst[id]!.passwordHistory.map(\.password) == ["from-a", "one"])
    }

    @Test func deletionPropagatesAndWipesConcurrentEdits() throws {
        let (a, b, id) = try pair()
        try edit(b, id) { $0.password = "edited-while-deleted" }
        try a.delete(id)
        sync(a, b)
        #expect(b[id] == nil && b.credentials.isEmpty)
        let tombstones = a.changes(since: 0) + b.changes(since: 0)
        #expect(tombstones.allSatisfy { $0.password.value.isEmpty && $0.passwordHistory.isEmpty },
                "tombstone must not keep any secret")
        #expect(b.merge(a.changes(since: 0)).isEmpty)
    }

    @Test func incrementalPullAndRelayThroughThirdDevice() throws {
        let (a, b, _) = try pair()
        let c = try UnlockedVault.join(a.identity)
        let cPulledFromB = b.sequence
        c.merge(b.changes(since: 0))

        let fresh = a.add(CredentialDraft(title: "New"))
        #expect(a.changes(since: a.sequence - 1).map(\.id) == [fresh.id])

        b.merge(a.changes(since: 0))         // A's new record reaches B...
        let relayed = b.changes(since: cPulledFromB)
        #expect(relayed.map(\.id) == [fresh.id]) // ...and B forwards it to C even though A made it
        c.merge(relayed)
        #expect(c[fresh.id] != nil)
    }

    @Test func masterPasswordChangeSyncs() throws {
        let (a, b, _) = try pair()
        try a.changePassword(to: "new master", kdf: fastKDF())
        #expect(b.mergePasswordKey(a.passwordKey))
        #expect(try UnlockedVault.open(b.serialized(), password: "new master").credentials.count == 1)
    }

    @Test func forgedOrReplayedPasswordWrappingIsNotAdopted() throws {
        let (a, b, _) = try pair()
        let original = a.passwordKey
        try a.changePassword(to: "new master", kdf: fastKDF())
        #expect(b.mergePasswordKey(a.passwordKey))

        // Someone who can write the file but has no vault key: junk with a far-future stamp...
        var future = a.passwordKey.stamp
        future.millis += 10 * 365 * 86_400_000
        var junk = a.passwordKey
        junk.stamp = future
        junk.value.sealed = Data(repeating: 7, count: junk.value.sealed.count)
        #expect(!b.mergePasswordKey(junk))
        // ...or the old password's wrapping brought back as if it were newer.
        var replayed = original
        replayed.stamp = future
        #expect(!b.mergePasswordKey(replayed))
        #expect(b.passwordKey == a.passwordKey)

        // A file whose wrapping was swapped does not open, even with the right vault key.
        var file = try JSONSerialization.jsonObject(with: b.serialized()) as! [String: Any]
        file["passwordKey"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(replayed))
        let tampered = try JSONSerialization.data(withJSONObject: file)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) { try UnlockedVault.open(tampered, vaultKey: b.vaultKeyData) }
    }

    @Test func kdfParametersBeyondTheLimitsAreRefusedBeforeRunning() {
        let huge = KDFParams(memoryKiB: .max, iterations: .max, parallelism: 1, salt: randomBytes(16))
        #expect(throws: VaultError.unsupportedKDF) { try huge.deriveKey(password: "p") }
    }

    @Test func joinRejectsInvalidVaultIdentity() throws {
        let a = try UnlockedVault.create(password: "a", kdf: fastKDF())
        let valid = a.identity
        #expect(valid.isValid)

        var shortKey = valid
        shortKey.vaultKey = Data(repeating: 1, count: 16)
        #expect(!shortKey.isValid)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) { _ = try UnlockedVault.join(shortKey) }

        var wrongVaultID = valid
        wrongVaultID.vaultID = UUID()
        #expect(!wrongVaultID.isValid)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) { _ = try UnlockedVault.join(wrongVaultID) }

        var tamperedTag = valid
        tamperedTag.passwordKey.value.tag[0] ^= 0xFF
        #expect(!tamperedTag.isValid)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) { _ = try UnlockedVault.join(tamperedTag) }
    }

    @Test func clockStaysMonotonicWhenWallClockGoesBack() {
        var clock = HybridClock()
        let s1 = clock.now(wallMillis: 1_000)
        let s2 = clock.now(wallMillis: 500)
        #expect(s2 > s1)
        clock.observe(Stamp(millis: 9_000, counter: 4, node: UUID()))
        #expect(clock.now(wallMillis: 1_000).millis == 9_000)
    }
}

@Suite struct TOTPTests {
    /// RFC 6238 appendix B, T = 59 s, 8 digits; seeds are the ASCII strings from the RFC.
    @Test(arguments: [
        (TOTP.Algorithm.sha1, "12345678901234567890", "94287082"),
        (.sha256, "12345678901234567890123456789012", "46119246"),
        (.sha512, "1234567890123456789012345678901234567890123456789012345678901234", "90693936"),
    ])
    func rfc6238Vectors(algorithm: TOTP.Algorithm, seed: String, expected: String) {
        let totp = TOTP(secret: Data(seed.utf8), algorithm: algorithm, digits: 8)
        #expect(totp.code(at: Date(timeIntervalSince1970: 59)) == expected)
    }

    @Test func parsesBase32AndURI() throws {
        // "12345678901234567890" in base32.
        let b32 = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
        #expect(TOTP(b32.lowercased())?.secret == Data("12345678901234567890".utf8))
        let uri = try #require(TOTP("otpauth://totp/X:me?secret=\(b32)&digits=8&period=60&algorithm=SHA1"))
        #expect(uri.digits == 8 && uri.period == 60)
        #expect(uri.code(at: Date(timeIntervalSince1970: 59)) == TOTP(secret: Data("12345678901234567890".utf8), digits: 8, period: 60)
            .code(at: Date(timeIntervalSince1970: 59)))
        #expect(TOTP("not base32!") == nil)
        #expect(TOTP("otpauth://hotp/X?secret=\(b32)") == nil)
    }

    @Test func steamCodesUseSteamAlphabet() throws {
        let steam = try #require(TOTP("otpauth://totp/Steam:me?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&encoder=steam"))
        let code = steam.code(at: Date(timeIntervalSince1970: 59))
        #expect(code.count == 5 && code.allSatisfy { "23456789BCDFGHJKMNPQRTVWXY".contains($0) })
    }
}

@Suite struct MatchingTests {
    @Test func fillsOnlySameSiteOrSubdomainAndNeverDowngrades() {
        #expect(URLMatcher.match(saved: "https://www.github.com/login", requested: "https://github.com/x") == .exact)
        #expect(URLMatcher.match(saved: "google.com", requested: "https://accounts.google.com") == .subdomain)
        #expect(URLMatcher.match(saved: "google.com", requested: "https://google.com.evil.io") == nil)
        #expect(URLMatcher.match(saved: "google.com", requested: "https://notgoogle.com") == nil)
        #expect(URLMatcher.match(saved: "https://bank.com", requested: "http://bank.com") == nil)
        #expect(URLMatcher.match(saved: "http://router.lan", requested: "https://router.lan") == .exact)
        // Another port is another origin, and may be another service on a shared host.
        #expect(URLMatcher.match(saved: "https://example.com", requested: "https://example.com:8443") == nil)
        #expect(URLMatcher.match(saved: "https://nas.lan:5001", requested: "https://nas.lan:5001/login") == .exact)
        #expect(URLMatcher.match(saved: "https://nas.lan:5001", requested: "https://nas.lan:5000") == nil)
        #expect(URLMatcher.match(saved: "example.com:443", requested: "https://example.com") == .exact)
        #expect(URLMatcher.site("https://nas.lan:5001/x")?.origin == "https://nas.lan:5001")
    }

    @Test func credentialsForURLRankExactFirst() throws {
        let v = try UnlockedVault.create(password: "p", kdf: fastKDF())
        let parent = v.add(CredentialDraft(title: "Google", urls: ["google.com"], username: "me"))
        let exact = v.add(CredentialDraft(title: "Workspace", urls: ["https://accounts.google.com"], username: "work"))
        v.add(CredentialDraft(title: "Other", urls: ["example.com"], username: "x"))
        #expect(v.credentials(matching: "https://accounts.google.com/signin").map(\.id) == [exact.id, parent.id])
    }

    @Test func duplicatesAndLearning() throws {
        let v = try UnlockedVault.create(password: "p", kdf: fastKDF())
        let gh = v.add(CredentialDraft(title: "GitHub", urls: ["https://github.com"], username: "Me@x.com", password: "a"))
        #expect(v.duplicates(of: CredentialDraft(urls: ["https://gist.github.com"], username: "me@x.com")).map(\.id) == [gh.id])
        #expect(v.duplicates(of: CredentialDraft(urls: ["https://github.com"], username: "other")).isEmpty)
        #expect(v.duplicates(of: CredentialDraft(title: "github", username: "me@x.com")).isEmpty, "no site and different shape")

        try v.learn(url: "https://github.enterprise.io/login", for: gh.id)
        try v.learn(url: "https://github.com/settings", for: gh.id) // already matches: no change
        try v.learn(url: "http://github.com/login", for: gh.id) // downgrade: ignored
        try v.learn(url: "http://other.example/login", for: gh.id) // http on https login: ignored
        #expect(v[gh.id]?.urls.value == ["https://github.com", "https://github.enterprise.io"])

        let httpOnly = v.add(CredentialDraft(title: "Router", urls: ["http://router.lan"], username: "admin"))
        try v.learn(url: "http://admin.lan/login", for: httpOnly.id)
        #expect(v[httpOnly.id]?.urls.value == ["http://router.lan", "http://admin.lan"])
    }

    @Test func urlNormalizationRejectsMalformedHostsAndPreservesPublicSuffixes() {
        #expect(URLMatcher.site("https://example.com...")?.host == "example.com")
        #expect(URLMatcher.site("https://...") == nil)
        #expect(URLMatcher.site("https://example..com") == nil)
        #expect(URLMatcher.site("https://.example.com") == nil)
        #expect(URLMatcher.site("javascript:alert(1)") == nil)
        #expect(URLMatcher.site("javascript:80/x") == nil)
        #expect(URLMatcher.site("mailto:alice@example.com") == nil)
        #expect(URLMatcher.site("data:text/html,hi") == nil)
        #expect(URLMatcher.site("file:///etc/passwd") == nil)

        // Never strip `www.` down to a TLD or 2-label public suffix.
        #expect(URLMatcher.site("https://www.com")?.host == "www.com")
        #expect(URLMatcher.site("https://www.co.uk")?.host == "www.co.uk")
        #expect(URLMatcher.site("https://www.com.au")?.host == "www.com.au")
        #expect(URLMatcher.site("https://www.github.io")?.host == "www.github.io")
        #expect(URLMatcher.match(saved: "https://www.co.uk", requested: "https://bank.co.uk") == nil)

        // Still strip `www.` for regular sites and 3-label domains.
        #expect(URLMatcher.site("https://www.github.com")?.host == "github.com")
        #expect(URLMatcher.site("https://www.example.co.uk")?.host == "example.co.uk")
    }
}

@Suite struct StoreTests {
    private func tempStore() -> VaultStore {
        VaultStore(directory: FileManager.default.temporaryDirectory.appending(path: "vaultkeep-\(UUID().uuidString)"))
    }

    @Test func backsUpPreviousVersionAtMostOncePerInterval() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let v = try UnlockedVault.create(password: "p", kdf: fastKDF())
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        try store.save(v, now: t0)                         // first save: nothing to back up
        v.add(CredentialDraft(title: "one"))
        try store.save(v, now: t0.addingTimeInterval(60))  // backs up the empty vault
        v.add(CredentialDraft(title: "two"))
        try store.save(v, now: t0.addingTimeInterval(120)) // within 15 min: no new backup
        #expect(try store.backups().count == 1)
        #expect(try store.newestBackupDate() == t0.addingTimeInterval(60))

        v.add(CredentialDraft(title: "three"))
        try store.save(v, now: t0.addingTimeInterval(60 + 15 * 60))
        let backups = try store.backups()
        #expect(backups.count == 2)
        #expect(try UnlockedVault.open(Data(contentsOf: backups[0]), password: "p").credentials.count == 2)
        #expect(try UnlockedVault.open(store.load(), password: "p").credentials.count == 3)
    }

    @Test func twoProcessesSavingTheSameFileKeepBothChanges() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let seed = try UnlockedVault.create(password: "p", kdf: fastKDF())
        let shared = seed.add(CredentialDraft(title: "Shared", username: "me", password: "old"))
        try store.save(seed)

        // The app and the AutoFill extension each open the file, then edit independently.
        let app = try UnlockedVault.open(store.load(), password: "p")
        let ext = try UnlockedVault.open(store.load(), password: "p")
        let peerWatermark = app.sequence // a paired phone has pulled everything up to here
        let fromApp = app.add(CredentialDraft(title: "From app"))
        try store.save(app)
        var d = CredentialDraft(ext[shared.id]!); d.password = "new"; try ext.update(shared.id, to: d)
        let absorbed = try store.save(ext)

        #expect(absorbed == [fromApp.id])
        let final = try UnlockedVault.open(store.load(), password: "p")
        #expect(final[fromApp.id] != nil)
        #expect(final[shared.id]?.password.value == "new")
        #expect(Set(final.changes(since: peerWatermark).map(\.id)) == [fromApp.id, shared.id],
                "the extension's edit must be numbered above everything the peer already pulled")
    }

    @Test func prunesToLimit() throws {
        var store = tempStore()
        store.backupLimit = 2
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let v = try UnlockedVault.create(password: "p", kdf: fastKDF())
        for i in 0..<5 {
            v.add(CredentialDraft(title: "\(i)"))
            try store.save(v, now: Date(timeIntervalSince1970: 1_800_000_000 + Double(i) * 3600))
        }
        #expect(try store.backups().count == 2)
    }
}

@Suite struct PasteParserTests {
    @Test func labeledBlock() {
        let r = PasteParser.parse("""
        Website: https://www.netflix.com/login
        Email: me@example.com
        Password: p@ss: word!
        """)
        #expect(r == [CredentialDraft(title: "netflix.com", urls: ["https://www.netflix.com/login"],
                                      username: "me@example.com", password: "p@ss: word!")])
    }

    /// Several labeled fields on one line, as people type them into chat messages.
    @Test func labelsOnOneLine() {
        #expect(PasteParser.parse("GitHub user: me@example.com pass: hunter2-Correct-Horse url: github.com")
            == [CredentialDraft(title: "GitHub", urls: ["https://github.com"], username: "me@example.com",
                                password: "hunter2-Correct-Horse")])
        #expect(PasteParser.parse("username=bob password=a b=c")
            == [CredentialDraft(username: "bob", password: "a b=c")])
        // One label stays one field, colons in the value included.
        #expect(PasteParser.parse("Password: p@ss: word!")
            == [CredentialDraft(password: "p@ss: word!")])
    }

    @Test func unlabeledSiteUserPassword() {
        #expect(PasteParser.parse("Netflix\nme@example.com\nhunter2")
            == [CredentialDraft(title: "Netflix", username: "me@example.com", password: "hunter2")])
        #expect(PasteParser.parse("github.com\njohn.smith\nhunter2")
            == [CredentialDraft(title: "github.com", urls: ["https://github.com"], username: "john.smith", password: "hunter2")])
    }

    @Test func passwordThatLooksLikeADomainStaysThePassword() {
        #expect(PasteParser.parse("site.com\nuser\np4ss.word")
            == [CredentialDraft(title: "site.com", urls: ["https://site.com"], username: "user", password: "p4ss.word")])
        #expect(PasteParser.parse("site.com\nme@x.com\nhunter2.io")
            == [CredentialDraft(title: "site.com", urls: ["https://site.com"], username: "me@x.com", password: "hunter2.io")])
    }

    @Test func comboLinesBecomeSeparateCredentials() {
        #expect(PasteParser.parse("alice@x.com:pw1\nbob | pw2")
            == [CredentialDraft(username: "alice@x.com", password: "pw1"), CredentialDraft(username: "bob", password: "pw2")])
    }

    @Test func blankLineSeparatedAccountsAndSharedHeader() {
        let two = PasteParser.parse("user: a\npass: 1\n\nuser: b\npass: 2")
        #expect(two.map(\.username) == ["a", "b"])

        let headerThenLogin = PasteParser.parse("AWS console\n\nuser = admin\npwd = Zx9!")
        #expect(headerThenLogin == [CredentialDraft(title: "AWS console", username: "admin", password: "Zx9!")])
    }

    @Test func otpauthURIIsKeptWhole() throws {
        let uri = "otpauth://totp/GitHub:me%40example.com?secret=jbswy3dpehpk3pxp&issuer=GitHub&digits=8"
        let r = PasteParser.parse("user: me\npassword: pw\n\(uri)")
        #expect(r.first?.totpSecret == uri)
        #expect(try #require(TOTP(r.first!.totpSecret)).digits == 8)
        #expect(r.first?.title == "GitHub")
        #expect(r.first?.username == "me")
    }

    @Test func nothingToSave() {
        #expect(PasteParser.parse("hello there\n\njust a sentence").isEmpty)
        #expect(PasteParser.parse("").isEmpty)
    }
}
