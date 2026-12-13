import CryptoKit
import Foundation
import Testing
@testable import VaultCore
@testable import VaultSync

private func makePairingKey() -> Data {
    SymmetricKey(size: .bits256).rawData
}

private func makePairedPair(
    aliceName: String = "Alice Mac",
    bobName: String = "Bob iPhone",
    key: Data = makePairingKey()
) -> (aliceID: UUID, bobID: UUID, aliceRecordForBob: PairedDevice, bobRecordForAlice: PairedDevice) {
    let aliceID = UUID()
    let bobID = UUID()
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let aliceRecordForBob = PairedDevice(id: bobID, name: bobName, pairingKey: key, pairedAt: now)
    let bobRecordForAlice = PairedDevice(id: aliceID, name: aliceName, pairingKey: key, pairedAt: now)
    return (aliceID, bobID, aliceRecordForBob, bobRecordForAlice)
}

private func sampleDraft() -> HandoffDraft {
    HandoffDraft(
        title: "Acme Cloud",
        username: "alice@example.com",
        password: "correct-horse-battery-staple!",
        urls: ["https://cloud.example.com/login"],
        totpSecret: "JBSWY3DPEHPK3PXP",
        notes: "Staging admin account",
        customFields: [CustomField(name: "Region", value: "us-west-2", isSecret: false),
                       CustomField(name: "Recovery PIN", value: "849201", isSecret: true)],
        tags: ["work", "staging"]
    )
}

// MARK: - Round-Trip Tests

@Test func pairedDeviceRoundTripViaJSONAndQRString() throws {
    let pair = makePairedPair()
    let now = Date(timeIntervalSince1970: 1_700_000_100)
    let draft = sampleDraft()
    let cache = HandoffReplayCache()

    let envelope = try ItemHandoff.sealForPairedDevice(
        draft,
        from: pair.aliceID,
        to: pair.aliceRecordForBob,
        ttl: 300,
        now: now
    )

    // .vkhandoff JSON round-trip
    let jsonData = try envelope.encodedJSONData()
    let decodedFromJSON = try HandoffEnvelope.decode(from: jsonData)
    #expect(decodedFromJSON == envelope)

    // vaultkeep-item:<base64url> round-trip
    let qrText = try envelope.encodedString()
    #expect(qrText.hasPrefix(ItemHandoff.itemScheme))
    let decodedFromQR = try HandoffEnvelope.decode(from: qrText)
    #expect(decodedFromQR == envelope)

    let opened = try ItemHandoff.openPairedDevice(
        decodedFromQR,
        localDeviceID: pair.bobID,
        pairedDevices: [pair.bobRecordForAlice],
        replayCache: cache,
        now: now.addingTimeInterval(60)
    )
    #expect(opened.draft == draft)
    #expect(opened.mode == .pairedDevice)
    #expect(opened.senderID == pair.aliceID)
    #expect(opened.senderName == "Alice Mac")
    #expect(opened.verificationCode == nil)
    #expect(cache.count == 1)
}

@Test func ephemeralX25519RoundTripWithMatchingSixDigitSAS() throws {
    let now = Date(timeIntervalSince1970: 1_700_000_100)
    let draft = sampleDraft()
    let cache = HandoffReplayCache()

    let session = HandoffReceiverSession(recipientName: "Bob iPhone", ttl: 300, now: now)
    #expect(session.isActive)
    #expect(!session.isConsumed)

    let offerText = try session.offer.encodedString()
    #expect(offerText.hasPrefix(ItemHandoff.offerScheme))
    #expect(offerText.utf8.count <= ItemHandoff.maxOfferBytes)

    let decodedOffer = try HandoffReceiverOffer.decode(from: offerText, now: now.addingTimeInterval(5))
    #expect(decodedOffer == session.offer)

    let sealed = try ItemHandoff.sealForOffer(draft, offer: decodedOffer, ttl: 300, now: now.addingTimeInterval(5))
    #expect(sealed.verificationCode.count == 6)
    let isAllDigits = sealed.verificationCode.allSatisfy(\.isNumber)
    #expect(isAllDigits)

    let wireString = try sealed.envelope.encodedString()
    let wireEnvelope = try HandoffEnvelope.decode(from: wireString)

    let opened = try ItemHandoff.openWithSession(
        wireEnvelope,
        session: session,
        replayCache: cache,
        now: now.addingTimeInterval(20)
    )
    #expect(opened.draft == draft)
    #expect(opened.mode == .ephemeralX25519)
    #expect(opened.verificationCode == sealed.verificationCode)
    #expect(opened.senderID == nil)
    #expect(opened.senderName == nil)
    #expect(session.isConsumed)
    #expect(!session.isActive)
    #expect(cache.count == 1)
}

// MARK: - Tampering, AAD & Cross-Mode Rejection

@Test func tamperedHeaderAADAndCiphertextRejectedInPairedMode() throws {
    let pair = makePairedPair()
    let now = Date(timeIntervalSince1970: 1_700_000_100)
    let envelope = try ItemHandoff.sealForPairedDevice(
        sampleDraft(),
        from: pair.aliceID,
        to: pair.aliceRecordForBob,
        ttl: 300,
        now: now
    )

    // Tampered expiresAt (bound in AAD)
    var badExpiry = envelope
    badExpiry.expiresAt += 10
    #expect(throws: ItemHandoffError.authenticationFailed) {
        try ItemHandoff.openPairedDevice(badExpiry, localDeviceID: pair.bobID, pairedDevices: [pair.bobRecordForAlice], now: now)
    }

    // Tampered nonce (bound in HKDF salt & AAD)
    var badNonce = envelope
    badNonce.nonce[0] ^= 0xFF
    #expect(throws: ItemHandoffError.authenticationFailed) {
        try ItemHandoff.openPairedDevice(badNonce, localDeviceID: pair.bobID, pairedDevices: [pair.bobRecordForAlice], now: now)
    }

    // Tampered ciphertext byte
    var badCiphertext = envelope
    let lastIndex = badCiphertext.sealed.count - 1
    badCiphertext.sealed[lastIndex] ^= 0x01
    #expect(throws: ItemHandoffError.authenticationFailed) {
        try ItemHandoff.openPairedDevice(badCiphertext, localDeviceID: pair.bobID, pairedDevices: [pair.bobRecordForAlice], now: now)
    }

    // Wrong pairing key on receiver
    let wrongKeySender = PairedDevice(id: pair.aliceID, name: "Alice Mac", pairingKey: makePairingKey(), pairedAt: now)
    #expect(throws: ItemHandoffError.authenticationFailed) {
        try ItemHandoff.openPairedDevice(envelope, localDeviceID: pair.bobID, pairedDevices: [wrongKeySender], now: now)
    }
}

@Test func tamperedHeaderAADAndCiphertextRejectedInEphemeralX25519Mode() throws {
    let now = Date(timeIntervalSince1970: 1_700_000_100)
    let session = HandoffReceiverSession(recipientName: "Bob", ttl: 300, now: now)
    let sealed = try ItemHandoff.sealForOffer(sampleDraft(), offer: session.offer, ttl: 300, now: now)
    let cache = HandoffReplayCache()

    // Tampered expiresAt
    var badExpiry = sealed.envelope
    badExpiry.expiresAt += 1
    #expect(throws: ItemHandoffError.authenticationFailed) {
        try ItemHandoff.openWithSession(badExpiry, session: session, replayCache: cache, now: now)
    }

    // Tampered sender nonce
    var badNonce = sealed.envelope
    badNonce.nonce[0] ^= 0x80
    #expect(throws: ItemHandoffError.authenticationFailed) {
        try ItemHandoff.openWithSession(badNonce, session: session, replayCache: cache, now: now)
    }

    // Tampered ciphertext
    var badCT = sealed.envelope
    badCT.sealed[badCT.sealed.count - 1] ^= 0x40
    #expect(throws: ItemHandoffError.authenticationFailed) {
        try ItemHandoff.openWithSession(badCT, session: session, replayCache: cache, now: now)
    }

    // None of the invalid attempts may poison the replay cache or consume the live session!
    #expect(cache.count == 0)
    #expect(session.isActive)
    #expect(!session.isConsumed)

    // The legitimate envelope STILL succeeds afterwards.
    let opened = try ItemHandoff.openWithSession(sealed.envelope, session: session, replayCache: cache, now: now)
    #expect(opened.verificationCode == sealed.verificationCode)
    #expect(session.isConsumed)
    #expect(cache.count == 1)
}

@Test func crossModeConfusionIsRejected() throws {
    let pair = makePairedPair()
    let now = Date(timeIntervalSince1970: 1_700_000_100)
    let session = HandoffReceiverSession(recipientName: "Bob", ttl: 300, now: now)

    let pairedEnvelope = try ItemHandoff.sealForPairedDevice(
        sampleDraft(),
        from: pair.aliceID,
        to: pair.aliceRecordForBob,
        now: now
    )
    let ephemeralSealed = try ItemHandoff.sealForOffer(sampleDraft(), offer: session.offer, now: now)

    // Mode mismatch rejection
    #expect(throws: ItemHandoffError.modeMismatch) {
        try ItemHandoff.openWithSession(pairedEnvelope, session: session, now: now)
    }
    #expect(throws: ItemHandoffError.modeMismatch) {
        try ItemHandoff.openPairedDevice(
            ephemeralSealed.envelope,
            localDeviceID: pair.bobID,
            pairedDevices: [pair.bobRecordForAlice],
            now: now
        )
    }

    // Crafted envelope grafting paired ciphertext into an ephemeral header (or vice versa) fails AEAD
    let graftedEphemeral = HandoffEnvelope(
        version: 1,
        mode: .ephemeralX25519,
        senderPublicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
        recipientPublicKey: session.offer.recipientPublicKey,
        receiverNonce: session.offer.receiverNonce,
        nonce: pairedEnvelope.nonce,
        expiresAt: pairedEnvelope.expiresAt,
        sealed: pairedEnvelope.sealed
    )
    #expect(throws: ItemHandoffError.authenticationFailed) {
        try ItemHandoff.openWithSession(graftedEphemeral, session: session, now: now)
    }
    #expect(session.isActive)
}

// MARK: - Anti-Reflection, Expiration & Bounds

@Test func selfRecipientIsRejected() throws {
    let id = UUID()
    let now = Date(timeIntervalSince1970: 1_700_000_100)
    let selfDevice = PairedDevice(id: id, name: "Same Device", pairingKey: makePairingKey(), pairedAt: now)

    #expect(throws: ItemHandoffError.selfRecipientNotAllowed) {
        try ItemHandoff.sealForPairedDevice(sampleDraft(), from: id, to: selfDevice, now: now)
    }

    let craftedSelfEnvelope = HandoffEnvelope(
        version: 1,
        mode: .pairedDevice,
        senderID: id,
        recipientID: id,
        nonce: Data(repeating: 0x11, count: 16),
        expiresAt: Int64(now.timeIntervalSince1970) + 300,
        sealed: Data(repeating: 0x22, count: 64)
    )
    #expect(throws: ItemHandoffError.selfRecipientNotAllowed) {
        try ItemHandoff.openPairedDevice(craftedSelfEnvelope, localDeviceID: id, pairedDevices: [selfDevice], now: now)
    }
}

@Test func expiredEnvelopesOffersAndClampedTTL() throws {
    let pair = makePairedPair()
    let now = Date(timeIntervalSince1970: 1_700_000_100)

    // TTL clamping: 1...900 seconds
    let shortEnvelope = try ItemHandoff.sealForPairedDevice(
        sampleDraft(),
        from: pair.aliceID,
        to: pair.aliceRecordForBob,
        ttl: -50,
        now: now
    )
    #expect(shortEnvelope.expiresAt == Int64(now.timeIntervalSince1970) + 1)

    let longEnvelope = try ItemHandoff.sealForPairedDevice(
        sampleDraft(),
        from: pair.aliceID,
        to: pair.aliceRecordForBob,
        ttl: 99_999,
        now: now
    )
    #expect(longEnvelope.expiresAt == Int64(now.timeIntervalSince1970) + 900)

    // Expired paired envelope rejected
    #expect(throws: ItemHandoffError.expired) {
        try ItemHandoff.openPairedDevice(
            shortEnvelope,
            localDeviceID: pair.bobID,
            pairedDevices: [pair.bobRecordForAlice],
            now: now.addingTimeInterval(2)
        )
    }

    // Expired receiver offer rejected on decode and seal
    let session = HandoffReceiverSession(recipientName: "Bob", ttl: 10, now: now)
    let offerText = try session.offer.encodedString()
    #expect(throws: ItemHandoffError.expired) {
        try HandoffReceiverOffer.decode(from: offerText, now: now.addingTimeInterval(10))
    }
    #expect(throws: ItemHandoffError.expired) {
        try ItemHandoff.sealForOffer(sampleDraft(), offer: session.offer, ttl: 10, now: now.addingTimeInterval(15))
    }

    // Expired ephemeral envelope rejected on open
    let sealed = try ItemHandoff.sealForOffer(sampleDraft(), offer: session.offer, ttl: 5, now: now)
    #expect(throws: ItemHandoffError.expired) {
        try ItemHandoff.openWithSession(sealed.envelope, session: session, now: now.addingTimeInterval(6))
    }
}

@Test func payloadAndOfferSizeCapsAreEnforced() throws {
    // > 64 KiB raw payload rejected before decode
    let hugeData = Data(repeating: 0x41, count: ItemHandoff.maxPayloadBytes + 1)
    #expect(throws: ItemHandoffError.payloadTooLarge) {
        try HandoffEnvelope.decode(from: hugeData)
    }
    let hugeString = ItemHandoff.itemScheme + String(repeating: "A", count: ItemHandoff.maxPayloadBytes)
    #expect(throws: ItemHandoffError.payloadTooLarge) {
        try HandoffEnvelope.decode(from: hugeString)
    }

    // Oversized draft rejected on seal
    let pair = makePairedPair()
    let oversizedDraft = HandoffDraft(
        title: "Huge",
        notes: String(repeating: "x", count: ItemHandoff.maxPayloadBytes + 100)
    )
    #expect(throws: ItemHandoffError.payloadTooLarge) {
        try ItemHandoff.sealForPairedDevice(oversizedDraft, from: pair.aliceID, to: pair.aliceRecordForBob)
    }

    // > 2048 B offer string rejected before decode
    let hugeOffer = ItemHandoff.offerScheme + String(repeating: "B", count: ItemHandoff.maxOfferBytes)
    #expect(throws: ItemHandoffError.offerTooLarge) {
        try HandoffReceiverOffer.decode(from: hugeOffer)
    }
}

@Test func lowOrderAndMalformedX25519PublicKeysRejected() throws {
    let now = Date(timeIntervalSince1970: 1_700_000_100)
    let lowOrderKeys: [Data] = [
        // All-zero point
        Data(repeating: 0x00, count: 32),
        // Order-2 point (1)
        Data([0x01] + [UInt8](repeating: 0x00, count: 31)),
        // High-bit variant of all-zero
        Data([UInt8](repeating: 0x00, count: 31) + [0x80]),
        // Small-order point 3256062509...
        Data([
            0xe0, 0xeb, 0x7a, 0x7c, 0x3b, 0x41, 0xb8, 0xae,
            0x16, 0x56, 0xe3, 0xfa, 0xf1, 0x9f, 0xc4, 0x6a,
            0xda, 0x09, 0x8d, 0xeb, 0x9c, 0x32, 0xb1, 0xfd,
            0x86, 0x62, 0x05, 0x16, 0x5f, 0x49, 0xb8, 0x00,
        ]),
        // p - 1
        Data([0xec] + [UInt8](repeating: 0xff, count: 30) + [0x7f]),
        // p
        Data([0xed] + [UInt8](repeating: 0xff, count: 30) + [0x7f]),
        // p + 1
        Data([0xee] + [UInt8](repeating: 0xff, count: 30) + [0x7f]),
        // Wrong length
        Data(repeating: 0x42, count: 31),
    ]

    let session = HandoffReceiverSession(recipientName: "Bob", ttl: 300, now: now)

    for badKey in lowOrderKeys {
        let badOffer = HandoffReceiverOffer(
            version: 1,
            recipientName: "Attacker",
            recipientPublicKey: badKey,
            receiverNonce: Data(repeating: 0x33, count: 16),
            expiresAt: Int64(now.timeIntervalSince1970) + 300
        )
        let encoded = try badOffer.encodedString()
        #expect(throws: ItemHandoffError.invalidKey) {
            try HandoffReceiverOffer.decode(from: encoded, now: now)
        }
        #expect(throws: ItemHandoffError.invalidKey) {
            try ItemHandoff.sealForOffer(sampleDraft(), offer: badOffer, now: now)
        }

        if badKey.count == 32 {
            let badEnvelope = HandoffEnvelope(
                version: 1,
                mode: .ephemeralX25519,
                senderPublicKey: badKey,
                recipientPublicKey: session.offer.recipientPublicKey,
                receiverNonce: session.offer.receiverNonce,
                nonce: Data(repeating: 0x44, count: 16),
                expiresAt: Int64(now.timeIntervalSince1970) + 300,
                sealed: Data(repeating: 0x55, count: 64)
            )
            #expect(throws: ItemHandoffError.invalidKey) {
                try ItemHandoff.openWithSession(badEnvelope, session: session, now: now)
            }
        }
    }

    // Invalid paired key length rejected
    let shortKeyPeer = PairedDevice(id: UUID(), name: "Bad", pairingKey: Data(repeating: 1, count: 16), pairedAt: now)
    #expect(throws: ItemHandoffError.invalidKey) {
        try ItemHandoff.sealForPairedDevice(sampleDraft(), from: UUID(), to: shortKeyPeer, now: now)
    }
}

// MARK: - Replay Cache & Non-Poisoning

@Test func replayCacheRejectsReplayAndDoesNotPoisonOnInvalidCiphertext() throws {
    let pair = makePairedPair()
    let now = Date(timeIntervalSince1970: 1_700_000_100)
    let cache = HandoffReplayCache()

    let validEnvelope = try ItemHandoff.sealForPairedDevice(
        sampleDraft(),
        from: pair.aliceID,
        to: pair.aliceRecordForBob,
        ttl: 300,
        now: now
    )

    // Tampered copy sharing the exact same header/nonce must NOT poison the replay cache!
    var tampered = validEnvelope
    tampered.sealed[tampered.sealed.count - 1] ^= 0xFF
    #expect(throws: ItemHandoffError.authenticationFailed) {
        try ItemHandoff.openPairedDevice(
            tampered,
            localDeviceID: pair.bobID,
            pairedDevices: [pair.bobRecordForAlice],
            replayCache: cache,
            now: now
        )
    }
    #expect(cache.count == 0)

    // Valid envelope opens once cleanly
    let opened = try ItemHandoff.openPairedDevice(
        validEnvelope,
        localDeviceID: pair.bobID,
        pairedDevices: [pair.bobRecordForAlice],
        replayCache: cache,
        now: now
    )
    #expect(opened.draft.title == "Acme Cloud")
    #expect(cache.count == 1)

    // Replaying the same valid envelope is rejected
    #expect(throws: ItemHandoffError.replayDetected) {
        try ItemHandoff.openPairedDevice(
            validEnvelope,
            localDeviceID: pair.bobID,
            pairedDevices: [pair.bobRecordForAlice],
            replayCache: cache,
            now: now.addingTimeInterval(10)
        )
    }
}

@Test func replayCacheRespectsMaxEntriesAndPrunesExpired() throws {
    let pair = makePairedPair()
    let base = Date(timeIntervalSince1970: 1_700_000_100)
    let cache = HandoffReplayCache(maxEntries: 4)

    for i in 0..<6 {
        let env = try ItemHandoff.sealForPairedDevice(
            HandoffDraft(title: "Item \(i)"),
            from: pair.aliceID,
            to: pair.aliceRecordForBob,
            ttl: TimeInterval(60 + i * 10),
            now: base
        )
        _ = try ItemHandoff.openPairedDevice(
            env,
            localDeviceID: pair.bobID,
            pairedDevices: [pair.bobRecordForAlice],
            replayCache: cache,
            now: base
        )
    }
    #expect(cache.count == 4)

    cache.pruneExpired(at: base.addingTimeInterval(500))
    #expect(cache.count == 0)
}

// MARK: - Password History Omission

@Test func handoffDraftExplicitlyOmitsPasswordHistory() throws {
    let fastKDF = KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: Data(repeating: 0xAB, count: 16))
    let vault = try UnlockedVault.create(password: "master", kdf: fastKDF)
    let created = vault.add(CredentialDraft(
        title: "Bank",
        urls: ["https://bank.example.com"],
        username: "user@example.com",
        password: "old-password-one"
    ))
    var draft2 = CredentialDraft(created)
    draft2.password = "old-password-two"
    try vault.update(created.id, to: draft2)

    var draft3 = CredentialDraft(vault[created.id]!)
    draft3.password = "current-password-three"
    try vault.update(created.id, to: draft3)

    let stored = try #require(vault[created.id])
    #expect(stored.passwordHistory.count == 2)

    let handoffDraft = HandoffDraft(stored)
    let encodedDraftJSON = try String(decoding: JSONEncoder().encode(handoffDraft), as: UTF8.self)
    #expect(!encodedDraftJSON.contains("old-password-one"))
    #expect(!encodedDraftJSON.contains("old-password-two"))
    #expect(!encodedDraftJSON.contains("passwordHistory"))
    #expect(encodedDraftJSON.contains("current-password-three"))

    // Round-trip through ephemeral mode and add into a receiver vault
    let now = Date(timeIntervalSince1970: 1_700_000_100)
    let session = HandoffReceiverSession(recipientName: "Receiver", now: now)
    let sealed = try ItemHandoff.sealForOffer(handoffDraft, offer: session.offer, now: now)
    let opened = try ItemHandoff.openWithSession(sealed.envelope, session: session, now: now)

    let receiverVault = try UnlockedVault.create(password: "receiver-master", kdf: fastKDF)
    let saved = receiverVault.add(opened.draft.credentialDraft)
    #expect(saved.password.value == "current-password-three")
    #expect(saved.passwordHistory.isEmpty)
}
