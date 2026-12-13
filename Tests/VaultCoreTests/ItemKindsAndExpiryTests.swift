import Foundation
import Testing
@testable import VaultCore

private func fastKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

@Suite struct ItemKindsAndExpiryTests {
    @Test func legacyV1JSONDecodesNewFieldsAtStampZero() throws {
        let id = UUID()
        let node = UUID()
        let legacyJSON = """
        {
          "id": "\(id.uuidString)",
          "title": { "value": "Legacy Login", "stamp": { "millis": 1700000000000, "counter": 0, "node": "\(node.uuidString)" } },
          "urls": { "value": ["https://example.com"], "stamp": { "millis": 1700000000000, "counter": 0, "node": "\(node.uuidString)" } },
          "username": { "value": "alice", "stamp": { "millis": 1700000000000, "counter": 0, "node": "\(node.uuidString)" } },
          "password": { "value": "s3cr3t", "stamp": { "millis": 1700000000000, "counter": 0, "node": "\(node.uuidString)" } },
          "notes": { "value": "", "stamp": { "millis": 1700000000000, "counter": 0, "node": "\(node.uuidString)" } },
          "totpSecret": { "value": "", "stamp": { "millis": 1700000000000, "counter": 0, "node": "\(node.uuidString)" } },
          "customFields": { "value": [], "stamp": { "millis": 1700000000000, "counter": 0, "node": "\(node.uuidString)" } },
          "tags": { "value": ["work"], "stamp": { "millis": 1700000000000, "counter": 0, "node": "\(node.uuidString)" } },
          "favorite": { "value": false, "stamp": { "millis": 1700000000000, "counter": 0, "node": "\(node.uuidString)" } },
          "passwordHistory": [],
          "deleted": { "value": false, "stamp": { "millis": 1700000000000, "counter": 0, "node": "\(node.uuidString)" } }
        }
        """

        let decoded = try JSONDecoder().decode(Credential.self, from: Data(legacyJSON.utf8))
        #expect(decoded.id == id)
        #expect(decoded.title.value == "Legacy Login")
        #expect(decoded.kind == Versioned(value: .login, stamp: .zero))
        #expect(decoded.expiresAt == Versioned(value: nil, stamp: .zero))
        #expect(decoded.wifi == Versioned(value: nil, stamp: .zero))
        #expect(decoded.card == Versioned(value: nil, stamp: .zero))
        #expect(decoded.identity == Versioned(value: nil, stamp: .zero))
        #expect(decoded.bankAccount == Versioned(value: nil, stamp: .zero))

        // Re-encoding and decoding preserves exact equality.
        let roundTripped = try JSONDecoder().decode(Credential.self, from: JSONEncoder().encode(decoded))
        #expect(roundTripped == decoded)
    }

    @Test func allSixItemKindsPersistThroughVaultRoundTrip() throws {
        let vault = try UnlockedVault.create(password: "master", kdf: fastKDF())
        let expiry = Date(timeIntervalSince1970: 1_900_000_123.789)
        let expectedExpiry = Date(timeIntervalSince1970: 1_900_000_123)

        let login = vault.add(CredentialDraft(title: "Mail", username: "a@example.com", password: "pw1"))
        let note = vault.add(CredentialDraft(title: "Recovery Codes", notes: "**Backup**\n- code1", kind: .secureNote))
        let wifi = vault.add(CredentialDraft(
            title: "Home Wi-Fi",
            password: "wifi-pass-42",
            kind: .wifi,
            wifi: WiFiDetails(ssid: "HomeNet", security: .wpa, hidden: true)
        ))
        let card = vault.add(CredentialDraft(
            title: "Corporate Card",
            kind: .card,
            expiresAt: expiry,
            card: CardDetails(
                cardholderName: "Alex Rivera",
                number: "4111 1111 1111 1234",
                expiryMonth: 8,
                expiryYear: 2029,
                cvv: "987",
                brand: "Visa"
            )
        ))
        let identity = vault.add(CredentialDraft(
            title: "Passport",
            kind: .identity,
            expiresAt: expiry,
            identity: IdentityDetails(
                fullName: "Alex Rivera",
                email: "alex@example.com",
                phone: "+1-555-0100",
                address: "100 Main St",
                documentNumber: "P-99887766"
            )
        ))
        let bank = vault.add(CredentialDraft(
            title: "Checking",
            kind: .bankAccount,
            bankAccount: BankAccountDetails(
                bankName: "First National",
                accountHolder: "Alex Rivera",
                accountNumber: "0011223344",
                routingNumber: "021000021",
                iban: "DE89370400440532013000",
                swiftBIC: "COBADEFFXXX"
            )
        ))

        // Login keeps Stamp.zero for unset optional fields.
        #expect(login.kind == Versioned(value: .login, stamp: .zero))
        #expect(login.expiresAt == Versioned(value: nil, stamp: .zero))
        #expect(login.wifi == Versioned(value: nil, stamp: .zero))

        // Whole-second normalization on init.
        #expect(card.expiresAt.value == expectedExpiry)

        // Vault serialization round-trip preserves every kind & structured detail.
        let reopened = try UnlockedVault.open(try vault.serialized(), password: "master")
        #expect(reopened[login.id]?.kind.value == .login)
        #expect(reopened[note.id]?.kind.value == .secureNote)
        #expect(reopened[note.id]?.notes.value == "**Backup**\n- code1")
        #expect(reopened[wifi.id]?.wifi.value == WiFiDetails(ssid: "HomeNet", security: .wpa, hidden: true))
        #expect(reopened[wifi.id]?.password.value == "wifi-pass-42")
        #expect(reopened[card.id]?.card.value?.cvv == "987")
        #expect(reopened[card.id]?.expiresAt.value == expectedExpiry)
        #expect(reopened[identity.id]?.identity.value?.documentNumber == "P-99887766")
        #expect(reopened[bank.id]?.bankAccount.value?.iban == "DE89370400440532013000")

        // CredentialDraft round-trip and isEmpty checks across kinds.
        #expect(CredentialDraft(reopened[wifi.id]!).wifi?.ssid == "HomeNet")
        #expect(CredentialDraft(kind: .secureNote).isEmpty)
        #expect(!CredentialDraft(notes: "hello", kind: .secureNote).isEmpty)
        #expect(CredentialDraft(kind: .wifi).isEmpty)
        #expect(!CredentialDraft(kind: .wifi, wifi: WiFiDetails(ssid: "Cafe")).isEmpty)
        #expect(CredentialDraft(kind: .card).isEmpty)
        #expect(!CredentialDraft(kind: .card, card: CardDetails(brand: "Visa")).isEmpty)
        #expect(CredentialDraft(kind: .identity).isEmpty)
        #expect(!CredentialDraft(kind: .identity, identity: IdentityDetails(fullName: "Sam")).isEmpty)
        #expect(CredentialDraft(kind: .bankAccount).isEmpty)
        #expect(!CredentialDraft(kind: .bankAccount, bankAccount: BankAccountDetails(bankName: "Bank")).isEmpty)
    }

    @Test func expiresAtNormalizesToWholeSecondsInInitAndApply() throws {
        var clock = HybridClock()
        let t1 = Date(timeIntervalSince1970: 1_850_000_000.999)
        let t2 = Date(timeIntervalSince1970: 1_860_000_000.456)
        var cred = Credential(id: UUID(), draft: CredentialDraft(title: "Cert", expiresAt: t1), stamp: clock.now())
        #expect(cred.expiresAt.value == Date(timeIntervalSince1970: 1_850_000_000))

        let encoded1 = try JSONEncoder().encode(cred)
        let decoded1 = try JSONDecoder().decode(Credential.self, from: encoded1)
        #expect(decoded1 == cred)

        var draft = CredentialDraft(cred)
        draft.expiresAt = t2
        let editStamp = clock.now()
        cred.apply(draft, stamp: editStamp)
        #expect(cred.expiresAt.value == Date(timeIntervalSince1970: 1_860_000_000))
        #expect(cred.expiresAt.stamp == editStamp)
        #expect(cred.lastModified == editStamp)

        // Applying an equivalent fractional date within the same second does not advance the stamp.
        var sameSecondDraft = CredentialDraft(cred)
        sameSecondDraft.expiresAt = Date(timeIntervalSince1970: 1_860_000_000.888)
        cred.apply(sameSecondDraft, stamp: clock.now())
        #expect(cred.expiresAt.stamp == editStamp)
    }

    @Test func crdtMergeConvergesAndTombstoneWipesAllStructuredFields() {
        var clockA = HybridClock()
        var clockB = HybridClock()
        let id = UUID()
        let baseStamp = clockA.now(wallMillis: 1_000)
        let base = Credential(
            id: id,
            draft: CredentialDraft(
                title: "Office Wi-Fi",
                password: "old-pass",
                kind: .wifi,
                expiresAt: Date(timeIntervalSince1970: 1_900_000_000),
                wifi: WiFiDetails(ssid: "Office", security: .wpa, hidden: false)
            ),
            stamp: baseStamp
        )

        var replicaA = base
        var draftA = CredentialDraft(replicaA)
        draftA.wifi = WiFiDetails(ssid: "Office-5G", security: .wpa, hidden: true)
        draftA.card = CardDetails(cardholderName: "Pat", number: "5555111122223333", cvv: "123", brand: "MC")
        draftA.identity = IdentityDetails(fullName: "Pat", documentNumber: "ID-12345")
        draftA.bankAccount = BankAccountDetails(bankName: "Bank", accountNumber: "998877", iban: "GB29NWBK60161331926819")
        replicaA.apply(draftA, stamp: clockA.now(wallMillis: 2_000))

        var replicaB = base
        var draftB = CredentialDraft(replicaB)
        draftB.expiresAt = Date(timeIntervalSince1970: 1_950_000_000)
        draftB.notes = "Updated notes"
        replicaB.apply(draftB, stamp: clockB.now(wallMillis: 2_500))

        // Commutative merge keeps both non-conflicting edits.
        let ab = replicaA.merged(with: replicaB)
        let ba = replicaB.merged(with: replicaA)
        #expect(ab == ba)
        #expect(ab.wifi.value?.ssid == "Office-5G")
        #expect(ab.wifi.value?.hidden == true)
        #expect(ab.expiresAt.value == Date(timeIntervalSince1970: 1_950_000_000))
        #expect(ab.notes.value == "Updated notes")

        // Deleting concurrently on B and merging in either order wipes EVERY structured field & expiry.
        var deletedB = replicaB
        deletedB.markDeleted(stamp: clockB.now(wallMillis: 3_000))
        #expect(deletedB.deleted.value)
        #expect(deletedB.kind.value == .login)
        #expect(deletedB.expiresAt.value == nil)
        #expect(deletedB.wifi.value == nil)
        #expect(deletedB.card.value == nil)
        #expect(deletedB.identity.value == nil)
        #expect(deletedB.bankAccount.value == nil)

        // Even if A made a later edit to card/wifi before learning of the deletion, merge wipes values.
        var editedLateA = replicaA
        var lateDraft = CredentialDraft(editedLateA)
        lateDraft.card = CardDetails(number: "4000000000000002", cvv: "999")
        editedLateA.apply(lateDraft, stamp: clockA.now(wallMillis: 4_000))

        let merged1 = editedLateA.merged(with: deletedB)
        let merged2 = deletedB.merged(with: editedLateA)
        #expect(merged1 == merged2)
        #expect(merged1.deleted.value)
        #expect(merged1.kind.value == .login)
        #expect(merged1.expiresAt.value == nil)
        #expect(merged1.wifi.value == nil)
        #expect(merged1.card.value == nil)
        #expect(merged1.identity.value == nil)
        #expect(merged1.bankAccount.value == nil)
        #expect(merged1.password.value.isEmpty)
    }

    @Test func wifiQRCodeEscapingOrderAndPayloadFormats() {
        // Backslash MUST be escaped before ; , : " so added backslashes are not double-escaped.
        #expect(WiFiQRCode.escape(#"a\b;c,d:e"f"#) == #"a\\b\;c\,d\:e\"f"#)
        #expect(WiFiQRCode.escape(#"\;"#) == #"\\\;"#)

        let wpa = WiFiQRCode.payload(
            ssid: #"Studio\5G;Guest"#,
            password: #"p:a,s"s;\"#,
            security: .wpa,
            hidden: true
        )
        #expect(wpa == #"WIFI:T:WPA;S:Studio\\5G\;Guest;P:p\:a\,s\"s\;\\;H:true;;"#)

        let wep = WiFiQRCode.payload(ssid: "Legacy", password: "12345", security: .wep, hidden: false)
        #expect(wep == "WIFI:T:WEP;S:Legacy;P:12345;H:false;;")

        // Open networks never embed a passphrase.
        let open = WiFiQRCode.payload(ssid: "Airport", password: "ignored", security: .nopass, hidden: false)
        #expect(open == "WIFI:T:nopass;S:Airport;P:;H:false;;")

        let viaDetails = WiFiQRCode.payload(
            for: WiFiDetails(ssid: "Lab:Net", security: .wpa, hidden: false),
            password: "secret"
        )
        #expect(viaDetails == #"WIFI:T:WPA;S:Lab\:Net;P:secret;H:false;;"#)
    }

    @Test func expiryClassificationAndSummaryExcludeDeletedItems() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day: TimeInterval = 86_400

        #expect(ExpiryStatus.evaluate(now, now: now) == .expired(daysAgo: 0))
        #expect(ExpiryStatus.evaluate(now.addingTimeInterval(-3_600), now: now) == .expired(daysAgo: 0))
        #expect(ExpiryStatus.evaluate(now.addingTimeInterval(-5 * day), now: now) == .expired(daysAgo: 5))
        #expect(ExpiryStatus.evaluate(now.addingTimeInterval(12 * 3_600), now: now) == .expiringSoon(daysRemaining: 1))
        #expect(ExpiryStatus.evaluate(now.addingTimeInterval(30 * day), now: now) == .expiringSoon(daysRemaining: 30))
        #expect(ExpiryStatus.evaluate(now.addingTimeInterval(31 * day), now: now) == .valid(daysRemaining: 31))

        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let expired = vault.add(CredentialDraft(title: "Old Card", kind: .card, expiresAt: now.addingTimeInterval(-2 * day)))
        let soon = vault.add(CredentialDraft(title: "Passport", kind: .identity, expiresAt: now.addingTimeInterval(10 * day)))
        let valid = vault.add(CredentialDraft(title: "Future", kind: .card, expiresAt: now.addingTimeInterval(90 * day)))
        let noExpiry = vault.add(CredentialDraft(title: "Evergreen", username: "u", password: "p"))
        let deletedExpired = vault.add(CredentialDraft(title: "Deleted Expired", kind: .card, expiresAt: now.addingTimeInterval(-10 * day)))
        try vault.delete(deletedExpired.id)

        // Include tombstones via changes(since: 0) to prove ExpirySummary explicitly filters deleted records.
        let allRecords = vault.changes(since: 0)
        #expect(allRecords.count == 5)
        let summary = ExpirySummary.summarize(allRecords, now: now)
        #expect(summary.expiredCount == 1)
        #expect(summary.expiringSoonCount == 1)
        #expect(summary.expiredIDs == [expired.id])
        #expect(summary.expiringSoonIDs == [soon.id])
        #expect(summary.totalAttentionCount == 2)
        #expect(summary.hasAttentionItems)

        // Direct credential expiryStatus helper returns nil for deleted/no-expiry records.
        #expect(expired.expiryStatus(now: now) == .expired(daysAgo: 2))
        #expect(soon.expiryStatus(now: now) == .expiringSoon(daysRemaining: 10))
        #expect(valid.expiryStatus(now: now) == .valid(daysRemaining: 90))
        #expect(noExpiry.expiryStatus(now: now) == nil)
        let tombstone = allRecords.first { $0.id == deletedExpired.id }!
        #expect(tombstone.expiryStatus(now: now) == nil)
    }

    @Test func structuredPayloadsRedactSecretsInDescriptions() {
        let card = CardDetails(
            cardholderName: "Jordan Lee",
            number: "4242-4242-4242-4242",
            expiryMonth: 12,
            expiryYear: 2028,
            cvv: "731",
            brand: "Visa"
        )
        for text in [String(describing: card), String(reflecting: card)] {
            #expect(!text.contains("4242-4242-4242-4242"))
            #expect(!text.contains("731"))
            #expect(text.contains("<redacted>"))
            #expect(text.contains("Jordan Lee"))
        }

        let identity = IdentityDetails(
            fullName: "Jordan Lee",
            email: "jordan@example.com",
            phone: "555-0199",
            address: "42 Oak Ave",
            documentNumber: "DOC-SECRET-9001"
        )
        for text in [String(describing: identity), String(reflecting: identity)] {
            #expect(!text.contains("DOC-SECRET-9001"))
            #expect(text.contains("<redacted>"))
            #expect(text.contains("Jordan Lee"))
        }

        let bank = BankAccountDetails(
            bankName: "Civic Credit Union",
            accountHolder: "Jordan Lee",
            accountNumber: "887766554433",
            routingNumber: "021000021",
            iban: "FR7630006000011234567890189",
            swiftBIC: "BNPAFRPP"
        )
        for text in [String(describing: bank), String(reflecting: bank)] {
            #expect(!text.contains("887766554433"))
            #expect(!text.contains("FR7630006000011234567890189"))
            #expect(text.contains("<redacted>"))
            #expect(text.contains("Civic Credit Union"))
        }
    }
}
