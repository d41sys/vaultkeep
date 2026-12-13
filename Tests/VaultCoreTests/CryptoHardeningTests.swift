import CryptoKit
import Foundation
import Testing
@testable import VaultCore

private func minimalValidKDF() -> KDFParams {
    KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 0xAB, count: 8))
}

@Suite struct CryptoHardeningTests {
    @Test func secureMemoryZeroizeClearsDataAndBytes() {
        var small = Data([0x01, 0x02, 0x03, 0x04])
        SecureMemory.zeroize(&small)
        #expect(small.count == 4)
        #expect(small.allSatisfy { $0 == 0 })

        var large = Data((0 ..< 256).map { UInt8($0 & 0xFF) })
        SecureMemory.zeroize(&large)
        #expect(large.count == 256)
        #expect(large.allSatisfy { $0 == 0 })

        var bytes: [UInt8] = [0xDE, 0xAD, 0xBE, 0xEF, 0x42]
        SecureMemory.zeroize(&bytes)
        #expect(bytes == [0, 0, 0, 0, 0])
    }

    @Test func secureMemoryZeroizeHandlesEmptyBuffers() {
        var emptyData = Data()
        SecureMemory.zeroize(&emptyData)
        #expect(emptyData.isEmpty)

        var emptyBytes: [UInt8] = []
        SecureMemory.zeroize(&emptyBytes)
        #expect(emptyBytes.isEmpty)
    }

    @Test func kdfValidateRejectsLowerBoundViolations() {
        let validSalt = Data(repeating: 0x11, count: 8)

        // memoryKiB < 8 * parallelism
        #expect(throws: VaultError.unsupportedKDF) {
            try KDFParams(memoryKiB: 0, iterations: 1, parallelism: 1, salt: validSalt).validate()
        }
        #expect(throws: VaultError.unsupportedKDF) {
            try KDFParams(memoryKiB: 7, iterations: 1, parallelism: 1, salt: validSalt).validate()
        }
        #expect(throws: VaultError.unsupportedKDF) {
            try KDFParams(memoryKiB: 31, iterations: 1, parallelism: 4, salt: validSalt).validate()
        }

        // iterations == 0
        #expect(throws: VaultError.unsupportedKDF) {
            try KDFParams(memoryKiB: 8, iterations: 0, parallelism: 1, salt: validSalt).validate()
        }

        // parallelism == 0
        #expect(throws: VaultError.unsupportedKDF) {
            try KDFParams(memoryKiB: 8, iterations: 1, parallelism: 0, salt: validSalt).validate()
        }

        // salt.count < 8
        #expect(throws: VaultError.unsupportedKDF) {
            try KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data()).validate()
        }
        #expect(throws: VaultError.unsupportedKDF) {
            try KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 0x22, count: 7)).validate()
        }

        // deriveKey also enforces validation before touching CArgon2
        #expect(throws: VaultError.unsupportedKDF) {
            _ = try KDFParams(memoryKiB: 7, iterations: 1, parallelism: 1, salt: validSalt).deriveKey(password: "pw")
        }
    }

    @Test func kdfValidateRejectsUpperBoundAndOverflowInputs() {
        let validSalt = Data(repeating: 0x11, count: 16)

        // parallelism near UInt32.max must not overflow 8 * parallelism
        #expect(throws: VaultError.unsupportedKDF) {
            try KDFParams(memoryKiB: 64, iterations: 1, parallelism: .max, salt: validSalt).validate()
        }
        #expect(throws: VaultError.unsupportedKDF) {
            try KDFParams(memoryKiB: KDFParams.maxMemoryKiB + 1, iterations: 1, parallelism: 1, salt: validSalt).validate()
        }
        #expect(throws: VaultError.unsupportedKDF) {
            try KDFParams(memoryKiB: 8, iterations: KDFParams.maxIterations + 1, parallelism: 1, salt: validSalt).validate()
        }
        #expect(throws: VaultError.unsupportedKDF) {
            try KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 0x33, count: KDFParams.maxSaltBytes + 1)).validate()
        }
    }

    @Test func kdfValidateAcceptsBoundaryMinima() throws {
        try minimalValidKDF().validate()
        try KDFParams(memoryKiB: 32, iterations: 1, parallelism: 4, salt: Data(repeating: 0x44, count: 8)).validate()
    }

    @Test func passwordWrappedKeyUnwrapRejectsNon32ByteKeyPayloads() throws {
        let kdf = minimalValidKDF()
        let password = "test-master-password"
        let kek = try kdf.deriveKey(password: password)

        for badLength in [0, 1, 16, 31, 33, 64] {
            let badPayload = Data(repeating: 0x5A, count: badLength)
            let sealed = try AES.GCM.seal(badPayload, using: kek, authenticating: PasswordWrappedKey.aad).combined!
            let wrapped = PasswordWrappedKey(kdf: kdf, sealed: sealed, tag: Data(repeating: 0, count: 32))
            #expect(throws: VaultError.wrongPasswordOrCorrupted) {
                _ = try wrapped.unwrap(password: password)
            }
        }

        // Valid 32-byte key still unwraps cleanly.
        let validKey = SymmetricKey(size: .bits256)
        let wrapped = try PasswordWrappedKey.wrap(validKey, password: password, kdf: kdf,
                                                  vaultID: UUID(), stamp: Stamp(millis: 1, counter: 0, node: UUID()))
        let unwrapped = try wrapped.unwrap(password: password)
        #expect(unwrapped == validKey)
    }

    @Test func sealedRecordRoundTripPreservesCredential() throws {
        let vaultID = UUID()
        let key = SymmetricKey(size: .bits256)
        let vault = try UnlockedVault.create(password: "pw", kdf: minimalValidKDF())
        let cred = vault.add(CredentialDraft(title: "Example", urls: ["https://example.com"],
                                             username: "alice", password: "correct-horse-battery"))
        let sealed = try SealedRecord.seal(cred, sequence: 1, vaultID: vaultID, key: key)
        let opened = try sealed.open(vaultID: vaultID, key: key)
        #expect(opened == cred)
    }

    @Test func argon2idReferenceVectorStillMatchesAfterSecureWipeChange() throws {
        let params = KDFParams(memoryKiB: 1 << 16, iterations: 2, parallelism: 1, salt: Data("somesalt".utf8))
        let hex = try params.deriveKey(password: "password").rawData.map { String(format: "%02x", $0) }.joined()
        #expect(hex == "09316115d5cf24ed5a15a31a3ba326e5cf32edc24702987c02b6566f61913cf7")
    }
}
