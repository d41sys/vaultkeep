import CryptoKit
import Foundation
import Testing
@testable import VaultCore

/// Cheap KDF so tests run fast; production uses KDFParams.standard().
func fastKDF() -> KDFParams { KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16)) }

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
        #expect(throws: VaultError.damaged) {
            try UnlockedVault.open(JSONEncoder().encode(flipped), password: "pw")
        }

        var swapped = original
        (swapped.records[0].box, swapped.records[1].box) = (original.records[1].box, original.records[0].box)
        #expect(throws: VaultError.damaged) {
            try UnlockedVault.open(JSONEncoder().encode(swapped), password: "pw")
        }
    }
}

@Suite struct SyncTests {
    /// Two devices that share one vault and one record.
    private func pair() throws -> (UnlockedVault, UnlockedVault, UUID) {
        let a = try UnlockedVault.create(password: "a", kdf: fastKDF())
        let b = UnlockedVault.join(a.identity)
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

        let aFirst = UnlockedVault.join(a.identity)
        aFirst.merge(a.changes(since: 0)); aFirst.merge(b.changes(since: 0))
        let bFirst = UnlockedVault.join(a.identity)
        bFirst.merge(b.changes(since: 0)); bFirst.merge(a.changes(since: 0))
        #expect(aFirst[id]?.password.value == "from-b")
        #expect(bFirst[id] == aFirst[id])
        #expect(aFirst[id]!.passwordHistory.map(\.password) == ["from-a", "one"])
    }

    @Test func removalForGoodPropagatesAndWipesConcurrentEdits() throws {
        let (a, b, id) = try pair()
        try edit(b, id) { $0.password = "edited-while-deleted" }
        try a.delete(id)
        a.remove([id])
        sync(a, b)
        #expect(b[id] == nil && b.credentials.isEmpty && b.recentlyDeleted.isEmpty)
        let tombstones = a.changes(since: 0) + b.changes(since: 0)
        #expect(tombstones.allSatisfy { $0.password.value.isEmpty && $0.passwordHistory.isEmpty },
                "tombstone must not keep any secret")
        #expect(b.merge(a.changes(since: 0)).isEmpty)
    }

    @Test func incrementalPullAndRelayThroughThirdDevice() throws {
        let (a, b, _) = try pair()
        let c = UnlockedVault.join(a.identity)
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
        #expect(throws: VaultError.damaged) { try UnlockedVault.open(tampered, vaultKey: b.vaultKeyData) }
    }

    @Test func kdfParametersBeyondTheLimitsAreRefusedBeforeRunning() {
        let huge = KDFParams(memoryKiB: .max, iterations: .max, parallelism: 1, salt: randomBytes(16))
        #expect(throws: VaultError.unsupportedKDF) { try huge.deriveKey(password: "p") }
        // One changed bit makes 0 of the usual 4.
        let changes: [(inout KDFParams) -> Void] = [
            { $0.iterations = 0 }, { $0.parallelism = 0 }, { $0.memoryKiB = 31 }, { $0.salt = Data(count: 7) },
        ]
        for change in changes {
            var small = KDFParams.standard()
            change(&small)
            #expect(throws: VaultError.unsupportedKDF) { try small.deriveKey(password: "p") }
        }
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

    @Test func wwwIsKeptWhereNoSiteWouldRemain() {
        #expect(URLMatcher.match(saved: "https://www.com", requested: "https://evil.com") == nil)
        #expect(URLMatcher.match(saved: "www.co.uk", requested: "https://evil.co.uk") == nil)
        #expect(URLMatcher.match(saved: "www.com", requested: "https://www.www.com") == .exact)
        #expect(URLMatcher.match(saved: "www.shop.co.uk", requested: "https://shop.co.uk") == .exact)
        for address in ["www.com", "www.co.uk", "www.www.com", "www.www.co.uk", "www.www.example.com"] {
            let site = URLMatcher.site(address)
            #expect(site.flatMap { URLMatcher.site($0.origin) } == site, "\(address)")
        }
    }

    @Test func rememberingASiteNeverAddsAPlainHTTPAddressToAnHTTPSLogin() throws {
        let v = try UnlockedVault.create(password: "p", kdf: fastKDF())
        let bank = v.add(CredentialDraft(title: "Bank", urls: ["https://bank.example"], username: "me", password: "a"))
        let bare = v.add(CredentialDraft(title: "Bare", urls: ["bare.example"], username: "me", password: "a"))
        for page in ["http://bank.example/login", "http://other.example"] {
            try v.learn(url: page, for: bank.id)
            try v.learn(url: page, for: bare.id)
        }
        #expect(v[bank.id]?.urls.value == ["https://bank.example"])
        #expect(v[bare.id]?.urls.value == ["bare.example"])
        #expect(v.credentials(matching: "http://bank.example").isEmpty)

        // A login without an https address has no protection to lose.
        let router = v.add(CredentialDraft(title: "Router", urls: ["http://router.lan"], username: "me", password: "a"))
        try v.learn(url: "http://192.168.0.1:8080/admin", for: router.id)
        #expect(v[router.id]?.urls.value == ["http://router.lan", "http://192.168.0.1:8080"])
    }

    @Test func listsAreForTheSiteAskedAboutAndNeverOfferAnHTTPSLoginOnHTTP() throws {
        let v = try UnlockedVault.create(password: "p", kdf: fastKDF())
        let shop = v.add(CredentialDraft(title: "Shop", urls: ["https://shop.example"], username: "me"))
        let nas = v.add(CredentialDraft(title: "NAS", urls: ["https://nas.lan:5001"], username: "me"))
        let router = v.add(CredentialDraft(title: "Router", urls: ["http://router.lan"], username: "me"))
        let both = v.add(CredentialDraft(title: "Printer", urls: ["https://printer.lan", "http://printer.lan"], username: "me"))
        let app = v.add(CredentialDraft(title: "App", username: "me"))
        let all = Set([shop, nas, router, both, app].map(\.id))

        func lists(_ pages: [String]) -> (matching: [UUID], others: Set<UUID>) {
            let lists = v.logins(offeredOn: pages)
            return (lists.matching.map(\.id), Set(lists.others.map(\.id)))
        }
        // A host name alone is https on the default port.
        #expect(lists(["shop.example"]).matching == [shop.id])
        #expect(lists(["nas.lan"]).matching == [])
        #expect(lists(["router.lan"]).matching == [router.id])
        // Subdomains match, look-alike hosts and other ports do not; all can still be picked by hand.
        #expect(lists(["https://pay.shop.example"]).matching == [shop.id])
        for page in ["https://shop.example.evil.io", "https://evilshop.example", "https://shop.example:8443", "https://nas.lan:5000"] {
            #expect(lists([page]).matching == [], "\(page)")
            #expect(lists([page]).others == all, "\(page)")
        }
        // Plain http offers no https login, unless an http address of it covers the page.
        #expect(lists(["http://shop.example"]) == ([], [router.id, app.id]))
        #expect(lists(["http://printer.lan"]) == ([both.id], [router.id, app.id]))
        #expect(lists([]) == ([], all))

        // Only a plain http page leaves logins out.
        #expect(Set(v.logins(offeredOn: ["http://shop.example"]).leftOut.map(\.id)) == [shop.id, nas.id, both.id])
        #expect(v.logins(offeredOn: ["https://shop.example:8443"]).leftOut.isEmpty)
    }

    @Test func aSuggestionIsAnsweredOnlyWhileItsLoginHasThatAddress() throws {
        let v = try UnlockedVault.create(password: "p", kdf: fastKDF())
        let id = v.add(CredentialDraft(title: "Shop", urls: ["https://www.shop.example/login"], username: "me")).id
        #expect(v.login(id, suggestedFor: "https://shop.example")?.id == id)
        // What an earlier version published: the host alone.
        #expect(v.login(id, suggestedFor: "shop.example")?.id == id)
        for other in ["http://shop.example", "https://shop.example:8443", "https://pay.shop.example", "https://example"] {
            #expect(v.login(id, suggestedFor: other) == nil, "\(other)")
        }
        for changed in ["http://shop.example", "https://shop.example:8443", "https://new.example"] {
            try v.update(id, to: CredentialDraft(title: "Shop", urls: [changed], username: "me"))
            #expect(v.login(id, suggestedFor: "https://shop.example") == nil, "\(changed)")
        }
        try v.update(id, to: CredentialDraft(title: "Shop", urls: ["https://shop.example"], username: "me"))
        try v.delete(id)
        #expect(v.login(id, suggestedFor: "https://shop.example") == nil)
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
        for title in ["github", " GitHub", "github.com", "www.github.com"] {
            #expect(v.duplicates(of: CredentialDraft(title: title, username: "me@x.com")).map(\.id) == [gh.id], "\(title)")
        }
        #expect(v.duplicates(of: CredentialDraft(title: "github", username: "me@x.com ")).map(\.id) == [gh.id], "as it is saved")
        for title in ["", "com", "git", "gist.github.com", "www", "www.github"] {
            #expect(v.duplicates(of: CredentialDraft(title: title, username: "me@x.com")).isEmpty, "\(title)")
        }
        #expect(v.duplicates(of: CredentialDraft(title: "github", username: "other")).isEmpty)
        #expect(v.duplicates(of: CredentialDraft(title: "GitHub", urls: ["https://example.com"], username: "me@x.com")).isEmpty)

        // A login lost from the vault is not still there because of another one's website.
        let other = try UnlockedVault.create(password: "p", kdf: fastKDF())
        let lost = other.add(CredentialDraft(title: "GitHub", username: "me@x.com", password: "old"))
        let same = other.add(CredentialDraft(urls: ["https://github.com"], username: "me@x.com", password: "old"))
        let app = other.add(CredentialDraft(title: "GitHub", urls: ["androidapp://com.github.android"], username: "me@x.com", password: "old"))
        #expect(v.stillHas([lost, same, app]) == [same.id])

        let work = v.add(CredentialDraft(title: "Work", urls: ["https://www.accounts.google.co.uk/x"], username: "me@x.com"))
        for title in ["work", "Google", "accounts", "accounts.google.co.uk"] {
            #expect(v.duplicates(of: CredentialDraft(title: title, username: "me@x.com")).map(\.id) == [work.id], "\(title)")
        }
        #expect(v.duplicates(of: CredentialDraft(title: "uk", username: "me@x.com")).isEmpty)

        try v.learn(url: "https://github.enterprise.io/login", for: gh.id)
        try v.learn(url: "https://github.com/settings", for: gh.id) // already matches: no change
        #expect(v[gh.id]?.urls.value == ["https://github.com", "https://github.enterprise.io"])
    }
}

@Suite struct NewLoginTests {
    /// "Save all" saves these.
    @Test func eachDraftIsComparedWithTheVaultAndTheDraftsBeforeIt() throws {
        let v = try UnlockedVault.create(password: "p", kdf: fastKDF())
        v.add(CredentialDraft(title: "GitHub", urls: ["https://github.com"], username: "me", password: "a"))
        let drafts = [
            CredentialDraft(title: "github", username: "me", password: "b"),                        // in the vault
            CredentialDraft(title: "Shop", urls: ["https://shop.example"], username: "me"),
            CredentialDraft(title: "Shop", urls: ["https://shop.example"], username: "me"),         // equal
            CredentialDraft(title: "shop", username: "Me", password: "x"),                          // the one before, without its site
            CredentialDraft(title: "Shop", username: "other"),
            CredentialDraft(username: "anna", password: "1"),
            CredentialDraft(username: "anna ", password: "1"),                                      // equal once cleaned up
            CredentialDraft(username: "anna", password: "2"),
            CredentialDraft(title: "Mail", username: "me", totpSecret: "not a secret!"),            // cannot be saved
            CredentialDraft(title: "Mail", username: "me"),
        ]
        #expect(v.newLogins(among: drafts) == [1, 4, 5, 7, 9])
        #expect(v.credentials.count == 1)

        for i in v.newLogins(among: drafts) { v.add(try drafts[i].cleaned()) }
        #expect(v.credentials.count == 6)
        // Pressing it again saves nothing, also of the drafts that were left out.
        #expect(v.newLogins(among: drafts).isEmpty)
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
        #expect(try store.datedBackups().map(\.date) == [t0.addingTimeInterval(60)])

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
        let fromApp = app.add(CredentialDraft(title: "From app"))
        try store.save(app)
        let peerWatermark = app.sequence // a paired phone has pulled everything up to here
        var d = CredentialDraft(ext[shared.id]!); d.password = "new"; try ext.update(shared.id, to: d)
        let absorbed = try store.save(ext)

        #expect(absorbed == [fromApp.id])
        let final = try UnlockedVault.open(store.load(), password: "p")
        #expect(final[fromApp.id] != nil)
        #expect(final[shared.id]?.password.value == "new")
        #expect(Set(final.changes(since: peerWatermark).map(\.id)) == [fromApp.id, shared.id],
                "the extension's edit must be numbered above everything the peer already pulled")
    }

    @Test func aChangeByAnotherProcessIsStillOfferedToAPeerThatIsAhead() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let app = try UnlockedVault.create(password: "p", kdf: fastKDF())
        try store.save(app)
        let ext = try UnlockedVault.open(store.load(), password: "p")
        let fromExtension = ext.add(CredentialDraft(title: "From extension"))
        try store.save(ext)

        // Meanwhile the app received several changes from a phone, which now holds everything up to the app's counter.
        let phone = UnlockedVault.join(app.identity)
        for i in 0..<3 { phone.add(CredentialDraft(title: "From phone \(i)")) }
        app.merge(phone.changes(since: 0))
        let phoneWatermark = app.sequence
        try store.save(app)

        #expect(app.changes(since: phoneWatermark).map(\.id).contains(fromExtension.id))
        let reopened = try UnlockedVault.open(store.load(), password: "p")
        #expect(reopened.changes(since: phoneWatermark).map(\.id).contains(fromExtension.id))
    }

    @Test func anOlderFilePutBackLeavesTheOpenVaultUnsaved() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let vault = try UnlockedVault.create(password: "p", kdf: fastKDF())
        try store.save(vault)
        let older = try store.load()
        vault.add(CredentialDraft(title: "Newer"))
        try store.save(vault)
        #expect(!vault.hasUnsavedChanges)

        try vault.absorb(older)

        #expect(vault.hasUnsavedChanges)
    }

    /// A peer may know the higher number, so it has to reach the file even if the file has the same contents.
    @Test func aRecordNumberedAboveTheFilesIsUnsaved() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let app = try UnlockedVault.create(password: "p", kdf: fastKDF())
        let login = app.add(CredentialDraft(title: "Login"))
        try store.save(app)
        let older = try store.load()
        for name in ["a", "b", "c"] { try app.update(login.id, to: CredentialDraft(title: "Login", username: name)) }
        try store.save(app)
        let known = app.sequence

        // The older file is put back, and another process goes on from there.
        Thread.sleep(forTimeInterval: 0.01) // so that its changes are the later ones
        let other = try UnlockedVault.open(older, password: "p")
        try other.update(login.id, to: CredentialDraft(title: "Login", username: "d"))
        let second = other.add(CredentialDraft(title: "Second"))
        for i in 0..<10 { try other.update(second.id, to: CredentialDraft(title: "Second", username: "\(i)")) }
        try app.absorb(other.serialized())

        #expect(app.credentials == other.credentials)
        #expect(app.sequence == other.sequence)
        #expect(app.changes(since: known).contains { $0.id == login.id })
        #expect(app.hasUnsavedChanges)
    }

    @Test func takingOverTheFilesChangesLeavesNothingUnsaved() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let app = try UnlockedVault.create(password: "p", kdf: fastKDF())
        let kept = app.add(CredentialDraft(title: "Kept"))
        try store.save(app)
        let ext = try UnlockedVault.open(store.load(), password: "p")
        for i in 0..<20 { ext.add(CredentialDraft(title: "From extension \(i)")) }
        try ext.changePassword(to: "q", kdf: fastKDF())
        try store.save(ext)

        try app.absorb(store.load())
        #expect(!app.hasUnsavedChanges)

        try app.delete(kept.id)
        try app.absorb(store.load())
        #expect(app.hasUnsavedChanges)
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

    /// The first line is the one Paste & Parse shows as its example.
    @Test(arguments: ["GitHub — https://github.com", "GitHub - https://github.com", "GitHub: https://github.com"])
    func aNameAndALinkOnOneLine(heading: String) {
        #expect(PasteParser.parse("\(heading)\nusername: alice@example.com\npassword: correct-horse")
            == [CredentialDraft(title: "GitHub", urls: ["https://github.com"], username: "alice@example.com",
                                password: "correct-horse")])
        // Without labels the heading still counts as the line above the password.
        #expect(PasteParser.parse("\(heading)\nhunter2-xyz")
            == [CredentialDraft(title: "GitHub", urls: ["https://github.com"], password: "hunter2-xyz")])
        #expect(PasteParser.parse("\(heading)\nalice\nhunter2-xyz")
            == [CredentialDraft(title: "GitHub", urls: ["https://github.com"], username: "alice", password: "hunter2-xyz")])
    }

    /// A website decides where the login is filled, so a link that only comes along must not become one.
    @Test(arguments: [
        "username: alice\npassword: x1y2z3\nReset password: https://help.example/reset",
        "username: alice\npassword: x1y2z3\n\nReset password: https://help.example/reset",
        "username: alice\npassword: x1y2z3\n\nHelp example: https://help.example/reset",
        "username: alice\npassword: x1y2z3\nHelp example: https://help.example/reset",
        "Reset password: https://help.example/reset\nusername: alice\npassword: x1y2z3",
        "Help: https://help.shop.co.uk/?to=https://help.example/reset\nusername: alice\npassword: x1y2z3",
        "GitHub\nalice\nHelp: https://help.example/reset\npassword: x1y2z3",
    ])
    func aLinkToHelpIsNoWebsite(text: String) throws {
        let drafts = PasteParser.parse(text)
        let draft = try #require(drafts.first)
        #expect(drafts.count == 1 && draft.urls.isEmpty)
        #expect(draft.username == "alice" || draft.title == "GitHub")
        #expect(draft.password == "x1y2z3")
        #expect((draft.title + "\n" + draft.notes).contains("https://help.example/reset"))
        let named = try #require(PasteParser.parse(text + "\nwebsite: https://github.com").first)
        #expect(named.urls == ["https://github.com"])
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

    @Test func aSeparatorInAPasswordStaysThere() {
        let drafts = PasteParser.parse("a@x.com:pw1\nb@x.com:pw:2\nc@x.com | p|w:3")
        #expect(drafts == [CredentialDraft(username: "a@x.com", password: "pw1"), CredentialDraft(username: "b@x.com", password: "pw:2"),
                           CredentialDraft(username: "c@x.com", password: "p|w:3")])
    }

    /// Whatever the order, no value is dropped, and no password or PIN is shown in clear.
    @Test func aValueWhosePlaceIsTakenIsAField() {
        func permutations(_ lines: [String]) -> [[String]] {
            lines.count < 2 ? [lines] : lines.indices.flatMap { index in
                var rest = lines
                let line = rest.remove(at: index)
                return permutations(rest).map { [line] + $0 }
            }
        }
        for lines in permutations(["Username: alice", "Email: alice@example.com", "Password: hunter2", "PIN: 9876", "Title: Bank", "Name: Second"]) {
            let drafts = PasteParser.parse(lines.joined(separator: "\n")), draft = drafts[0]
            #expect(drafts.count == 1 && draft.password == "hunter2")
            #expect(draft.customFields.contains(CustomField(name: "PIN", value: "9876", isSecret: true)))
            let clear = [draft.title, draft.username, draft.notes] + draft.customFields.filter { !$0.isSecret }.map(\.value)
            #expect(Set(clear).isSuperset(of: ["alice", "alice@example.com", "Bank", "Second"]), "\(lines)")
            #expect(!clear.contains { $0.contains("hunter2") || $0.contains("9876") })
        }
    }

    @Test func aLineInABlockOfItsOwnIsKept() {
        #expect(PasteParser.parse("GitHub\nuser: bob\npass: hunter2\n\nBackup code 1234-5678")
            == [CredentialDraft(title: "GitHub", username: "bob", password: "hunter2", notes: "Backup code 1234-5678")])
        // The address has its name already.
        #expect(PasteParser.parse("GitHub\nuser: bob\npass: hunter2\n\nhttps://github.com").map(\.notes) == [""])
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

@Suite struct VaultSummaryTests {
    @Test func theSummaryCountsTheItemsThereAreAndDatesTheLastChange() throws {
        let kdf = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16))
        let vault = try UnlockedVault.create(password: "correct horse", kdf: kdf)
        let kept = vault.add(CredentialDraft(title: "Kept"))
        let gone = vault.add(CredentialDraft(title: "Gone"))
        try vault.delete(gone.id)

        let summary = try UnlockedVault.open(vault.serialized(), password: "correct horse").summary

        // A deletion is a change, and what is in Recently Deleted does not count.
        #expect(summary.itemCount == 1)
        #expect(summary.lastChange > kept.lastModified.date || summary.lastChange == kept.lastModified.date)
        #expect(summary.lastChange == vault.changes(since: 0).map(\.lastModified).max()?.date)
    }

    @Test func aPasswordGeneratedSinceTheLastLoginChangeIsTheLastChange() throws {
        let kdf = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16))
        let vault = try UnlockedVault.create(password: "correct horse", kdf: kdf)
        let login = vault.add(CredentialDraft(title: "Kept"))
        let later = Stamp(millis: login.lastModified.millis + 60_000, counter: 0, node: UUID())
        let entry = GeneratedPassword(id: UUID(), password: "generated-1", site: "", stamp: later)

        let summary = try UnlockedVault.open(vault.serialized(adding: entry), password: "correct horse").summary

        #expect(summary.lastChange == later.date)
    }
}
