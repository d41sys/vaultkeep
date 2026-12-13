import Foundation
import Testing
@testable import VaultCore

private func fastCLIKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

private func makeTempDir(_ prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appending(path: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// Builds a structurally valid OpenSSH binary private key (`openssh-key-v1\0` header).
private func makeOpenSSHPrivateKey(cipherName: String, kdfName: String = "none") -> String {
    func sshString(_ data: Data) -> Data {
        var len = UInt32(data.count).bigEndian
        var out = Data(bytes: &len, count: 4)
        out.append(data)
        return out
    }

    var blob = Data("openssh-key-v1\0".utf8)
    blob.append(sshString(Data(cipherName.utf8)))
    blob.append(sshString(Data(kdfName.utf8)))
    blob.append(sshString(Data())) // kdfoptions
    var numKeys = UInt32(1).bigEndian
    blob.append(Data(bytes: &numKeys, count: 4))
    blob.append(sshString(Data("ssh-ed25519-pub-placeholder".utf8)))
    blob.append(sshString(Data("SYNTHETIC_PRIVATE_KEY_MATERIAL_DO_NOT_LEAK_987654321".utf8)))

    let b64 = blob.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
    return """
    -----BEGIN OPENSSH PRIVATE KEY-----
    \(b64)
    -----END OPENSSH PRIVATE KEY-----
    """
}

private func makeSampleVaultData(password: String = "master-pass-123") throws -> (Data, [String: Credential]) {
    let vault = try UnlockedVault.create(password: password, kdf: fastCLIKDF())
    let github = vault.add(CredentialDraft(
        title: "GitHub Personal",
        urls: ["https://github.com/login"],
        username: "alice",
        password: "gh-super-secret-password-991",
        notes: "Primary developer account",
        totpSecret: "JBSWY3DPEHPK3PXP",
        customFields: [
            CustomField(name: "Recovery Code", value: "REC-SECRET-4411", isSecret: true),
            CustomField(name: "Org", value: "open-source", isSecret: false),
        ],
        tags: ["dev", "code"],
        favorite: true
    ))
    let acmeDev = vault.add(CredentialDraft(
        title: "Acme Dev",
        urls: ["https://dev.acme.example"],
        username: "alice@acme.example",
        password: "acme-dev-secret-password-222",
        totpSecret: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ",
        tags: ["work"]
    ))
    let acmeProd = vault.add(CredentialDraft(
        title: "Acme Prod",
        urls: ["https://prod.acme.example"],
        username: "alice-ops@acme.example",
        password: "acme-prod-secret-password-333",
        totpSecret: "MFRGGZDFMZTWQ2LK",
        tags: ["work", "prod"]
    ))
    let deleted = vault.add(CredentialDraft(
        title: "Deleted Account",
        username: "old",
        password: "deleted-secret-000"
    ))
    try vault.delete(deleted.id)

    return (try vault.serialized(), [
        "github": github,
        "acmeDev": acmeDev,
        "acmeProd": acmeProd,
    ])
}

@Suite struct VaultCLIEngineTests {
    @Test func rejectsPasswordCLIArgumentsInAllForms() {
        let forbiddenInvocations: [[String]] = [
            ["--password", "secret", "list"],
            ["list", "--password", "secret"],
            ["-p", "secret", "list"],
            ["list", "-p", "secret"],
            ["--password=secret", "status"],
            ["status", "--password=secret"],
            ["-p=secret", "get", "GitHub"],
            ["generate", "--password=leak"],
            ["--help", "-p", "leak"],
        ]

        for args in forbiddenInvocations {
            var passwordPromptCalled = false
            let res = VaultCLIEngine.run(
                arguments: args,
                defaultVaultPath: "/nonexistent.vaultkeep",
                loadVaultData: { _ in Data() },
                readPassword: { _ in
                    passwordPromptCalled = true
                    return "never"
                }
            )
            #expect(res.exitCode != 0, "Expected rejection for args: \(args)")
            #expect(res.stdout.isEmpty)
            #expect(res.stderr.contains("disabled"))
            #expect(!passwordPromptCalled)
        }
    }

    @Test func listAndSearchRedactSecretsByDefaultInTextAndJSON() throws {
        let (data, _) = try makeSampleVaultData()
        let load: VaultCLIEngine.VaultDataLoader = { _ in data }
        let pw: VaultCLIEngine.PasswordProvider = { _ in "master-pass-123" }

        for args in [["list"], ["list", "--json"], ["search", "github"], ["search", "github", "--json"]] {
            let res = VaultCLIEngine.run(
                arguments: args,
                defaultVaultPath: "/tmp/test.vaultkeep",
                loadVaultData: load,
                readPassword: pw
            )
            #expect(res.exitCode == 0, "Command \(args) failed: \(res.stderr)")
            #expect(res.stdout.contains(VaultCLIEngine.redactedValue))
            #expect(!res.stdout.contains("gh-super-secret-password-991"))
            #expect(!res.stdout.contains("acme-dev-secret-password-222"))
            #expect(!res.stdout.contains("acme-prod-secret-password-333"))
            #expect(!res.stdout.contains("JBSWY3DPEHPK3PXP"))
            #expect(!res.stdout.contains("REC-SECRET-4411"))
            #expect(!res.stdout.contains("Deleted Account"))
        }

        // Searching by raw password must never match.
        let secretSearch = VaultCLIEngine.run(
            arguments: ["search", "gh-super-secret-password-991", "--json"],
            defaultVaultPath: "/tmp/test.vaultkeep",
            loadVaultData: load,
            readPassword: pw
        )
        #expect(secretSearch.exitCode == 0)
        #expect(secretSearch.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "[\n\n]")
    }

    @Test func getRedactsByDefaultAndRevealsOnlyWithRevealOrField() throws {
        let (data, creds) = try makeSampleVaultData()
        let load: VaultCLIEngine.VaultDataLoader = { _ in data }
        let pw: VaultCLIEngine.PasswordProvider = { _ in "master-pass-123" }
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let expectedTOTP = try #require(TOTP("JBSWY3DPEHPK3PXP")).code(at: fixedDate)

        // Default get (text): redacted.
        let defaultText = VaultCLIEngine.run(
            arguments: ["get", "GitHub"],
            defaultVaultPath: "/tmp/test.vaultkeep",
            now: fixedDate,
            loadVaultData: load,
            readPassword: pw
        )
        #expect(defaultText.exitCode == 0)
        #expect(defaultText.stdout.contains("GitHub Personal"))
        #expect(defaultText.stdout.contains("alice"))
        #expect(defaultText.stdout.contains(VaultCLIEngine.redactedValue))
        #expect(!defaultText.stdout.contains("gh-super-secret-password-991"))
        #expect(!defaultText.stdout.contains("JBSWY3DPEHPK3PXP"))
        #expect(!defaultText.stdout.contains("REC-SECRET-4411"))
        #expect(defaultText.stdout.contains("open-source"))

        // Default get (JSON): redacted.
        let defaultJSON = VaultCLIEngine.run(
            arguments: ["get", "GitHub", "--json"],
            defaultVaultPath: "/tmp/test.vaultkeep",
            now: fixedDate,
            loadVaultData: load,
            readPassword: pw
        )
        #expect(defaultJSON.exitCode == 0)
        #expect(!defaultJSON.stdout.contains("gh-super-secret-password-991"))
        #expect(!defaultJSON.stdout.contains("JBSWY3DPEHPK3PXP"))
        #expect(!defaultJSON.stdout.contains("REC-SECRET-4411"))

        // Explicit --reveal: shows password, TOTP, and secret custom field.
        let revealed = VaultCLIEngine.run(
            arguments: ["get", "GitHub", "--reveal", "--json"],
            defaultVaultPath: "/tmp/test.vaultkeep",
            now: fixedDate,
            loadVaultData: load,
            readPassword: pw
        )
        #expect(revealed.exitCode == 0)
        #expect(revealed.stdout.contains("gh-super-secret-password-991"))
        #expect(revealed.stdout.contains("REC-SECRET-4411"))
        #expect(revealed.stdout.contains(expectedTOTP))

        // Explicit --field password / username / url / notes / totp.
        let fieldPassword = VaultCLIEngine.run(
            arguments: ["get", "GitHub", "--field", "password"],
            defaultVaultPath: "/tmp/test.vaultkeep",
            now: fixedDate,
            loadVaultData: load,
            readPassword: pw
        )
        #expect(fieldPassword.exitCode == 0)
        #expect(fieldPassword.stdout == "gh-super-secret-password-991")

        let fieldTOTP = VaultCLIEngine.run(
            arguments: ["get", "GitHub", "--field=totp"],
            defaultVaultPath: "/tmp/test.vaultkeep",
            now: fixedDate,
            loadVaultData: load,
            readPassword: pw
        )
        #expect(fieldTOTP.exitCode == 0)
        #expect(fieldTOTP.stdout == expectedTOTP)

        let fieldUser = VaultCLIEngine.run(
            arguments: ["get", creds["github"]!.id.uuidString, "--field", "username"],
            defaultVaultPath: "/tmp/test.vaultkeep",
            now: fixedDate,
            loadVaultData: load,
            readPassword: pw
        )
        #expect(fieldUser.exitCode == 0)
        #expect(fieldUser.stdout == "alice")

        let fieldURL = VaultCLIEngine.run(
            arguments: ["get", "GitHub", "--field", "url"],
            defaultVaultPath: "/tmp/test.vaultkeep",
            now: fixedDate,
            loadVaultData: load,
            readPassword: pw
        )
        #expect(fieldURL.exitCode == 0)
        #expect(fieldURL.stdout == "https://github.com/login")

        let fieldNotes = VaultCLIEngine.run(
            arguments: ["get", "GitHub", "--field", "notes"],
            defaultVaultPath: "/tmp/test.vaultkeep",
            now: fixedDate,
            loadVaultData: load,
            readPassword: pw
        )
        #expect(fieldNotes.exitCode == 0)
        #expect(fieldNotes.stdout == "Primary developer account")
    }

    @Test func ambiguousQueryExitsWithCode2OnGetAndTOTP() throws {
        let (data, creds) = try makeSampleVaultData()
        let load: VaultCLIEngine.VaultDataLoader = { _ in data }
        let pw: VaultCLIEngine.PasswordProvider = { _ in "master-pass-123" }

        let getAmbiguous = VaultCLIEngine.run(
            arguments: ["get", "Acme"],
            defaultVaultPath: "/tmp/test.vaultkeep",
            loadVaultData: load,
            readPassword: pw
        )
        #expect(getAmbiguous.exitCode == 2)
        #expect(getAmbiguous.stdout.isEmpty)
        #expect(getAmbiguous.stderr.contains("Ambiguous"))
        #expect(getAmbiguous.stderr.contains(creds["acmeDev"]!.id.uuidString))
        #expect(getAmbiguous.stderr.contains(creds["acmeProd"]!.id.uuidString))

        let totpAmbiguous = VaultCLIEngine.run(
            arguments: ["totp", "Acme"],
            defaultVaultPath: "/tmp/test.vaultkeep",
            loadVaultData: load,
            readPassword: pw
        )
        #expect(totpAmbiguous.exitCode == 2)
        #expect(totpAmbiguous.stdout.isEmpty)

        // Disambiguating by exact UUID succeeds.
        let fixedDate = Date(timeIntervalSince1970: 59)
        let exactTOTP = VaultCLIEngine.run(
            arguments: ["totp", creds["acmeDev"]!.id.uuidString],
            defaultVaultPath: "/tmp/test.vaultkeep",
            now: fixedDate,
            loadVaultData: load,
            readPassword: pw
        )
        #expect(exactTOTP.exitCode == 0)
        // RFC 6238 SHA-1 test vector for GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ at t=59 (counter=1).
        #expect(exactTOTP.stdout == "287082")
    }

    @Test func statusReportsLiveCountsAndRejectsWrongPassword() throws {
        let (data, _) = try makeSampleVaultData()
        let load: VaultCLIEngine.VaultDataLoader = { _ in data }

        let ok = VaultCLIEngine.run(
            arguments: ["--json", "status"],
            defaultVaultPath: "/tmp/test.vaultkeep",
            loadVaultData: load,
            readPassword: { _ in "master-pass-123" }
        )
        #expect(ok.exitCode == 0)
        let parsed = try JSONSerialization.jsonObject(with: Data(ok.stdout.utf8)) as? [String: Any]
        #expect(parsed?["credentialCount"] as? Int == 3) // excludes deleted record
        #expect(parsed?["totpCount"] as? Int == 3)
        #expect(parsed?["favoriteCount"] as? Int == 1)

        let wrong = VaultCLIEngine.run(
            arguments: ["status"],
            defaultVaultPath: "/tmp/test.vaultkeep",
            loadVaultData: load,
            readPassword: { _ in "wrong-password" }
        )
        #expect(wrong.exitCode == 1)
        #expect(wrong.stderr.contains("Wrong master password"))
    }

    @Test func generateProducesPasswordsAndPassphrasesWithoutPromptingForVault() {
        var prompted = false
        let pw: VaultCLIEngine.PasswordProvider = { _ in
            prompted = true
            return "unused"
        }

        let pwdRes = VaultCLIEngine.run(
            arguments: ["generate", "--length", "28"],
            defaultVaultPath: "/nonexistent",
            readPassword: pw
        )
        #expect(pwdRes.exitCode == 0)
        #expect(pwdRes.stdout.count == 28)
        #expect(!prompted)

        let phraseRes = VaultCLIEngine.run(
            arguments: ["generate", "--passphrase", "--words", "5", "--separator", "_"],
            defaultVaultPath: "/nonexistent",
            readPassword: pw
        )
        #expect(phraseRes.exitCode == 0)
        #expect(phraseRes.stdout.split(separator: "_").count == 5)
        #expect(!prompted)

        let conflict = VaultCLIEngine.run(
            arguments: ["generate", "--passphrase", "--length", "20"],
            defaultVaultPath: "/nonexistent",
            readPassword: pw
        )
        #expect(conflict.exitCode == 1)
        #expect(!prompted)
    }
}

@Suite struct LocalSecretScannerTests {
    @Test func detectsUnencryptedVsEncryptedOpenSSHAndLegacyPEMKeys() throws {
        let dir = try makeTempDir("vk-scan-ssh")
        defer { try? FileManager.default.removeItem(at: dir) }

        let unencryptedOpenSSH = makeOpenSSHPrivateKey(cipherName: "none", kdfName: "none")
        let encryptedOpenSSHCTR = makeOpenSSHPrivateKey(cipherName: "aes256-ctr", kdfName: "bcrypt")
        let encryptedOpenSSHChacha = makeOpenSSHPrivateKey(cipherName: "chacha20-poly1305@openssh.com", kdfName: "bcrypt")

        let unencryptedRSA = """
        -----BEGIN RSA PRIVATE KEY-----
        MIIEowIBAAKCAQEA0SYNTHETICUNENCRYPTEDRSABODY1234567890
        -----END RSA PRIVATE KEY-----
        """

        let encryptedRSA = """
        -----BEGIN RSA PRIVATE KEY-----
        Proc-Type: 4,ENCRYPTED
        DEK-Info: AES-128-CBC,0123456789ABCDEF0123456789ABCDEF

        SYNTHETICENCRYPTEDRSABODY1234567890
        -----END RSA PRIVATE KEY-----
        """

        let unencryptedEC = """
        -----BEGIN EC PRIVATE KEY-----
        MHcCAQEEISYNTHETICUNENCRYPTEDECBODY1234567890
        -----END EC PRIVATE KEY-----
        """

        let unencryptedPKCS8 = """
        -----BEGIN PRIVATE KEY-----
        MC4CAQAwBQYDK2VwBCIEISYNTHETICUNENCRYPTEDPKCS8
        -----END PRIVATE KEY-----
        """

        let encryptedPKCS8 = """
        -----BEGIN ENCRYPTED PRIVATE KEY-----
        MIHjMFcGCSqGSIb3DQEFDTBKMCkGCSqGSIb3DQEFDDAcBAgSYNTHETICENCRYPTEDPKCS8
        -----END ENCRYPTED PRIVATE KEY-----
        """

        try unencryptedOpenSSH.write(to: dir.appending(path: "id_ed25519"), atomically: true, encoding: .utf8)
        try encryptedOpenSSHCTR.write(to: dir.appending(path: "id_ed25519_enc_ctr"), atomically: true, encoding: .utf8)
        try encryptedOpenSSHChacha.write(to: dir.appending(path: "id_ed25519_enc_chacha"), atomically: true, encoding: .utf8)
        try unencryptedRSA.write(to: dir.appending(path: "legacy_rsa.pem"), atomically: true, encoding: .utf8)
        try encryptedRSA.write(to: dir.appending(path: "legacy_rsa_encrypted.pem"), atomically: true, encoding: .utf8)
        try unencryptedEC.write(to: dir.appending(path: "legacy_ec.key"), atomically: true, encoding: .utf8)
        try unencryptedPKCS8.write(to: dir.appending(path: "pkcs8_plain.key"), atomically: true, encoding: .utf8)
        try encryptedPKCS8.write(to: dir.appending(path: "pkcs8_encrypted.key"), atomically: true, encoding: .utf8)

        let report = try LocalSecretScanner().scan(path: dir.path(percentEncoded: false))
        let flaggedFiles = Set(report.findings.map { URL(fileURLWithPath: $0.path).lastPathComponent })

        #expect(flaggedFiles == ["id_ed25519", "legacy_rsa.pem", "legacy_ec.key", "pkcs8_plain.key"])
        #expect(report.findings.allSatisfy { $0.kind == .unencryptedSSHKey })

        // Verify zero private key bytes leak into JSON or Finding metadata.
        let encoded = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        #expect(!encoded.contains("SYNTHETIC_PRIVATE_KEY_MATERIAL"))
        #expect(!encoded.contains("MIIEowIBAAKCAQEA0SYNTHETIC"))
        #expect(!encoded.contains("MHcCAQEEISYNTHETIC"))
        #expect(!encoded.contains("MC4CAQAwBQYDK2Vw"))
    }

    @Test func scansDotenvFilesWithoutLeakingAnySecretValues() throws {
        let dir = try makeTempDir("vk-scan-env")
        defer { try? FileManager.default.removeItem(at: dir) }

        let envContent = [
            "# Configuration",
            "PORT=8080",
            "NODE_ENV=production",
            "SSH_PUBLIC_KEY=ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA",
            "STRIPE_PUBLISHABLE_KEY=pk_live_not_secret",
            "EMPTY_API_KEY=",
            "PLACEHOLDER_TOKEN=changeme",
            "TEMPLATE_SECRET=<insert-secret-here>",
            "INTERPOLATED_KEY=${RUNTIME_KEY}",
            "AWS_SECRET_ACCESS_KEY=SUPER_SECRET_AWS_VAL_998877",
            "export DATABASE_URL=\"postgres://admin:DB_PASS_SECRET_5544@db.example.com:5432/app\"",
            "JWT_SECRET='JWT_SIGNING_SECRET_3322' # inline comment",
        ].joined(separator: "\r\n")

        try envContent.write(to: dir.appending(path: ".env.local"), atomically: true, encoding: .utf8)

        let cliResult = VaultCLIEngine.run(
            arguments: ["scan", dir.path(percentEncoded: false), "--json"],
            defaultVaultPath: "/unused",
            readPassword: { _ in Issue.record("scan must never prompt for a password"); return "" }
        )
        #expect(cliResult.exitCode == 0)

        let report = try JSONDecoder().decode(LocalSecretScanner.ScanReport.self, from: Data(cliResult.stdout.utf8))
        #expect(report.findings.count == 3)
        #expect(report.findings.map(\.keyName) == ["AWS_SECRET_ACCESS_KEY", "DATABASE_URL", "JWT_SECRET"])
        #expect(report.findings.map(\.line) == [10, 11, 12])
        #expect(report.findings.allSatisfy { $0.kind == .dotenvSecret })

        // Prove ZERO secret values appear anywhere in JSON or text output.
        for leaked in ["SUPER_SECRET_AWS_VAL_998877", "DB_PASS_SECRET_5544", "JWT_SIGNING_SECRET_3322"] {
            #expect(!cliResult.stdout.contains(leaked))
        }

        let textResult = VaultCLIEngine.run(
            arguments: ["scan", dir.path(percentEncoded: false)],
            defaultVaultPath: "/unused",
            readPassword: { _ in return "" }
        )
        #expect(textResult.exitCode == 0)
        for leaked in ["SUPER_SECRET_AWS_VAL_998877", "DB_PASS_SECRET_5544", "JWT_SIGNING_SECRET_3322"] {
            #expect(!textResult.stdout.contains(leaked))
        }
    }

    @Test func skipsSymlinkedDirectoriesFilesAndIgnoredDirectories() throws {
        let root = try makeTempDir("vk-scan-root")
        let outside = try makeTempDir("vk-scan-outside")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }

        let outsideEnv = outside.appending(path: ".env")
        try "API_KEY=OUTSIDE_SECRET_DO_NOT_SCAN\n".write(to: outsideEnv, atomically: true, encoding: .utf8)

        // Symlinked directory pointing outside.
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "linked-dir"),
            withDestinationURL: outside
        )
        // Symlinked file pointing to outside .env.
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: ".env.linked"),
            withDestinationURL: outsideEnv
        )
        // Symlink loop pointing back to root.
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "loop"),
            withDestinationURL: root
        )

        // Ignored directories containing secrets that must be skipped.
        for ignored in [".git", "node_modules", ".build", "DerivedData"] {
            let sub = root.appending(path: ignored, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            try "API_KEY=IGNORED_DIR_SECRET\n".write(to: sub.appending(path: ".env"), atomically: true, encoding: .utf8)
        }

        // One legitimate file inside root.
        try "APP_TOKEN=LEGIT_LOCAL_TOKEN_111\n".write(to: root.appending(path: ".env"), atomically: true, encoding: .utf8)

        let report = try LocalSecretScanner().scan(path: root.path(percentEncoded: false))
        #expect(report.skippedSymlinks == 3)
        #expect(report.findings.count == 1)
        #expect(report.findings[0].keyName == "APP_TOKEN")
        #expect(URL(fileURLWithPath: report.findings[0].path).lastPathComponent == ".env")

        // Direct symlink root must not be followed either.
        let directSymlinkReport = try LocalSecretScanner().scan(
            path: root.appending(path: "linked-dir").path(percentEncoded: false)
        )
        #expect(directSymlinkReport.skippedSymlinks == 1)
        #expect(directSymlinkReport.findings.isEmpty)
    }

    @Test func enforcesMaxDepthMaxFilesAndMaxFileSizeBounds() throws {
        let root = try makeTempDir("vk-scan-bounds")
        defer { try? FileManager.default.removeItem(at: root) }

        // Depth test: root (0) -> d1 (1) -> d2 (2) -> d3 (3).
        let d1 = root.appending(path: "d1", directoryHint: .isDirectory)
        let d2 = d1.appending(path: "d2", directoryHint: .isDirectory)
        let d3 = d2.appending(path: "d3", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: d3, withIntermediateDirectories: true)
        try "DEPTH_1_API_KEY=val1\n".write(to: d1.appending(path: ".env"), atomically: true, encoding: .utf8)
        try "DEPTH_3_API_KEY=val3\n".write(to: d3.appending(path: ".env"), atomically: true, encoding: .utf8)

        let depthReport = try LocalSecretScanner(options: .init(maxDepth: 1)).scan(path: root.path(percentEncoded: false))
        #expect(depthReport.truncatedByDepth)
        #expect(depthReport.findings.map(\.keyName) == ["DEPTH_1_API_KEY"])

        // File size bound test.
        let bigDir = try makeTempDir("vk-scan-size")
        defer { try? FileManager.default.removeItem(at: bigDir) }
        let bigPayload = "BIG_API_KEY=" + String(repeating: "A", count: 4096) + "\n"
        try bigPayload.write(to: bigDir.appending(path: ".env"), atomically: true, encoding: .utf8)
        try "SMALL_API_KEY=small_real_val\n".write(to: bigDir.appending(path: ".env.small"), atomically: true, encoding: .utf8)

        let sizeReport = try LocalSecretScanner(options: .init(maxFileSizeBytes: 512)).scan(path: bigDir.path(percentEncoded: false))
        #expect(sizeReport.skippedOversizedFiles == 1)
        #expect(sizeReport.findings.map(\.keyName) == ["SMALL_API_KEY"])

        // Max files scanned bound test.
        let manyDir = try makeTempDir("vk-scan-count")
        defer { try? FileManager.default.removeItem(at: manyDir) }
        for idx in 0..<10 {
            try "SERVICE_\(idx)_API_KEY=secret_value_\(idx)\n".write(
                to: manyDir.appending(path: ".env.\(idx)"),
                atomically: true,
                encoding: .utf8
            )
        }
        let countReport = try LocalSecretScanner(options: .init(maxFilesScanned: 3)).scan(path: manyDir.path(percentEncoded: false))
        #expect(countReport.filesScanned == 3)
        #expect(countReport.truncatedByFileLimit)
        #expect(countReport.findings.count == 3)
    }
}
