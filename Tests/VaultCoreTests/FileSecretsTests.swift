import Foundation
import Testing
@testable import VaultCore

@Suite struct FileSecretsTests {
    private func patterns(_ passwords: String...) -> PasswordPatterns {
        PasswordPatterns(passwords.map {
            Credential(id: UUID(), draft: CredentialDraft(title: "A", password: $0), stamp: Stamp(millis: 1, counter: 0, node: UUID()))
        })
    }

    private func look(_ text: String, _ name: String = "a.txt", _ passwords: PasswordPatterns? = nil) -> FileSecrets? {
        FileSecrets(of: Data(text.utf8), name: name, passwords: passwords ?? patterns())
    }

    @Test func passwordsOfTheVaultAreCountedOnceEach() {
        let known = patterns("blue-Kettle-7", "blue-Kettle-9", "mật khẩu dài", "short1", "password1", "exactly8")
        #expect(known.count(in: Data("blue-Kettle-7".utf8)) == 1)
        #expect(known.count(in: Data("x: blue-Kettle-7\ny: blue-Kettle-7, \"blue-Kettle-9\"\nmật khẩu dài".utf8)) == 3)
        #expect(known.count(in: Data("exactly8".utf8)) == 1)
        // Too short, too common, cut off, in another case, or only a part of a longer word.
        for text in ["short1", "password1", "blue-Kettle-", "Blue-Kettle-7", "blue-Kettle-77", "notexactly8", "exactly8s", "exactly8é", ""] {
            #expect(known.count(in: Data(text.utf8)) == 0, "\(text)")
        }
    }

    @Test func exportsAreRecognisedByWhatIsInThem() {
        #expect(look("name,url,username,password,note\nA,https://a.example,ada,pw1,\nB,https://b.example,ada,,\n", "x.txt")?.export
                == .table(app: "Chrome", rows: 1))
        #expect(look("Title;Login Name;Passwort\nA;ada;pw1\nB;bob;pw2\n", "old.csv")?.export == nil)
        #expect(look("Account,Login Name,Password\nA,ada,pw1\nB,bob,pw2\n", "old.csv")?.export == .table(app: nil, rows: 2))
        #expect(look(#"{"encrypted": false, "items": [{"name": "A", "type": 1}]}"#, "b.json")?.export == .bitwarden)
        #expect(look("<?xml version=\"1.0\"?>\n<KeePassFile><Meta/></KeePassFile>", "k.xml")?.export == .keePass)
        #expect(FileSecrets(of: Data([0x50, 0x4B, 0x03, 0x04]), name: "e.1pux", passwords: patterns())?.export == .onePassword)
        #expect(look(#"{"version": "1", "vaults": {"s": {"name": "A", "items": [{"data": {"type": "note"}}]}}}"#, "p.json")?.export == .protonPass)
        func archive(_ name: String) -> Data { Zip.archive([.init(name, Data("{}".utf8))]).prefix(64) }
        #expect(FileSecrets(of: archive("Proton Pass/data.json"), name: "e.zip", passwords: patterns())?.export == .protonPass)
        #expect(FileSecrets(of: archive("Proton Pass/data.pgp"), name: "e.zip", passwords: patterns()) == nil)
        for name in ["credentials.csv", "Dashlane CSV/personalInfo.csv"] {
            #expect(FileSecrets(of: archive(name), name: "e.zip", passwords: patterns())?.export == .dashlane, "\(name)")
        }
        #expect(FileSecrets(of: archive("ids.csv"), name: "e.zip", passwords: patterns()) == nil)
        #expect(look("username,username2,title,password\nbob,,Mail,pw\n", "c.csv")?.export == .dashlane)
        #expect(look("type,number,name,place_of_issue\npassport,1,Bob,Hue\n", "i.csv")?.export == .dashlane)
        #expect(look("title,note\nMilk,two\n", "shopping.csv") == nil)
        #expect(FileSecrets(of: archive("holiday.txt"), name: "e.zip", passwords: patterns()) == nil)
    }

    @Test(arguments: [
        ("date,amount,shop\n1,2,3\n", "bank.csv"), ("name,url,username,password,note\nA,https://a.example,ada,,\n", "empty.csv"),
        (#"{"encrypted": true, "items": [{"name": "A"}]}"#, "b.json"), (#"{"encrypted": false, "items": []}"#, "b.json"),
        ("Your password, as you know, must be long.\n", "letter.txt"), ("", "a.txt"), ("TOKEN=abcdefghij", "notes.txt"),
    ])
    func otherFilesAreNot(text: String, name: String) {
        #expect(look(text, name) == nil)
    }

    @Test func secretSettingsAreCounted() {
        let text = """
            # SECRET=commented-out
            export API_TOKEN="ghp_16charsOrMore"
            DB_PASSWORD='kettle-blue'
            STRIPE_SECRET=$FROM_ELSEWHERE
            APP_SECRET=
            AWS_ACCESS_KEY_ID=<your key>
            PORT=8080
            SECRET=changeme-please
            """
        for name in [".env", ".env.local", "prod.env"] { #expect(look(text, name) == FileSecrets(settings: 2), "\(name)") }
    }

    @Test func otherEncodingsAndOtherKindsOfFiles() {
        let known = patterns("blue-Kettle-7"), text = "x blue-Kettle-7"
        for (mark, encoding) in [([0xFF, 0xFE], String.Encoding.utf16LittleEndian), ([0xFE, 0xFF], .utf16BigEndian)] as [([UInt8], String.Encoding)] {
            #expect(FileSecrets(of: Data(mark) + text.data(using: encoding)!, name: "a.txt", passwords: known)?.vaultPasswords == 1)
        }
        #expect(FileSecrets(of: Data([0]) + Data(text.utf8), name: "a.bin", passwords: known) == nil)
        #expect(FileSecrets.bytesToRead(name: "a.txt", size: FileSecrets.byteLimit + 1) == nil)
        #expect(FileSecrets.bytesToRead(name: "A.1PUX", size: FileSecrets.byteLimit + 1) == 4)
    }
}
