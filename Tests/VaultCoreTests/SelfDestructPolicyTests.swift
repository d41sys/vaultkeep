import Foundation
import Testing
@testable import VaultCore

private func fastKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

@Suite struct SelfDestructPolicyTests {
    @Test func codecRoundTripAndCanonicalEncoding() {
        let expires: Int64 = 1_800_000_000
        let policy = SelfDestructPolicy(
            expiresAtSeconds: expires,
            remainingReveals: 3,
            autoPurgeOnExpiry: false
        )
        let originalFields = [
            CustomField(name: "Account ID", value: "acct-42", isSecret: false),
            CustomField(name: "Recovery PIN", value: "9876", isSecret: true),
        ]

        let applied = SelfDestructPolicy.apply(policy, to: originalFields)
        #expect(applied.count == 3)
        #expect(SelfDestructPolicy.visibleCustomFields(in: applied) == originalFields)
        #expect(SelfDestructPolicy.read(from: applied) == policy)

        let storedField = applied.last!
        #expect(storedField.name == SelfDestructPolicy.fieldName)
        #expect(storedField.isSecret == false)
        // Canonical JSON has deterministically sorted keys.
        #expect(storedField.value == #"{"autoPurgeOnExpiry":false,"expiresAtSeconds":1800000000,"remainingReveals":3,"version":1}"#)

        // Expiry-only policy round-trips cleanly.
        let expiryOnly = SelfDestructPolicy(expiresAtSeconds: expires, remainingReveals: nil, autoPurgeOnExpiry: true)
        let expiryFields = SelfDestructPolicy.apply(expiryOnly, to: [])
        #expect(SelfDestructPolicy.read(from: expiryFields) == expiryOnly)

        // Burn-only policy round-trips cleanly.
        let burnOnly = SelfDestructPolicy(expiresAtSeconds: nil, remainingReveals: 1, autoPurgeOnExpiry: true)
        let burnFields = SelfDestructPolicy.apply(burnOnly, to: [])
        #expect(SelfDestructPolicy.read(from: burnFields) == burnOnly)
    }

    @Test func invalidPoliciesReturnNilSafely() {
        let invalidPayloads = [
            // Unsupported versions
            #"{"version":0,"remainingReveals":1,"autoPurgeOnExpiry":true}"#,
            #"{"version":2,"remainingReveals":1,"autoPurgeOnExpiry":true}"#,
            // Non-positive expiry timestamps
            #"{"version":1,"expiresAtSeconds":0,"autoPurgeOnExpiry":true}"#,
            #"{"version":1,"expiresAtSeconds":-500,"autoPurgeOnExpiry":true}"#,
            // Out-of-range reveal counts
            #"{"version":1,"remainingReveals":0,"autoPurgeOnExpiry":true}"#,
            #"{"version":1,"remainingReveals":-1,"autoPurgeOnExpiry":true}"#,
            #"{"version":1,"remainingReveals":11,"autoPurgeOnExpiry":true}"#,
            #"{"version":1,"remainingReveals":100,"autoPurgeOnExpiry":true}"#,
            // Empty policy (neither expiry nor burn-after-read)
            #"{"version":1,"autoPurgeOnExpiry":true}"#,
            // Malformed JSON
            #"not valid json"#,
            #""#,
        ]

        for payload in invalidPayloads {
            let fields = [CustomField(name: SelfDestructPolicy.fieldName, value: payload, isSecret: false)]
            #expect(SelfDestructPolicy.read(from: fields) == nil, "Expected nil for payload: \(payload)")
        }

        // Missing policy field returns nil.
        #expect(SelfDestructPolicy.read(from: [CustomField(name: "Other", value: "123")]) == nil)
    }

    @Test func applyDeduplicatesAndPreservesVisibleFields() {
        let first = CustomField(name: "Environment", value: "staging")
        let duplicateA = CustomField(name: SelfDestructPolicy.fieldName, value: #"{"version":1,"remainingReveals":2,"autoPurgeOnExpiry":true}"#)
        let duplicateB = CustomField(name: "  vaultkeep self-destruct ", value: #"{"version":1,"remainingReveals":5,"autoPurgeOnExpiry":true}"#)
        let second = CustomField(name: "API Token", value: "tok-123", isSecret: true)

        let policy = SelfDestructPolicy(remainingReveals: 4)
        let updated = SelfDestructPolicy.apply(policy, to: [first, duplicateA, duplicateB, second])

        #expect(updated.count == 3)
        #expect(SelfDestructPolicy.visibleCustomFields(in: updated) == [first, second])
        #expect(updated.filter(SelfDestructPolicy.isPolicyField).count == 1)
        #expect(SelfDestructPolicy.read(from: updated) == policy)

        // Applying nil removes all policy entries and keeps visible fields intact.
        let cleared = SelfDestructPolicy.apply(nil, to: updated)
        #expect(cleared == [first, second])
        #expect(SelfDestructPolicy.read(from: cleared) == nil)

        // Applying an invalid/empty policy also strips existing policy entries.
        let clearedInvalid = SelfDestructPolicy.apply(SelfDestructPolicy(), to: updated)
        #expect(clearedInvalid == [first, second])
    }

    @Test func evaluatorPartitionsCredentialsDeterministically() throws {
        let vault = try UnlockedVault.create(password: "master-pass", kdf: fastKDF())
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let nowSec = Int64(now.timeIntervalSince1970)

        let autoExpired = vault.add(CredentialDraft(
            title: "Auto Expired",
            password: "p1",
            customFields: SelfDestructPolicy.apply(
                SelfDestructPolicy(expiresAtSeconds: nowSec, autoPurgeOnExpiry: true),
                to: []
            )
        ))
        let manualExpired = vault.add(CredentialDraft(
            title: "Manual Expired",
            password: "p2",
            customFields: SelfDestructPolicy.apply(
                SelfDestructPolicy(expiresAtSeconds: nowSec - 120, remainingReveals: 2, autoPurgeOnExpiry: false),
                to: []
            )
        ))
        let expiringSoon = vault.add(CredentialDraft(
            title: "Expiring Soon",
            password: "p3",
            customFields: SelfDestructPolicy.apply(
                SelfDestructPolicy(expiresAtSeconds: nowSec + 3600, autoPurgeOnExpiry: true),
                to: []
            )
        ))
        let distantExpiry = vault.add(CredentialDraft(
            title: "Distant Expiry",
            password: "p4",
            customFields: SelfDestructPolicy.apply(
                SelfDestructPolicy(expiresAtSeconds: nowSec + 86_401, autoPurgeOnExpiry: true),
                to: []
            )
        ))
        let burnOnly = vault.add(CredentialDraft(
            title: "Burn Only",
            password: "p5",
            customFields: SelfDestructPolicy.apply(
                SelfDestructPolicy(remainingReveals: 3),
                to: []
            )
        ))
        let regular = vault.add(CredentialDraft(title: "Regular", password: "p6"))

        let evaluation = SelfDestructEvaluator.evaluate(vault.credentials, now: now)
        #expect(evaluation.expiredAutoPurgeIDs == [autoExpired.id])
        #expect(evaluation.expiredManualIDs == [manualExpired.id])
        #expect(evaluation.expiringSoonIDs == [expiringSoon.id])
        #expect(Set(evaluation.burnAfterReadIDs) == Set([manualExpired.id, burnOnly.id]))
        #expect(!evaluation.expiringSoonIDs.contains(distantExpiry.id))
        #expect(!evaluation.expiredAutoPurgeIDs.contains(regular.id))
        #expect(evaluation.hasExpiredAutoPurge)
        #expect(evaluation.hasExpiredManual)
    }

    @Test func compactCountdownFormatsAllRanges() {
        #expect(SelfDestructEvaluator.compactCountdown(seconds: -10) == "Expired")
        #expect(SelfDestructEvaluator.compactCountdown(seconds: 0) == "Expired")
        #expect(SelfDestructEvaluator.compactCountdown(seconds: 1) == "< 1m")
        #expect(SelfDestructEvaluator.compactCountdown(seconds: 59) == "< 1m")
        #expect(SelfDestructEvaluator.compactCountdown(seconds: 60) == "1m")
        #expect(SelfDestructEvaluator.compactCountdown(seconds: 3_599) == "59m")
        #expect(SelfDestructEvaluator.compactCountdown(seconds: 3_600) == "1h")
        #expect(SelfDestructEvaluator.compactCountdown(seconds: 86_399) == "23h")
        #expect(SelfDestructEvaluator.compactCountdown(seconds: 86_400) == "1d")
        #expect(SelfDestructEvaluator.compactCountdown(seconds: 3 * 86_400 + 500) == "3d")
    }

    @Test func purgeExpiredEmitsWipedTombstonesAndRespectsIncludeManual() throws {
        let vault = try UnlockedVault.create(password: "master-pass", kdf: fastKDF())
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let nowSec = Int64(now.timeIntervalSince1970)

        let autoA = vault.add(CredentialDraft(
            title: "Temp SSH A",
            username: "root",
            password: "initial-secret-a",
            notes: "one-time prod access",
            totpSecret: "JBSWY3DPEHPK3PXP",
            customFields: SelfDestructPolicy.apply(
                SelfDestructPolicy(expiresAtSeconds: nowSec - 60, autoPurgeOnExpiry: true),
                to: [CustomField(name: "Token", value: "abc", isSecret: true)]
            )
        ))
        // Populate passwordHistory on autoA so we verify history is wiped too.
        var autoAUpdate = CredentialDraft(autoA)
        autoAUpdate.password = "rotated-secret-a"
        try vault.update(autoA.id, to: autoAUpdate)
        #expect(vault[autoA.id]?.passwordHistory.count == 1)

        let autoB = vault.add(CredentialDraft(
            title: "Temp SSH B",
            password: "secret-b",
            customFields: SelfDestructPolicy.apply(
                SelfDestructPolicy(expiresAtSeconds: nowSec - 1, autoPurgeOnExpiry: true),
                to: []
            )
        ))
        let manual = vault.add(CredentialDraft(
            title: "Manual Expired",
            password: "manual-secret",
            customFields: SelfDestructPolicy.apply(
                SelfDestructPolicy(expiresAtSeconds: nowSec - 300, autoPurgeOnExpiry: false),
                to: []
            )
        ))
        let future = vault.add(CredentialDraft(
            title: "Future",
            password: "future-secret",
            customFields: SelfDestructPolicy.apply(
                SelfDestructPolicy(expiresAtSeconds: nowSec + 3600, autoPurgeOnExpiry: true),
                to: []
            )
        ))

        let purgedAuto = try SelfDestructEvaluator.purgeExpired(in: vault, now: now, includeManual: false)
        let expectedAuto = [autoA.id, autoB.id].sorted { $0.uuidString < $1.uuidString }
        #expect(purgedAuto == expectedAuto)
        #expect(vault[autoA.id] == nil)
        #expect(vault[autoB.id] == nil)
        #expect(vault[manual.id] != nil)
        #expect(vault[future.id] != nil)

        // Verify wiped CRDT tombstone on autoA.
        let tombstoneA = try #require(vault.changes(since: 0).first { $0.id == autoA.id })
        #expect(tombstoneA.deleted.value == true)
        #expect(tombstoneA.title.value == "")
        #expect(tombstoneA.username.value == "")
        #expect(tombstoneA.password.value == "")
        #expect(tombstoneA.notes.value == "")
        #expect(tombstoneA.totpSecret.value == "")
        #expect(tombstoneA.customFields.value.isEmpty)
        #expect(tombstoneA.passwordHistory.isEmpty)

        // Calling again with includeManual: false is a no-op and does not advance sequence.
        let seqBeforeNoOp = vault.sequence
        let secondPass = try SelfDestructEvaluator.purgeExpired(in: vault, now: now, includeManual: false)
        #expect(secondPass.isEmpty)
        #expect(vault.sequence == seqBeforeNoOp)

        // Calling with includeManual: true purges manual expired item.
        let purgedManual = try SelfDestructEvaluator.purgeExpired(in: vault, now: now, includeManual: true)
        #expect(purgedManual == [manual.id])
        #expect(vault[manual.id] == nil)
        #expect(vault[future.id] != nil)
    }

    @Test func consumeRevealDecrementsAndBurnsWithWipedTombstone() throws {
        let vault = try UnlockedVault.create(password: "master-pass", kdf: fastKDF())
        let visibleField = CustomField(name: "Region", value: "eu-west-1")
        let credential = vault.add(CredentialDraft(
            title: "One-Time Breakglass",
            username: "admin",
            password: "burn-password",
            notes: "sensitive breakglass note",
            customFields: SelfDestructPolicy.apply(
                SelfDestructPolicy(remainingReveals: 3),
                to: [visibleField]
            )
        ))

        let first = try SelfDestructEvaluator.consumeReveal(for: credential.id, in: vault)
        #expect(first == .decremented(remaining: 2))
        let afterFirst = try #require(vault[credential.id])
        #expect(SelfDestructPolicy.read(from: afterFirst)?.remainingReveals == 2)
        #expect(SelfDestructPolicy.visibleCustomFields(in: afterFirst.customFields.value) == [visibleField])
        #expect(afterFirst.password.value == "burn-password")

        let second = try SelfDestructEvaluator.consumeReveal(for: credential.id, in: vault)
        #expect(second == .decremented(remaining: 1))
        #expect(SelfDestructPolicy.read(from: try #require(vault[credential.id]))?.remainingReveals == 1)

        let third = try SelfDestructEvaluator.consumeReveal(for: credential.id, in: vault)
        #expect(third == .burned)
        #expect(vault[credential.id] == nil)

        let tombstone = try #require(vault.changes(since: 0).first { $0.id == credential.id })
        #expect(tombstone.deleted.value == true)
        #expect(tombstone.password.value == "")
        #expect(tombstone.notes.value == "")
        #expect(tombstone.customFields.value.isEmpty)
        #expect(tombstone.passwordHistory.isEmpty)

        // Calling again on burned credential throws unknownRecord.
        #expect(throws: VaultError.unknownRecord(credential.id)) {
            _ = try SelfDestructEvaluator.consumeReveal(for: credential.id, in: vault)
        }
    }

    @Test func consumeRevealRejectsCredentialsWithoutBurnPolicy() throws {
        let vault = try UnlockedVault.create(password: "master-pass", kdf: fastKDF())
        let regular = vault.add(CredentialDraft(title: "Regular", password: "keep-me"))
        let expiryOnly = vault.add(CredentialDraft(
            title: "Expiry Only",
            password: "keep-until-expiry",
            customFields: SelfDestructPolicy.apply(
                SelfDestructPolicy(expiresAtSeconds: 1_900_000_000, remainingReveals: nil),
                to: []
            )
        ))

        #expect(throws: SelfDestructError.noBurnPolicy(regular.id)) {
            _ = try SelfDestructEvaluator.consumeReveal(for: regular.id, in: vault)
        }
        #expect(throws: SelfDestructError.noBurnPolicy(expiryOnly.id)) {
            _ = try SelfDestructEvaluator.consumeReveal(for: expiryOnly.id, in: vault)
        }
        // Neither record was deleted or modified.
        #expect(vault[regular.id]?.password.value == "keep-me")
        #expect(vault[expiryOnly.id]?.password.value == "keep-until-expiry")
    }

    @Test func twoReplicaCRDTConvergenceWipedTombstoneBeatsConcurrentEdit() throws {
        let replicaA = try UnlockedVault.create(password: "sync-pass", kdf: fastKDF())
        let replicaB = UnlockedVault.join(replicaA.identity)

        let created = replicaA.add(CredentialDraft(
            title: "Shared Secret",
            username: "ops",
            password: "v1-password",
            notes: "initial note",
            customFields: SelfDestructPolicy.apply(
                SelfDestructPolicy(remainingReveals: 1),
                to: [CustomField(name: "Key", value: "secret-key", isSecret: true)]
            )
        ))
        // Sync initial creation to Replica B.
        replicaB.merge(replicaA.changes(since: 0))
        #expect(replicaB[created.id] != nil)

        // Replica A burns the final view (emits wiped tombstone).
        let outcome = try SelfDestructEvaluator.consumeReveal(for: created.id, in: replicaA)
        #expect(outcome == .burned)
        #expect(replicaA[created.id] == nil)

        // Replica B concurrently edits password and notes AFTER A's burn without knowing about it.
        var concurrentDraft = CredentialDraft(try #require(replicaB[created.id]))
        concurrentDraft.password = "v2-concurrent-password"
        concurrentDraft.notes = "concurrent secret note"
        try replicaB.update(created.id, to: concurrentDraft)
        #expect(replicaB[created.id]?.passwordHistory.count == 1)

        // Sync both ways: wiped tombstone must beat concurrent edit on both replicas.
        let fromA = replicaA.changes(since: 0)
        let fromB = replicaB.changes(since: 0)
        replicaB.merge(fromA)
        replicaA.merge(fromB)

        #expect(replicaA[created.id] == nil)
        #expect(replicaB[created.id] == nil)

        let tombstoneA = try #require(replicaA.changes(since: 0).first { $0.id == created.id })
        let tombstoneB = try #require(replicaB.changes(since: 0).first { $0.id == created.id })
        #expect(tombstoneA == tombstoneB)
        #expect(tombstoneA.deleted.value == true)
        #expect(tombstoneA.password.value == "")
        #expect(tombstoneA.notes.value == "")
        #expect(tombstoneA.customFields.value.isEmpty)
        #expect(tombstoneA.passwordHistory.isEmpty)
    }
}
