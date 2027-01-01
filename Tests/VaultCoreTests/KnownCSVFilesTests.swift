import Foundation
import Testing
@testable import VaultCore

private enum Files {
    static let code = "otpauth://totp/GitHub:linh?secret=JBSWY3DPEHPK3PXP&issuer=GitHub"
    static let apple = """
        Title,URL,Username,Password,Notes,OTPAuth
        github.com (linh),https://github.com/,linh,"made,up",Ghi chú,\(code)
        Router,,admin,made-up-2,,

        """
    static let firefox = #"""
        "url","username","password","httpRealm","formActionOrigin","guid","timeCreated","timeLastUsed","timePasswordChanged"
        "https://shop.example","linh","say ""hi"" twice",,"https://shop.example","{0f1e}","1700000000000","1700000000001","1700000000002"
        "https://router.example","admin","made-up","Router admin",,"{0f1f}","1700000000000","1700000000001","1700000000002"
        """#.replacing("\n", with: "\r\n")
    static let lastPass = #"""
        url,username,password,totp,extra,name,grouping,fav
        https://mail.example/login,linh,made-up,JBSWY3DPEHPK3PXP,"two
        lines",Mail,Work\Servers,1
        http://sn,,,,"correct horse, battery",Recovery words,Home,0
        http://sn,,,,only text,,,0
        http://sn,linh,made-up,,more than a note,Odd,,0
        http://sn,,,,,,Home,1
        http://group,,,,,,Empty\Folder,0
        http://,admin,a&amp;b,,,Router,(none),0

        """#
}

/// CSV files of other programs that are read without assigning columns. The files are invented, after the columns Apple
/// and Mozilla publish and another converter describes for LastPass; none is a real export.
@Suite struct KnownCSVFilesTests {
    private func vault() throws -> UnlockedVault {
        try UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: randomBytes(16)))
    }

    private func preview(_ csv: String, _ vault: UnlockedVault) throws -> ImportPreview {
        try LoginImport(Data(csv.utf8)).preview(against: vault.items)
    }

    private func leftOut(_ preview: ImportPreview) -> [String] {
        preview.notImported(choices: [:]).compactMap { if case .column(let name) = $0.what { name } else { nil } }
    }

    @Test func applePasswords() throws {
        let preview = try preview(Files.apple, vault())
        #expect(preview.sourceName == "Apple Passwords")
        #expect(preview.added.map(\.draft) == [
            CredentialDraft(title: "github.com (linh)", urls: ["https://github.com/"], username: "linh", password: "made,up",
                            notes: "Ghi chú", totpSecret: Files.code),
            CredentialDraft(title: "Router", username: "admin", password: "made-up-2"),
        ])
        #expect(TOTP(preview.added[0].draft.totpSecret)?.code() != nil)
        #expect(leftOut(preview).isEmpty)
    }

    @Test func firefox() throws {
        let preview = try preview(Files.firefox, vault())
        #expect(preview.sourceName == "Firefox")
        #expect(preview.added.map(\.draft) == [
            CredentialDraft(title: "shop.example", urls: ["https://shop.example"], username: "linh", password: "say \"hi\" twice"),
            CredentialDraft(title: "router.example", urls: ["https://router.example"], username: "admin", password: "made-up",
                            customFields: [.init(name: "httpRealm", value: "Router admin", isSecret: true)]),
        ])
        #expect(leftOut(preview) == ["formActionOrigin", "guid", "timeCreated", "timeLastUsed", "timePasswordChanged"])
        #expect(preview.keptColumns == ["httpRealm"])
    }

    @Test func lastPass() throws {
        let preview = try preview(Files.lastPass, vault())
        #expect(preview.sourceName == "LastPass")
        #expect(preview.added.map(\.draft) == [
            CredentialDraft(title: "Mail", urls: ["https://mail.example/login"], username: "linh", password: "made-up",
                            notes: "two\nlines", totpSecret: "JBSWY3DPEHPK3PXP", tags: ["Work/Servers"], favorite: true),
            CredentialDraft(title: "Recovery words", notes: "correct horse, battery", tags: ["Home"], kind: .note),
            CredentialDraft(title: "Secure Note", notes: "only text", kind: .note),
            // Nothing of it is lost, and the made-up website is not one.
            CredentialDraft(title: "Odd", username: "linh", password: "made-up", notes: "more than a note"),
            CredentialDraft(title: "Router", username: "admin", password: "a&amp;b"),
        ])
        // The rows a person has to look at, and those with nothing in them.
        #expect(preview.notImported(choices: [:]) == [Omission(8, .htmlEscape), Omission(6, .empty), Omission(7, .folder("Empty/Folder", trashed: false))])
    }

    /// Older versions of both programs wrote fewer columns.
    @Test(arguments: [
        ("Title,URL,Username,Password,OTPAuth\na,https://a.example,u,p,\n", "Apple Passwords"),
        ("url,username,password,extra,name,grouping,fav\nhttps://a.example,u,p,,a,,0\n", "LastPass"),
    ])
    func aFileWithFewerColumns(csv: String, source: String) throws {
        #expect(try preview(csv, vault()).sourceName == source)
    }

    /// The names of one program with one missing or one more may be another's, which means something else by them.
    @Test(arguments: [
        "url,username,password,httpRealm,formActionOrigin,guid,timeCreated,timeLastUsed\na,b,c,d,e,f,g,h\n",
        "url,username,password\nhttps://a.example,u,p\n",
        "Title,URL,Username,Password,Notes,OTPAuth,Folder\na,,b,c,,,x\n",
    ])
    func otherColumnsAreAssignedByHand(csv: String) {
        #expect(throws: ImportError.unknownColumns) { try preview(csv, vault()) }
    }

    @Test(arguments: [Files.apple, Files.firefox, Files.lastPass])
    func importingTheSameFileAgainAddsNothing(csv: String) throws {
        let vault = try vault()
        let first = try preview(csv, vault)
        try vault.apply(first.batch(choices: [:]))
        #expect(vault.items.count == first.added.count)
        let second = try preview(csv, vault)
        #expect(second.added.isEmpty && second.completions.isEmpty && second.conflicts.isEmpty)
        #expect(second.alreadySaved.count == first.added.count)
    }
}
