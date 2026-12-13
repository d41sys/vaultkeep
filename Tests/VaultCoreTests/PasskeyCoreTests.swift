import CryptoKit
import Foundation
import Testing
@testable import VaultCore

private func fastKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

private func hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

@Suite struct CBORTests {
    @Test func encodesIntegerBoundariesCanonically() {
        // Unsigned integer boundaries (major type 0)
        #expect(hex(CBOR.unsigned(0).encoded()) == "00")
        #expect(hex(CBOR.unsigned(23).encoded()) == "17")
        #expect(hex(CBOR.unsigned(24).encoded()) == "1818")
        #expect(hex(CBOR.unsigned(255).encoded()) == "18ff")
        #expect(hex(CBOR.unsigned(256).encoded()) == "190100")
        #expect(hex(CBOR.unsigned(65535).encoded()) == "19ffff")
        #expect(hex(CBOR.unsigned(65536).encoded()) == "1a00010000")
        #expect(hex(CBOR.unsigned(UInt64(UInt32.max) + 1).encoded()) == "1b0000000100000000")

        // Negative integer boundaries (major type 1: -1 - magnitude)
        #expect(hex(CBOR.int(-1).encoded()) == "20")
        #expect(hex(CBOR.int(-7).encoded()) == "26")
        #expect(hex(CBOR.int(-24).encoded()) == "37")
        #expect(hex(CBOR.int(-25).encoded()) == "3818")
        #expect(hex(CBOR.int(-100).encoded()) == "3863")
        #expect(hex(CBOR.int(-256).encoded()) == "38ff")
        #expect(hex(CBOR.int(-257).encoded()) == "390100")
        #expect(hex(CBOR.int(Int64.min).encoded()) == "3b7fffffffffffffff")
    }

    @Test func sortsMapKeysUsingCTAP2LengthFirstOrder() {
        // Under CTAP2 canonical CBOR (RFC 7049 §3.9 / WebAuthn §6.5.1), shorter encoded keys come first:
        // -1 encodes as 0x20 (1 byte), while 100 encodes as 0x18 0x64 (2 bytes).
        // Therefore -1 MUST precede 100 even though 0x18 < 0x20.
        let encoded = CBOR.map([
            .int(100): .int(1),
            .int(-1): .int(2),
        ]).encoded()
        #expect(hex(encoded) == "a22002186401")

        // Equal-length keys sort by unsigned bytewise lexicographic order.
        let sameLength = CBOR.map([
            .text("b"): .int(2),
            .text("a"): .int(1),
        ]).encoded()
        #expect(hex(sameLength) == "a2616101616202")

        // Empty map and arrays
        #expect(hex(CBOR.map([:]).encoded()) == "a0")
        #expect(hex(CBOR.array([.int(1), .text("x"), .bytes(Data([0xde, 0xad]))]).encoded()) == "8301617842dead")
    }

    @Test func encodesExactCOSEKeyAndAttestationObjectVectors() {
        let x = Data(repeating: 0xAA, count: 32)
        let y = Data(repeating: 0xBB, count: 32)
        let coseKey = CBOR.map([
            .int(-3): .bytes(y),
            .int(-2): .bytes(x),
            .int(-1): .int(1),
            .int(3): .int(-7),
            .int(1): .int(2),
        ]).encoded()

        let expectedCOSEHex =
            "a5" +
            "0102" +
            "0326" +
            "2001" +
            "215820" + String(repeating: "aa", count: 32) +
            "225820" + String(repeating: "bb", count: 32)
        #expect(hex(coseKey) == expectedCOSEHex)
        #expect(coseKey.count == 77)

        let fakeAuthData = Data([0x01, 0x02, 0x03, 0x04])
        let attestation = CBOR.map([
            .text("authData"): .bytes(fakeAuthData),
            .text("attStmt"): .map([:]),
            .text("fmt"): .text("none"),
        ]).encoded()

        // Keys sorted by CTAP2 length-first: "fmt" (4 B) < "attStmt" (8 B) < "authData" (9 B).
        let expectedAttestationHex =
            "a3" +
            "63666d74" + "646e6f6e65" +
            "6761747453746d74" + "a0" +
            "686175746844617461" + "4401020304"
        #expect(hex(attestation) == expectedAttestationHex)
    }
}

@Suite struct WebAuthnTests {
    @Test func createPasskeyProducesSpecCompliantAuthenticatorDataAndAttestationObject() throws {
        let rpID = "example.com"
        let userHandle = Data([0x10, 0x20, 0x30, 0x40])
        let clientDataHash = Data(SHA256.hash(data: Data("{\"type\":\"webauthn.create\"}".utf8)))

        let (passkey, output) = try WebAuthn.createPasskey(
            relyingPartyID: rpID,
            userHandle: userHandle,
            userName: "alice@example.com",
            userDisplayName: "Alice",
            clientDataHash: clientDataHash
        )

        #expect(passkey.credentialID.count == 32)
        #expect(passkey.credentialID == output.credentialID)
        #expect(passkey.privateKeyRaw.count == 32)
        #expect(passkey.signCount == 0)
        #expect(passkey.relyingPartyID == rpID)
        #expect(passkey.userHandle == userHandle)

        // Authenticator data layout: rpIdHash(32) || flags(1) || signCount(4) || aaguid(16) || credIDLen(2) || credID(32) || coseKey(77)
        let authData = output.authenticatorData
        #expect(authData.count == 32 + 1 + 4 + 16 + 2 + 32 + 77)
        #expect(authData[0..<32] == Data(SHA256.hash(data: Data(rpID.utf8))))
        #expect(authData[32] == 0x5D) // UP | UV | BE | BS | AT
        #expect(authData[33..<37] == Data([0, 0, 0, 0]))
        #expect(authData[37..<53] == Data(count: 16))
        #expect(authData[53..<55] == Data([0x00, 0x20]))
        #expect(authData[55..<87] == passkey.credentialID)

        let publicKey = try WebAuthn.publicKey(for: passkey)
        let expectedCOSE = try WebAuthn.cosePublicKey(for: publicKey)
        #expect(output.cosePublicKey == expectedCOSE)
        #expect(authData[87...] == expectedCOSE)

        // Attestation object must match canonical CBOR {"fmt": "none", "attStmt": {}, "authData": authData}
        let expectedAttestation = CBOR.map([
            .text("fmt"): .text("none"),
            .text("attStmt"): .map([:]),
            .text("authData"): .bytes(authData),
        ]).encoded()
        #expect(output.attestationObject == expectedAttestation)
    }

    @Test func signAssertionProducesValidDERSignatureAndFlags() throws {
        let rpID = "login.example.org"
        let regHash = Data(SHA256.hash(data: Data("reg-challenge".utf8)))
        var (passkey, _) = try WebAuthn.createPasskey(
            relyingPartyID: rpID,
            userHandle: Data("user-42".utf8),
            userName: "bob",
            userDisplayName: "Bob",
            clientDataHash: regHash
        )
        passkey.signCount = 0x01020304

        let authHash = Data(SHA256.hash(data: Data("auth-challenge".utf8)))
        let assertion = try WebAuthn.signAssertion(passkey: passkey, clientDataHash: authHash)

        #expect(assertion.credentialID == passkey.credentialID)
        #expect(assertion.userHandle == passkey.userHandle)
        #expect(assertion.clientDataHash == authHash)
        #expect(assertion.authenticatorData.count == 37)
        #expect(assertion.authenticatorData[0..<32] == Data(SHA256.hash(data: Data(rpID.utf8))))
        #expect(assertion.authenticatorData[32] == 0x1D) // UP | UV | BE | BS
        #expect(assertion.authenticatorData[33..<37] == Data([0x01, 0x02, 0x03, 0x04]))

        // Verify DER ECDSA signature using the public key
        let publicKey = try WebAuthn.publicKey(for: passkey)
        let signature = try P256.Signing.ECDSASignature(derRepresentation: assertion.signature)
        let signedPayload = assertion.authenticatorData + authHash
        #expect(publicKey.isValidSignature(signature, for: signedPayload))

        // Tampering clientDataHash must invalidate signature
        var tamperedHash = authHash
        tamperedHash[0] ^= 0xFF
        #expect(!publicKey.isValidSignature(signature, for: assertion.authenticatorData + tamperedHash))
    }

    @Test func rejectsEmptyRelyingPartyAndMalformedPrivateKey() throws {
        let hash = Data(repeating: 1, count: 32)
        #expect(throws: WebAuthnError.invalidRelyingPartyID) {
            try WebAuthn.createPasskey(
                relyingPartyID: "",
                userHandle: Data([1]),
                userName: "a",
                userDisplayName: "A",
                clientDataHash: hash
            )
        }

        let badPasskey = PasskeyCredential(
            credentialID: Data(repeating: 2, count: 32),
            relyingPartyID: "example.com",
            userHandle: Data([1]),
            userName: "a",
            userDisplayName: "A",
            privateKeyRaw: Data(repeating: 3, count: 16)
        )
        #expect(throws: WebAuthnError.invalidPrivateKey) {
            try WebAuthn.signAssertion(passkey: badPasskey, clientDataHash: hash)
        }
    }

    @Test func passkeyCredentialRedactsPrivateKeyInDescriptions() throws {
        let (passkey, _) = try WebAuthn.createPasskey(
            relyingPartyID: "secret.example",
            userHandle: Data([0x01]),
            userName: "alice",
            userDisplayName: "Alice",
            clientDataHash: Data(repeating: 0, count: 32)
        )
        let rawHex = hex(passkey.privateKeyRaw)
        let rawBase64 = passkey.privateKeyRaw.base64EncodedString()

        for text in [passkey.description, passkey.debugDescription, String(describing: passkey), String(reflecting: passkey)] {
            #expect(text.contains("<redacted>"))
            #expect(!text.contains(rawHex))
            #expect(!text.contains(rawBase64))
        }
    }
}

@Suite struct PasskeyModelAndCRDTTests {
    @Test func legacyV1JSONWithoutPasskeyDecodesWithZeroStampAndLosesToRealPasskeyEdit() throws {
        let recordID = UUID()
        let nodeID = UUID()
        let stampJSON: [String: Any] = ["millis": 1_700_000_000_000, "counter": 0, "node": nodeID.uuidString]
        let legacyJSON: [String: Any] = [
            "id": recordID.uuidString,
            "title": ["value": "Legacy Login", "stamp": stampJSON],
            "urls": ["value": ["https://legacy.example"], "stamp": stampJSON],
            "username": ["value": "alice", "stamp": stampJSON],
            "password": ["value": "hunter2", "stamp": stampJSON],
            "notes": ["value": "", "stamp": stampJSON],
            "totpSecret": ["value": "", "stamp": stampJSON],
            "customFields": ["value": [], "stamp": stampJSON],
            "tags": ["value": [], "stamp": stampJSON],
            "favorite": ["value": false, "stamp": stampJSON],
            "passwordHistory": [],
            "deleted": ["value": false, "stamp": stampJSON],
        ]
        let rawData = try JSONSerialization.data(withJSONObject: legacyJSON)
        let legacy = try JSONDecoder().decode(Credential.self, from: rawData)

        #expect(legacy.id == recordID)
        #expect(legacy.passkey.value == nil)
        #expect(legacy.passkey.stamp == .zero)

        // Even a passkey added with an earlier wall timestamp than the legacy record's other fields
        // still has a real stamp > Stamp.zero and MUST win in both merge directions.
        let (passkey, _) = try WebAuthn.createPasskey(
            relyingPartyID: "legacy.example",
            userHandle: Data("uid".utf8),
            userName: "alice",
            userDisplayName: "Alice",
            clientDataHash: Data(repeating: 9, count: 32)
        )
        var withPasskey = legacy
        let realStamp = Stamp(millis: 1, counter: 0, node: UUID())
        #expect(realStamp > .zero)
        var draft = CredentialDraft(legacy)
        draft.passkey = passkey
        withPasskey.apply(draft, stamp: realStamp)
        #expect(withPasskey.passkey.value == passkey)
        #expect(withPasskey.passkey.stamp == realStamp)

        let mergedLegacyFirst = legacy.merged(with: withPasskey)
        let mergedPasskeyFirst = withPasskey.merged(with: legacy)
        #expect(mergedLegacyFirst.passkey.value == passkey)
        #expect(mergedPasskeyFirst.passkey.value == passkey)
        #expect(mergedLegacyFirst == mergedPasskeyFirst)
    }

    @Test func tombstoneWipeClearsPasskeyPrivateKeyOnDeleteAndConcurrentMerge() throws {
        let vaultA = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let vaultB = UnlockedVault.join(vaultA.identity)

        let (passkey, _) = try WebAuthn.createPasskey(
            relyingPartyID: "wipe.example",
            userHandle: Data("u".utf8),
            userName: "bob",
            userDisplayName: "Bob",
            clientDataHash: Data(repeating: 4, count: 32)
        )
        let created = vaultA.add(CredentialDraft(title: "Wipe Test", username: "bob", passkey: passkey))
        #expect(!CredentialDraft(passkey: passkey).isEmpty)
        #expect(CredentialDraft().isEmpty)

        vaultB.merge(vaultA.changes(since: 0))
        #expect(vaultB[created.id]?.passkey.value == passkey)

        // Device B adds a fresh passkey concurrently while Device A deletes the record.
        let (passkey2, _) = try WebAuthn.createPasskey(
            relyingPartyID: "wipe.example",
            userHandle: Data("u".utf8),
            userName: "bob",
            userDisplayName: "Bob",
            clientDataHash: Data(repeating: 5, count: 32)
        )
        var editDraft = CredentialDraft(vaultB[created.id]!)
        editDraft.passkey = passkey2
        try vaultB.update(created.id, to: editDraft)
        try vaultA.delete(created.id)

        let fromA = vaultA.changes(since: 0)
        let fromB = vaultB.changes(since: 0)
        vaultA.merge(fromB)
        vaultB.merge(fromA)

        #expect(vaultA[created.id] == nil)
        #expect(vaultB[created.id] == nil)
        let tombstones = vaultA.changes(since: 0) + vaultB.changes(since: 0)
        #expect(tombstones.count == 2)
        #expect(tombstones.allSatisfy { $0.deleted.value && $0.passkey.value == nil })
    }

    @Test func unlockedVaultPasskeyLookupsFilterByRPAndAllowedCredentialIDs() throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let (pk1, _) = try WebAuthn.createPasskey(
            relyingPartyID: "example.com",
            userHandle: Data([1]),
            userName: "alice",
            userDisplayName: "Alice",
            clientDataHash: Data(repeating: 1, count: 32)
        )
        let (pk2, _) = try WebAuthn.createPasskey(
            relyingPartyID: "example.com",
            userHandle: Data([2]),
            userName: "bob",
            userDisplayName: "Bob",
            clientDataHash: Data(repeating: 2, count: 32)
        )
        let (pkOther, _) = try WebAuthn.createPasskey(
            relyingPartyID: "other.org",
            userHandle: Data([3]),
            userName: "carol",
            userDisplayName: "Carol",
            clientDataHash: Data(repeating: 3, count: 32)
        )

        let c1 = vault.add(CredentialDraft(title: "Alice", passkey: pk1))
        let c2 = vault.add(CredentialDraft(title: "Bob", passkey: pk2))
        let cOther = vault.add(CredentialDraft(title: "Carol", passkey: pkOther))
        _ = vault.add(CredentialDraft(title: "Password Only", urls: ["https://example.com"], username: "pw", password: "123"))

        // Case-insensitive RP match, nil or empty allowedCredentialIDs returns all for that RP.
        #expect(vault.passkeys(forRelyingParty: "EXAMPLE.COM").map(\.id) == [c1.id, c2.id])
        #expect(vault.passkeys(forRelyingParty: "example.com", allowedCredentialIDs: []).map(\.id) == [c1.id, c2.id])

        // Non-empty allowedCredentialIDs restricts results.
        #expect(vault.passkeys(forRelyingParty: "example.com", allowedCredentialIDs: [pk2.credentialID]).map(\.id) == [c2.id])
        #expect(vault.passkeys(forRelyingParty: "example.com", allowedCredentialIDs: [pkOther.credentialID]).isEmpty)

        // Exact credentialID + relyingPartyID lookup refuses cross-RP mismatch.
        #expect(vault.passkey(credentialID: pk1.credentialID, relyingPartyID: "example.com")?.id == c1.id)
        #expect(vault.passkey(credentialID: pk1.credentialID, relyingPartyID: "other.org") == nil)
        #expect(vault.passkey(credentialID: pkOther.credentialID, relyingPartyID: "other.org")?.id == cOther.id)

        // Deleted passkeys are excluded.
        try vault.delete(c1.id)
        #expect(vault.passkeys(forRelyingParty: "example.com").map(\.id) == [c2.id])
        #expect(vault.passkey(credentialID: pk1.credentialID, relyingPartyID: "example.com") == nil)
    }
}
