import Foundation
import Testing
@testable import VaultCore

@Suite struct CSVCodecTests {

    private static let fastKDF = KDFParams(memoryKiB: 1024, iterations: 1, parallelism: 1,
                                           salt: Data(repeating: 7, count: 16))

    // MARK: - RFC 4180 Parsing

    @Test func parsesRFC4180QuotesCommasNewlinesAndCRLF() throws {
        let csv = [
            "title,url,username,password,totp,notes,tags",
            "\"Acme, Inc.\",https://acme.example.com,alice,\"p\"\"ass,word\",JBSWY3DPEHPK3PXP,\"Line 1\r\nLine \"\"2\"\"\nLine 3\",\"work, finance\"",
            "Bare Row,https://bare.example.com,bob,plainpass,,,personal",
        ].joined(separator: "\r\n")

        let result = try CSVCodec.parse(Data(csv.utf8))
        #expect(result.skippedEmptyRows == 0)
        #expect(result.recognizedColumns == ["title", "url", "username", "password", "totp", "notes", "tags"])
        #expect(result.drafts.count == 2)

        let first = result.drafts[0]
        #expect(first.title == "Acme, Inc.")
        #expect(first.urls == ["https://acme.example.com"])
        #expect(first.username == "alice")
        #expect(first.password == "p\"ass,word")
        #expect(first.totpSecret == "JBSWY3DPEHPK3PXP")
        #expect(first.notes == "Line 1\r\nLine \"2\"\nLine 3")
        #expect(first.tags == ["work", "finance"])

        let second = result.drafts[1]
        #expect(second.title == "Bare Row")
        #expect(second.urls == ["https://bare.example.com"])
        #expect(second.username == "bob")
        #expect(second.password == "plainpass")
        #expect(second.totpSecret.isEmpty)
        #expect(second.notes.isEmpty)
        #expect(second.tags == ["personal"])
    }

    @Test func stripsUTF8BOMBeforeHeaderMapping() throws {
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data("title,username,password\nExample,user@example.com,secret123\n".utf8))

        let result = try CSVCodec.parse(data)
        #expect(result.recognizedColumns == ["title", "username", "password"])
        #expect(result.drafts.count == 1)
        #expect(result.drafts[0].title == "Example")
        #expect(result.drafts[0].username == "user@example.com")
        #expect(result.drafts[0].password == "secret123")
    }

    @Test func handlesTrailingCommaEmptyFieldAndSkipsBlankRows() throws {
        let csv = """
        title,url,username,password,notes

        Alpha,https://alpha.example.com,alice,pass1,
        ,,,,
        Beta,https://beta.example.com,bob,pass2,memo
        """
        let result = try CSVCodec.parse(Data(csv.utf8))
        #expect(result.drafts.count == 2)
        #expect(result.skippedEmptyRows == 2)
        #expect(result.drafts[0].title == "Alpha")
        #expect(result.drafts[0].notes.isEmpty)
        #expect(result.drafts[1].title == "Beta")
        #expect(result.drafts[1].notes == "memo")
    }

    // MARK: - Error & DoS Guardrails

    @Test func rejectsUnclosedQuoteWithAccurateRowNumber() {
        let csv = "title,username,password\nGood,alice,pw1\n\"Broken,bob,pw2\nstill inside quote"
        #expect(throws: CSVError.unclosedQuote(row: 3)) {
            _ = try CSVCodec.parse(Data(csv.utf8))
        }
    }

    @Test func rejectsInvalidUTF8() {
        let invalid = Data([0xFF, 0xFE, 0x80, 0x81])
        #expect(throws: CSVError.invalidUTF8) {
            _ = try CSVCodec.parse(invalid)
        }
    }

    @Test func rejectsEmptyAndBOMOnlyInput() {
        #expect(throws: CSVError.emptyInput) {
            _ = try CSVCodec.parse(Data())
        }
        #expect(throws: CSVError.emptyInput) {
            _ = try CSVCodec.parse(Data([0xEF, 0xBB, 0xBF]))
        }
        #expect(throws: CSVError.emptyInput) {
            _ = try CSVCodec.parse(Data("\r\n\n   \r\n".utf8))
        }
    }

    @Test func rejectsMissingRecognizedColumns() {
        let csv = "foo,bar,baz\n1,2,3\n"
        #expect(throws: CSVError.missingRecognizedColumns) {
            _ = try CSVCodec.parse(Data(csv.utf8))
        }
    }

    @Test func enforcesMaxImportBytesBeforeUTF8Decoding() {
        // Fill with invalid UTF-8 bytes so this proves the byte-size limit runs BEFORE UTF-8 decoding.
        let oversized = Data(repeating: 0xFF, count: CSVCodec.maxImportBytes + 1)
        #expect(throws: CSVError.fileTooLarge) {
            _ = try CSVCodec.parse(oversized)
        }
    }

    @Test func enforcesMaxRowCountDuringScanning() {
        // 1 header row + maxRowCount data rows exceeds maxRowCount total rows.
        var payload = Data("title,username,password\n".utf8)
        payload.append(Data(repeating: UInt8(ascii: "\n"), count: CSVCodec.maxRowCount))
        #expect(throws: CSVError.tooManyRows) {
            _ = try CSVCodec.parse(payload)
        }
    }

    @Test func allCSVErrorsHaveReadableLocalizedDescriptions() {
        let errors: [CSVError] = [
            .fileTooLarge,
            .tooManyRows,
            .invalidUTF8,
            .emptyInput,
            .unclosedQuote(row: 4),
            .missingRecognizedColumns,
        ]
        for error in errors {
            let description = error.errorDescription ?? ""
            #expect(!description.isEmpty)
        }
        #expect(CSVError.unclosedQuote(row: 4).errorDescription?.contains("4") == true)
    }

    // MARK: - Generic Multi-Schema Column Mapping

    @Test func mapsGenericLoginSchemasCaseInsensitively() throws {
        let schemaA = """
        Name,Website,Email,Secret,2FA,Memo,Category
        Cloud Mail,https://mail.example.com,alice@example.com,pw-a,JBSWY3DPEHPK3PXP,Primary inbox,work;email
        """
        let resA = try CSVCodec.parse(Data(schemaA.utf8))
        #expect(resA.drafts.count == 1)
        #expect(resA.drafts[0].title == "Cloud Mail")
        #expect(resA.drafts[0].urls == ["https://mail.example.com"])
        #expect(resA.drafts[0].username == "alice@example.com")
        #expect(resA.drafts[0].password == "pw-a")
        #expect(resA.drafts[0].totpSecret == "JBSWY3DPEHPK3PXP")
        #expect(resA.drafts[0].notes == "Primary inbox")
        #expect(resA.drafts[0].tags == ["work", "email"])

        let schemaB = """
        SERVICE,Login_URI,Login_Username,Login_Password,Login_TOTP,Extra,Folder
        Code Host,"https://code.example.org;https://api.example.org",devuser,pw-b,otpauth://totp/Code:dev?secret=JBSWY3DPEHPK3PXP,SSH note,engineering
        """
        let resB = try CSVCodec.parse(Data(schemaB.utf8))
        #expect(resB.drafts.count == 1)
        #expect(resB.drafts[0].title == "Code Host")
        #expect(resB.drafts[0].urls == ["https://code.example.org", "https://api.example.org"])
        #expect(resB.drafts[0].username == "devuser")
        #expect(resB.drafts[0].password == "pw-b")
        #expect(resB.drafts[0].totpSecret == "otpauth://totp/Code:dev?secret=JBSWY3DPEHPK3PXP")
        #expect(resB.drafts[0].notes == "SSH note")
        #expect(resB.drafts[0].tags == ["engineering"])

        let schemaC = """
        Account,Host,Account Name,Pass,TOTP Secret,Comments,Group
        ,https://www.portal.example.net/login,ops,pw-c,ABCDEF234567,Ops portal,infra
        """
        let resC = try CSVCodec.parse(Data(schemaC.utf8))
        #expect(resC.drafts.count == 1)
        // Synthesizes title from URL host when title is empty.
        #expect(resC.drafts[0].title == "portal.example.net")
        #expect(resC.drafts[0].urls == ["https://www.portal.example.net/login"])
        #expect(resC.drafts[0].username == "ops")
        #expect(resC.drafts[0].password == "pw-c")
        #expect(resC.drafts[0].totpSecret == "ABCDEF234567")
        #expect(resC.drafts[0].notes == "Ops portal")
        #expect(resC.drafts[0].tags == ["infra"])
    }

    @Test func splitsMultipleURLsSeparatedByCRLFAndDeduplicatesTags() throws {
        let csv = "title,urls,username,password,tags,folder\n"
            + "Multi,\"https://one.example.com\r\nhttps://two.example.com;https://one.example.com\",u,p,\"dev,ops\",ops\n"
        let result = try CSVCodec.parse(Data(csv.utf8))
        #expect(result.drafts.count == 1)
        #expect(result.drafts[0].urls == ["https://one.example.com", "https://two.example.com"])
        #expect(result.drafts[0].tags == ["dev", "ops"])
    }

    // MARK: - Password Integrity (Zero Trimming, Zero Formula Prefixing)

    @Test func preservesPasswordWhitespaceAndFormulaCharactersVerbatim() throws {
        let vault = try UnlockedVault.create(password: "master-pass", kdf: Self.fastKDF)
        let trickyPasswords = [
            ("Spaces", "  leading and trailing  "),
            ("OnlySpaces", "   "),
            ("Equals", "=1+2*3"),
            ("Plus", "+cmd|' /C calc'!A0"),
            ("Minus", "-2+3"),
            ("AtSign", "@SUM(1+1)"),
            ("TabAndQuote", "\t\"=quoted,pass\"\t"),
        ]

        for (title, password) in trickyPasswords {
            vault.add(CredentialDraft(
                title: title,
                urls: ["https://\(title.lowercased()).example.com"],
                username: "@user-\(title.lowercased())",
                password: password,
                notes: "=note-\(title)"
            ))
        }

        let exported = CSVCodec.export(vault.credentials)
        let exportedText = try #require(String(data: exported, encoding: .utf8))

        // Verify raw exported CSV never injects leading single-quote or tab formula prefixes.
        #expect(exportedText.contains(",=1+2*3,"))
        #expect(exportedText.contains(",-2+3,"))
        #expect(exportedText.contains(",@SUM(1+1),"))
        #expect(!exportedText.contains("'=1+2*3"))
        #expect(!exportedText.contains("'+cmd"))
        #expect(!exportedText.contains("'-2+3"))
        #expect(!exportedText.contains("'@SUM"))

        let reimported = try CSVCodec.parse(exported)
        #expect(reimported.drafts.count == trickyPasswords.count)

        let byTitle = Dictionary(uniqueKeysWithValues: reimported.drafts.map { ($0.title, $0) })
        for (title, password) in trickyPasswords {
            let draft = try #require(byTitle[title])
            #expect(draft.password == password)
            #expect(draft.username == "@user-\(title.lowercased())")
            #expect(draft.notes == "=note-\(title)")
        }
    }

    // MARK: - Export Invariants & Round-Trip

    @Test func exportExcludesTombstonedRecordsAndSortsDeterministically() throws {
        let vault = try UnlockedVault.create(password: "master-pass", kdf: Self.fastKDF)
        let zeta = vault.add(CredentialDraft(title: "Zeta", username: "z", password: "pz"))
        let alpha1 = vault.add(CredentialDraft(title: "Alpha", username: "a1", password: "pa1"))
        let alpha2 = vault.add(CredentialDraft(title: "Alpha", username: "a2", password: "pa2"))
        let deleted = vault.add(CredentialDraft(title: "Secret Deleted", username: "gone", password: "super-secret-deleted"))
        try vault.delete(deleted.id)

        // Pass `changes(since: 0)` which includes tombstoned records to verify defensive filtering.
        let allIncludingTombstones = vault.changes(since: 0)
        #expect(allIncludingTombstones.contains(where: { $0.id == deleted.id && $0.deleted.value }))

        let exported = CSVCodec.export(allIncludingTombstones)
        let text = try #require(String(data: exported, encoding: .utf8))
        #expect(!text.contains("Secret Deleted"))
        #expect(!text.contains("super-secret-deleted"))

        let lines = text.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        #expect(lines.first == "title,url,username,password,totp,notes,tags")
        #expect(lines.count == 4)

        let parsed = try CSVCodec.parse(exported)
        let expectedAlphaOrder = [alpha1, alpha2]
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .map { $0.username.value }
        #expect(parsed.drafts.map(\.title) == ["Alpha", "Alpha", "Zeta"])
        #expect(Array(parsed.drafts.prefix(2)).map(\.username) == expectedAlphaOrder)
        #expect(parsed.drafts.last?.username == zeta.username.value)
    }

    @Test func fullRoundTripImportExportImportIsLossless() throws {
        let initialCSV = [
            "title,url,username,password,totp,notes,tags",
            "\"Bank, North\",\"https://bank.example.com;https://m.bank.example.com\",alice@example.com,\"  =Pa\"\"ss,1+2  \",JBSWY3DPEHPK3PXP,\"Line 1\nLine 2, \"\"quoted\"\"\",\"finance,primary\"",
            "Simple,https://simple.example.org,bob,-plain@pw,,,work",
        ].joined(separator: "\r\n") + "\r\n"

        let firstImport = try CSVCodec.parse(Data(initialCSV.utf8))
        #expect(firstImport.drafts.count == 2)

        let vault = try UnlockedVault.create(password: "master-pass", kdf: Self.fastKDF)
        for draft in firstImport.drafts {
            vault.add(draft)
        }

        let exported = CSVCodec.export(vault.credentials)
        let secondImport = try CSVCodec.parse(exported)

        #expect(secondImport.skippedEmptyRows == 0)
        #expect(secondImport.drafts == firstImport.drafts)
    }
}
