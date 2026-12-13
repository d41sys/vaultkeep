import CryptoKit
import Foundation
import Testing
@testable import VaultCore
#if os(macOS)
import Darwin
import Synchronization
#endif

private func fastTestKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: Data((0..<16).map { UInt8($0) }))
}

private func buildSSHSIGPayload(
    magic: [UInt8] = Array("SSHSIG".utf8),
    namespace: String,
    reserved: Data = Data(),
    hashAlgorithm: String,
    hash: Data,
    trailing: Data = Data()
) -> Data {
    var writer = SSHWireWriter()
    writer.writeRaw(magic)
    writer.writeUTF8String(namespace)
    writer.writeString(reserved)
    writer.writeUTF8String(hashAlgorithm)
    writer.writeString(hash)
    writer.writeRaw(trailing)
    return writer.data
}

private func buildRawOpenSSHPEM(
    cipherName: String = "none",
    kdfName: String = "none",
    kdfOptions: Data = Data(),
    numberOfKeys: UInt32 = 1,
    outerPubBlob: Data,
    checkint1: UInt32 = 0x1122_3344,
    checkint2: UInt32 = 0x1122_3344,
    innerKeyType: String = "ssh-ed25519",
    innerPub32: Data,
    priv64: Data,
    comment: String = "test@vaultkeep",
    customPadding: [UInt8]? = nil,
    outerTrailing: Data = Data()
) -> String {
    var priv = SSHWireWriter()
    priv.writeUInt32(checkint1)
    priv.writeUInt32(checkint2)
    priv.writeUTF8String(innerKeyType)
    priv.writeString(innerPub32)
    priv.writeString(priv64)
    priv.writeUTF8String(comment)

    if let customPadding {
        priv.writeRaw(customPadding)
    } else {
        let padLen = (8 - (priv.bytes.count % 8)) % 8
        if padLen > 0 {
            for i in 1...padLen { priv.writeByte(UInt8(i)) }
        }
    }

    var outer = SSHWireWriter()
    outer.writeRaw(Array("openssh-key-v1\0".utf8))
    outer.writeUTF8String(cipherName)
    outer.writeUTF8String(kdfName)
    outer.writeString(kdfOptions)
    outer.writeUInt32(numberOfKeys)
    outer.writeString(outerPubBlob)
    outer.writeString(priv.bytes)
    outer.writeRaw(outerTrailing)

    let b64 = outer.data.base64EncodedString()
    return "\(SSHKeyCodec.pemHeader)\n\(b64)\n\(SSHKeyCodec.pemFooter)\n"
}

@Suite struct SSHKeyCodecTests {
    @Test(arguments: ["", "a", "ab", "abc", "abcd", "abcde", "abcdef", "abcdefg", "user@example.com"])
    func ed25519KeygenAndOpenSSHPEMRoundTripAllPaddingLengths(comment: String) throws {
        let pair = try SSHKeyCodec.generateEd25519KeyPair(comment: comment)
        #expect(pair.publicKey.algorithm == "ssh-ed25519")
        #expect(pair.publicKey.rawPublicKey.count == 32)
        #expect(pair.publicKey.wireBlob.count == 51)
        #expect(pair.publicKey.fingerprintSHA256.hasPrefix("SHA256:"))
        #expect(!pair.publicKey.fingerprintSHA256.contains("="))

        let pem = pair.encodePrivateKeyPEM()
        #expect(pem.hasPrefix("\(SSHKeyCodec.pemHeader)\n"))
        #expect(pem.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(SSHKeyCodec.pemFooter))

        let parsed = try SSHKeyCodec.parsePrivateKeyPEM(pem)
        #expect(parsed == pair)
        #expect(parsed.publicKey.fingerprintSHA256 == pair.publicKey.fingerprintSHA256)
        #expect(parsed.publicKey.authorizedKeysLine == pair.publicKey.authorizedKeysLine)

        let parsedPub = try SSHKeyCodec.parseAuthorizedKeysLine(pair.publicKey.authorizedKeysLine)
        #expect(parsedPub == pair.publicKey)

        // Verify signature produced by PEM validates with CryptoKit Ed25519 public key.
        let message = Data("hello ssh signing".utf8)
        let sigBlob = try SSHKeyCodec.sign(
            data: message,
            expectedPublicKeyBlob: pair.publicKey.wireBlob,
            privateKeyPEM: pem
        )
        var reader = SSHWireReader(sigBlob)
        #expect(try reader.readUTF8String() == "ssh-ed25519")
        let rawSig = try reader.readStringData()
        try reader.assertAtEnd()
        let verifyKey = try Curve25519.Signing.PublicKey(rawRepresentation: pair.publicKey.rawPublicKey)
        #expect(verifyKey.isValidSignature(rawSig, for: message))
    }

    @Test func descriptionAndDebugDescriptionRedactPrivateMaterial() throws {
        let pair = try SSHKeyCodec.generateEd25519KeyPair(comment: "dev@mac")
        let desc = String(describing: pair)
        let debugDesc = String(reflecting: pair)

        #expect(desc.contains("privateKey: <redacted>"))
        #expect(debugDesc.contains("privateKey: <redacted>"))
        #expect(desc.contains(pair.publicKey.fingerprintSHA256))
        #expect(!desc.contains("OPENSSH PRIVATE KEY"))
        #expect(!debugDesc.contains("OPENSSH PRIVATE KEY"))
    }

    @Test func rejectsTamperedPublicKeysInPEM() throws {
        let keyA = Curve25519.Signing.PrivateKey()
        let keyB = Curve25519.Signing.PrivateKey()
        let pubA = keyA.publicKey.rawRepresentation
        let pubB = keyB.publicKey.rawRepresentation
        let blobA = SSHKeyCodec.encodePublicKeyBlob(rawPublicKey: pubA)
        let blobB = SSHKeyCodec.encodePublicKeyBlob(rawPublicKey: pubB)
        let privA = keyA.rawRepresentation + pubA

        // 1. Tampered outer publicKeyBlob
        let badOuter = buildRawOpenSSHPEM(outerPubBlob: blobB, innerPub32: pubA, priv64: privA)
        #expect(throws: SSHKeyError.mismatchedPublicKey) {
            try SSHKeyCodec.parsePrivateKeyPEM(badOuter)
        }

        // 2. Tampered inner pub32
        let badInner = buildRawOpenSSHPEM(outerPubBlob: blobA, innerPub32: pubB, priv64: privA)
        #expect(throws: SSHKeyError.mismatchedPublicKey) {
            try SSHKeyCodec.parsePrivateKeyPEM(badInner)
        }

        // 3. Tampered priv64[32..<64]
        let badPrivPub = buildRawOpenSSHPEM(outerPubBlob: blobA, innerPub32: pubA, priv64: keyA.rawRepresentation + pubB)
        #expect(throws: SSHKeyError.mismatchedPublicKey) {
            try SSHKeyCodec.parsePrivateKeyPEM(badPrivPub)
        }
    }

    @Test func rejectsInvalidPaddingAndTrailingBytesInPEM() throws {
        let key = Curve25519.Signing.PrivateKey()
        let pub = key.publicKey.rawRepresentation
        let blob = SSHKeyCodec.encodePublicKeyBlob(rawPublicKey: pub)
        let priv64 = key.rawRepresentation + pub

        // Comment "abc" produces unpaddedLen = 4+4+(4+11)+(4+32)+(4+64)+(4+3) = 134 -> expected padLen = 2 ([1, 2]).
        let wrongPadByte = buildRawOpenSSHPEM(
            outerPubBlob: blob, innerPub32: pub, priv64: priv64, comment: "abc", customPadding: [1, 0]
        )
        #expect(throws: SSHKeyError.invalidPadding) {
            try SSHKeyCodec.parsePrivateKeyPEM(wrongPadByte)
        }

        let shortPad = buildRawOpenSSHPEM(
            outerPubBlob: blob, innerPub32: pub, priv64: priv64, comment: "abc", customPadding: [1]
        )
        #expect(throws: SSHKeyError.invalidPadding) {
            try SSHKeyCodec.parsePrivateKeyPEM(shortPad)
        }

        let trailingInsidePrivate = buildRawOpenSSHPEM(
            outerPubBlob: blob, innerPub32: pub, priv64: priv64, comment: "abc", customPadding: [1, 2, 3]
        )
        #expect(throws: SSHKeyError.trailingData) {
            try SSHKeyCodec.parsePrivateKeyPEM(trailingInsidePrivate)
        }

        // Comment "abcde" produces unpaddedLen = 136 (multiple of 8 -> expected padLen = 0). Adding 8 bytes must fail.
        let extraFullBlock = buildRawOpenSSHPEM(
            outerPubBlob: blob, innerPub32: pub, priv64: priv64, comment: "abcde",
            customPadding: [1, 2, 3, 4, 5, 6, 7, 8]
        )
        #expect(throws: SSHKeyError.trailingData) {
            try SSHKeyCodec.parsePrivateKeyPEM(extraFullBlock)
        }

        let trailingOuter = buildRawOpenSSHPEM(
            outerPubBlob: blob, innerPub32: pub, priv64: priv64, outerTrailing: Data([0xAA])
        )
        #expect(throws: SSHKeyError.trailingData) {
            try SSHKeyCodec.parsePrivateKeyPEM(trailingOuter)
        }
    }

    @Test func rejectsEncryptedKeysAndMalformedHeaders() throws {
        let key = Curve25519.Signing.PrivateKey()
        let pub = key.publicKey.rawRepresentation
        let blob = SSHKeyCodec.encodePublicKeyBlob(rawPublicKey: pub)
        let priv64 = key.rawRepresentation + pub

        let encryptedPEM = buildRawOpenSSHPEM(
            cipherName: "aes256-ctr", kdfName: "bcrypt", outerPubBlob: blob, innerPub32: pub, priv64: priv64
        )
        #expect(throws: SSHKeyError.encryptedKeyUnsupported) {
            try SSHKeyCodec.parsePrivateKeyPEM(encryptedPEM)
        }

        let checkintMismatch = buildRawOpenSSHPEM(
            outerPubBlob: blob, checkint1: 1, checkint2: 2, innerPub32: pub, priv64: priv64
        )
        #expect(throws: SSHKeyError.self) {
            try SSHKeyCodec.parsePrivateKeyPEM(checkintMismatch)
        }

        // Overflowing UInt32 string length in wire reader
        var overflowBuf = Data("openssh-key-v1\0".utf8)
        overflowBuf.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF])
        let overflowPEM = "\(SSHKeyCodec.pemHeader)\n\(overflowBuf.base64EncodedString())\n\(SSHKeyCodec.pemFooter)\n"
        #expect(throws: SSHKeyError.self) {
            try SSHKeyCodec.parsePrivateKeyPEM(overflowPEM)
        }
    }

    @Test func credentialMappingRoundTripsInVault() throws {
        let vault = try UnlockedVault.create(password: "vault-pass", kdf: fastTestKDF())
        let pair = try SSHKeyCodec.generateEd25519KeyPair(comment: "alice@workstation")
        let draft = SSHKeyCodec.makeCredentialDraft(title: "Git Signing Key", keyPair: pair, notes: "Primary key")
        let saved = vault.add(draft)

        #expect(SSHKeyCodec.isSSHKeyCredential(saved))
        #expect(saved.tags.value.contains(SSHKeyCodec.credentialTag))
        #expect(saved.password.value.isEmpty)
        #expect(saved.customFields.value.contains { $0.name == SSHKeyCodec.privateKeyFieldName && $0.isSecret })

        let extractedPub = SSHKeyCodec.extractPublicKey(from: saved)
        #expect(extractedPub == pair.publicKey)
        let extractedPair = try SSHKeyCodec.extractKeyPair(from: saved)
        #expect(extractedPair == pair)
    }
}

@Suite struct SSHAgentProtocolTests {
    @Test func bigEndianFramingAndSizeCaps() throws {
        let payload = Data([SSHAgentMessageType.requestIdentities.rawValue])
        let frame = try SSHAgentProtocol.encodeFrame(payload)
        #expect(Array(frame) == [0x00, 0x00, 0x00, 0x01, 0x0B])
        #expect(try SSHAgentProtocol.decodeFrameLength(frame.prefix(4)) == 1)

        #expect(throws: SSHAgentFramingError.emptyFrame) {
            try SSHAgentProtocol.decodeFrameLength(Data([0, 0, 0, 0]))
        }
        #expect(throws: SSHAgentFramingError.frameTooLarge(262_145)) {
            // 262_145 = 0x00040001
            try SSHAgentProtocol.decodeFrameLength(Data([0x00, 0x04, 0x00, 0x01]))
        }
        #expect(throws: SSHAgentFramingError.frameTooLarge(SSHAgentProtocol.maxMessageLength + 1)) {
            try SSHAgentProtocol.encodeFrame(Data(repeating: 0x01, count: SSHAgentProtocol.maxMessageLength + 1))
        }
    }

    @Test func sshsigParsingStrictnessAndGitOnlyLabeling() {
        let sha256Hash = Data(repeating: 0xAB, count: 32)
        let sha512Hash = Data(repeating: 0xCD, count: 64)

        let gitSha256 = buildSSHSIGPayload(namespace: "git", hashAlgorithm: "sha256", hash: sha256Hash)
        let gitPurpose256 = SSHAgentProtocol.classifySigningPurpose(gitSha256)
        #expect(gitPurpose256 == .gitCommitSigning(hashAlgorithm: "sha256", messageHash: sha256Hash))
        #expect(gitPurpose256.displayTitle == "Git commit signing")

        let gitSha512 = buildSSHSIGPayload(namespace: "git", hashAlgorithm: "sha512", hash: sha512Hash)
        let gitPurpose512 = SSHAgentProtocol.classifySigningPurpose(gitSha512)
        #expect(gitPurpose512 == .gitCommitSigning(hashAlgorithm: "sha512", messageHash: sha512Hash))
        #expect(gitPurpose512.displayTitle == "Git commit signing")

        // Non-git namespace MUST NOT be labeled "Git commit signing".
        let fileSig = buildSSHSIGPayload(namespace: "file", hashAlgorithm: "sha256", hash: sha256Hash)
        let filePurpose = SSHAgentProtocol.classifySigningPurpose(fileSig)
        #expect(filePurpose == .sshsig(namespace: "file", hashAlgorithm: "sha256", messageHash: sha256Hash))
        #expect(filePurpose.displayTitle != "Git commit signing")
        #expect(filePurpose.displayTitle == "SSHSIG signing (file)")

        // Non-empty reserved -> rejected
        let nonEmptyReserved = buildSSHSIGPayload(
            namespace: "git", reserved: Data([0x01]), hashAlgorithm: "sha256", hash: sha256Hash
        )
        #expect(SSHAgentProtocol.parseSSHSIG(nonEmptyReserved) == nil)
        #expect(SSHAgentProtocol.classifySigningPurpose(nonEmptyReserved) == .sshAuthentication)

        // Wrong hash length -> rejected
        let badSha256Len = buildSSHSIGPayload(
            namespace: "git", hashAlgorithm: "sha256", hash: Data(repeating: 0x01, count: 31)
        )
        #expect(SSHAgentProtocol.parseSSHSIG(badSha256Len) == nil)

        let badSha512Len = buildSSHSIGPayload(
            namespace: "git", hashAlgorithm: "sha512", hash: sha256Hash
        )
        #expect(SSHAgentProtocol.parseSSHSIG(badSha512Len) == nil)

        // Trailing bytes -> rejected
        let trailing = buildSSHSIGPayload(
            namespace: "git", hashAlgorithm: "sha256", hash: sha256Hash, trailing: Data([0x00])
        )
        #expect(SSHAgentProtocol.parseSSHSIG(trailing) == nil)

        // Unsupported hash algorithm -> rejected
        let sha1 = buildSSHSIGPayload(
            namespace: "git", hashAlgorithm: "sha1", hash: Data(repeating: 0x01, count: 20)
        )
        #expect(SSHAgentProtocol.parseSSHSIG(sha1) == nil)

        // Control chars / empty / over-64-byte namespace -> rejected
        let newlineNS = buildSSHSIGPayload(namespace: "git\n", hashAlgorithm: "sha256", hash: sha256Hash)
        #expect(SSHAgentProtocol.parseSSHSIG(newlineNS) == nil)

        let longNS = buildSSHSIGPayload(namespace: String(repeating: "a", count: 65), hashAlgorithm: "sha256", hash: sha256Hash)
        #expect(SSHAgentProtocol.parseSSHSIG(longNS) == nil)

        let emptyNS = buildSSHSIGPayload(namespace: "", hashAlgorithm: "sha256", hash: sha256Hash)
        #expect(SSHAgentProtocol.parseSSHSIG(emptyNS) == nil)
    }

    @Test func rejectsAllMutatingOpcodesAndNonZeroFlags() async throws {
        let pair = try SSHKeyCodec.generateEd25519KeyPair(comment: "unit@test")
        let peer = SSHAgentPeerInfo(pid: 1234, uid: 501, executablePath: "/usr/bin/ssh")

        let mutatingOpcodes: [UInt8] = [
            SSHAgentMessageType.addIdentity.rawValue,
            SSHAgentMessageType.removeIdentity.rawValue,
            SSHAgentMessageType.removeAllIdentities.rawValue,
            SSHAgentMessageType.addSmartcardKey.rawValue,
            SSHAgentMessageType.removeSmartcardKey.rawValue,
            SSHAgentMessageType.lock.rawValue,
            SSHAgentMessageType.unlock.rawValue,
            SSHAgentMessageType.addIDConstrained.rawValue,
            SSHAgentMessageType.addSmartcardKeyConstrained.rawValue,
            SSHAgentMessageType.extensionRequest.rawValue,
            200,
        ]
        for opcode in mutatingOpcodes {
            let reply = await SSHAgentProtocol.handle(
                message: Data([opcode, 0x00, 0x00, 0x00, 0x00]),
                peer: peer,
                listIdentities: { [SSHAgentIdentity(publicKey: pair.publicKey)] },
                sign: { _ in Issue.record("sign must not be invoked for opcode \(opcode)"); return nil }
            )
            #expect(reply == SSHAgentProtocol.failureResponse)
        }

        // Trailing bytes on REQUEST_IDENTITIES must fail.
        let trailingIdentities = await SSHAgentProtocol.handle(
            message: Data([SSHAgentMessageType.requestIdentities.rawValue, 0x00]),
            peer: peer,
            listIdentities: { [SSHAgentIdentity(publicKey: pair.publicKey)] },
            sign: { _ in nil }
        )
        #expect(trailingIdentities == SSHAgentProtocol.failureResponse)

        // Non-zero flags on SIGN_REQUEST must fail without invoking callback.
        for flags: UInt32 in [1, 2, 4, 0x8000_0000] {
            let req = SSHAgentProtocol.encodeSignRequest(
                keyBlob: pair.publicKey.wireBlob,
                data: Data("payload".utf8),
                flags: flags
            )
            let reply = await SSHAgentProtocol.handle(
                message: req,
                peer: peer,
                listIdentities: { [] },
                sign: { _ in Issue.record("sign must not be invoked for non-zero flags \(flags)"); return nil }
            )
            #expect(reply == SSHAgentProtocol.failureResponse)
        }
    }
}

#if os(macOS)
private func runSubprocess(
    executable: String,
    arguments: [String],
    environment: [String: String]? = nil,
    stdinData: Data? = nil
) throws -> (exitCode: Int32, stdout: String, stderr: String) {
    let process = Process()
    process.executableURL = URL(filePath: executable)
    process.arguments = arguments
    if let environment {
        var merged = ProcessInfo.processInfo.environment
        for (k, v) in environment { merged[k] = v }
        process.environment = merged
    }
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe
    if let stdinData {
        let inPipe = Pipe()
        process.standardInput = inPipe
        try process.run()
        inPipe.fileHandleForWriting.write(stdinData)
        try inPipe.fileHandleForWriting.close()
    } else {
        try process.run()
    }
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (
        process.terminationStatus,
        String(decoding: outData, as: UTF8.self),
        String(decoding: errData, as: UTF8.self)
    )
}

private func exchangeUnixSocket(socketPath: String, payload: Data) throws -> Data {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    #expect(fd >= 0)
    defer { _ = Darwin.close(fd) }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let pathBytes = Array(socketPath.utf8)
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        buf.copyBytes(from: pathBytes)
        buf[pathBytes.count] = 0
    }
    let connected = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    #expect(connected == 0)

    try SSHAgentFrameIO.writeFrame(fd: fd, payload: payload)
    guard let reply = try SSHAgentFrameIO.readFrame(fd: fd) else {
        throw SSHAgentFramingError.truncated
    }
    return reply
}

@Suite struct SSHAgentLiveOpenSSHTests {
    @Test func rejectsStickyParentAndOverlongSocketPaths() {
        let tooLong = SSHAgentSocketServer(path: "/" + String(repeating: "a", count: 110)) { _, _ in
            SSHAgentProtocol.failureResponse
        }
        #expect(throws: SSHAgentSocketError.pathTooLong) {
            try tooLong.start()
        }

        // /tmp has the sticky bit (01777) and is owned by root; binding directly inside /tmp must be rejected.
        let stickyParent = SSHAgentSocketServer(path: "/tmp/vk-sticky-test.sock") { _, _ in
            SSHAgentProtocol.failureResponse
        }
        #expect(throws: SSHAgentSocketError.insecureParentDirectory) {
            try stickyParent.start()
        }
    }

    @Test func liveSocketWithOpenSSHBinariesAndApproveDenyFlows() async throws {
        let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let tempDir = "/tmp/vk-ssh-\(suffix)"
        let socketPath = "\(tempDir)/a.sock"
        #expect(socketPath.utf8.count < 104)

        try FileManager.default.createDirectory(
            atPath: tempDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(atPath: tempDir) }

        let keyPair = try SSHKeyCodec.generateEd25519KeyPair(comment: "vaultkeep-live@test")
        let keyPEM = keyPair.encodePrivateKeyPEM()
        let approvalGate = Mutex(true)
        let observedPurposes = Mutex<[SSHSigningPurpose]>([])
        let observedPeers = Mutex<[SSHAgentPeerInfo]>([])

        let server = SSHAgentSocketServer(
            path: socketPath,
            listIdentities: { [SSHAgentIdentity(publicKey: keyPair.publicKey)] },
            sign: { request in
                observedPurposes.withLock { $0.append(request.purpose) }
                observedPeers.withLock { $0.append(request.peer) }
                guard approvalGate.withLock({ $0 }) else { return nil }
                return try? SSHKeyCodec.sign(
                    data: request.data,
                    expectedPublicKeyBlob: request.keyBlob,
                    privateKeyPEM: keyPEM
                )
            }
        )
        try server.start()
        defer { server.stop() }

        // Verify socket file permissions are strictly 0600.
        var st = stat()
        #expect(Darwin.lstat(socketPath, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // 1. Live `/usr/bin/ssh-add -L` against our real Unix socket!
        let sshAdd = try runSubprocess(
            executable: "/usr/bin/ssh-add",
            arguments: ["-L"],
            environment: ["SSH_AUTH_SOCK": socketPath]
        )
        #expect(sshAdd.exitCode == 0, "ssh-add stderr: \(sshAdd.stderr)")
        #expect(sshAdd.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == keyPair.publicKey.authorizedKeysLine)

        // 2. Live `/usr/bin/ssh-keygen -lf` comparing exact SHA-256 fingerprint!
        let pubPath = "\(tempDir)/id_ed25519.pub"
        try (keyPair.publicKey.authorizedKeysLine + "\n").write(toFile: pubPath, atomically: true, encoding: .utf8)
        let keygenLF = try runSubprocess(executable: "/usr/bin/ssh-keygen", arguments: ["-lf", pubPath])
        #expect(keygenLF.exitCode == 0, "ssh-keygen -lf stderr: \(keygenLF.stderr)")
        #expect(keygenLF.stdout.contains(keyPair.publicKey.fingerprintSHA256))

        // 3. Live `/usr/bin/ssh-keygen -yf` proving OpenSSH accepts our encoded PEM private key!
        let privPath = "\(tempDir)/id_ed25519"
        try keyPEM.write(toFile: privPath, atomically: true, encoding: .utf8)
        #expect(Darwin.chmod(privPath, 0o600) == 0)
        let keygenYF = try runSubprocess(executable: "/usr/bin/ssh-keygen", arguments: ["-yf", privPath])
        #expect(keygenYF.exitCode == 0, "ssh-keygen -yf stderr: \(keygenYF.stderr)")
        let expectedBasePub = "\(SSHKeyCodec.algorithmEd25519) \(keyPair.publicKey.wireBlob.base64EncodedString())"
        let keygenYFLine = keygenYF.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(keygenYFLine == keyPair.publicKey.authorizedKeysLine || keygenYFLine == expectedBasePub)

        // 4. Live `/usr/bin/ssh-keygen -Y sign -n git` + `-Y verify` end-to-end through our SSH agent!
        let msgPath = "\(tempDir)/commit.txt"
        let msgData = Data("tree 4b825dc642cb6eb9a060e54bf8d69288fbee4904\n\nSigned commit\n".utf8)
        try msgData.write(to: URL(filePath: msgPath))
        let signRun = try runSubprocess(
            executable: "/usr/bin/ssh-keygen",
            arguments: ["-Y", "sign", "-n", "git", "-f", pubPath, msgPath],
            environment: ["SSH_AUTH_SOCK": socketPath]
        )
        #expect(signRun.exitCode == 0, "ssh-keygen -Y sign stderr: \(signRun.stderr)")

        let allowedSignersPath = "\(tempDir)/allowed_signers"
        try "test@vaultkeep \(expectedBasePub)\n".write(toFile: allowedSignersPath, atomically: true, encoding: .utf8)
        let verifyRun = try runSubprocess(
            executable: "/usr/bin/ssh-keygen",
            arguments: [
                "-Y", "verify",
                "-f", allowedSignersPath,
                "-I", "test@vaultkeep",
                "-n", "git",
                "-s", "\(msgPath).sig",
            ],
            stdinData: msgData
        )
        #expect(verifyRun.exitCode == 0, "ssh-keygen -Y verify stderr: \(verifyRun.stderr)")

        let recordedPurposes = observedPurposes.withLock { $0 }
        #expect(recordedPurposes.count == 1)
        if case .gitCommitSigning = recordedPurposes.first {
            // Expected Git commit signing classification
        } else {
            Issue.record("Expected .gitCommitSigning, got \(String(describing: recordedPurposes.first))")
        }
        let recordedPeers = observedPeers.withLock { $0 }
        #expect(recordedPeers.first?.pid ?? 0 > 0)
        #expect(recordedPeers.first?.uid == Darwin.geteuid())

        // 5. Raw socket signing round-trips: Approve -> SIGN_RESPONSE (14), Deny -> FAILURE (5), Mutate -> FAILURE (5).
        let authPayload = Data("ssh-userauth-challenge".utf8)
        let signReq = SSHAgentProtocol.encodeSignRequest(
            keyBlob: keyPair.publicKey.wireBlob,
            data: authPayload,
            flags: 0
        )
        let approvedReply = try exchangeUnixSocket(socketPath: socketPath, payload: signReq)
        #expect(approvedReply.first == SSHAgentMessageType.signResponse.rawValue)

        approvalGate.withLock { $0 = false }
        let deniedReply = try exchangeUnixSocket(socketPath: socketPath, payload: signReq)
        #expect(deniedReply == SSHAgentProtocol.failureResponse)

        let mutateReply = try exchangeUnixSocket(
            socketPath: socketPath,
            payload: Data([SSHAgentMessageType.addIdentity.rawValue, 0x00])
        )
        #expect(mutateReply == SSHAgentProtocol.failureResponse)

        // 6. Stop cleans up socket file.
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: socketPath))
    }

    @Test func stopDoesNotUnlinkReplacedInode() throws {
        let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let tempDir = "/tmp/vk-ssh-\(suffix)"
        let socketPath = "\(tempDir)/a.sock"

        try FileManager.default.createDirectory(
            atPath: tempDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(atPath: tempDir) }

        let server = SSHAgentSocketServer(path: socketPath) { _, _ in SSHAgentProtocol.failureResponse }
        try server.start()

        // Replace the socket file with a different regular file (different inode).
        try FileManager.default.removeItem(atPath: socketPath)
        try Data("sentinel".utf8).write(to: URL(filePath: socketPath))

        server.stop()
        #expect(FileManager.default.fileExists(atPath: socketPath))
        #expect(try String(contentsOfFile: socketPath, encoding: .utf8) == "sentinel")
    }
}
#endif
