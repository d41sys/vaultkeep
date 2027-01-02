import Foundation
import Testing
@testable import VaultCore

/// Writes transfer codes as Google Authenticator does.
enum TransferCode {
    struct Account {
        var key: String, name = "", issuer = "", algorithm = 1, digits = 1, type = 2
    }

    static func text(_ accounts: [Account], count: Int = 1, index: Int = 0, batch: Int = 7) -> String {
        var payload = Data()
        for account in accounts {
            var bytes = field(1, Base32.decode(account.key) ?? Data()) + field(2, Data(account.name.utf8)) + field(3, Data(account.issuer.utf8))
            bytes += number(4, account.algorithm) + number(5, account.digits) + number(6, account.type)
            payload += field(1, bytes)
        }
        payload += number(2, 1) + number(3, count) + number(4, index) + number(5, batch)
        return link(payload)
    }

    static func link(_ payload: Data) -> String {
        "otpauth-migration://offline?data=" + payload.base64EncodedString().addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
    }

    static func field(_ number: Int, _ bytes: Data) -> Data { varint(number << 3 | 2) + varint(bytes.count) + bytes }
    static func number(_ number: Int, _ value: Int) -> Data { varint(number << 3) + varint(value) }

    private static func varint(_ value: Int) -> Data {
        var value = UInt64(bitPattern: Int64(value)), bytes = Data()
        while value >= 0x80 { bytes.append(UInt8(value & 0x7F) | 0x80); value >>= 7 }
        return bytes + [UInt8(value)]
    }
}

@Suite struct CodeTransferTests {
    private let five: [(TransferCode.Account, String)] = [
        (.init(key: "JBSWY3DPEHPK3PXP", name: "GitHub:ada", issuer: "GitHub"), "otpauth://totp/GitHub:ada?secret=JBSWY3DPEHPK3PXP&issuer=GitHub"),
        (.init(key: "GEZDGNBVGY3TQOJQ", name: "ada@example.com", issuer: "Mail & Co"),
         "otpauth://totp/Mail%20%26%20Co:ada@example.com?secret=GEZDGNBVGY3TQOJQ&issuer=Mail%20%26%20Co"),
        (.init(key: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ", name: "ngân hàng", algorithm: 2, digits: 2),
         "otpauth://totp/x?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&algorithm=SHA256&digits=8"),
        (.init(key: "MFRGGZDFMZTWQ2LK", name: "a", issuer: "Old", algorithm: 0, digits: 0), "otpauth://totp/a?secret=MFRGGZDFMZTWQ2LK"),
        (.init(key: "MFRGGZDFMZTWQ2LKNNWG23TPOBYXE43U", name: "b", issuer: "Strong", algorithm: 3),
         "otpauth://totp/b?secret=MFRGGZDFMZTWQ2LKNNWG23TPOBYXE43U&algorithm=SHA512"),
    ]

    @Test func fiveAccountsGiveTheCodesOfTheirSetupLinks() throws {
        let transfer = try CodeTransfer(TransferCode.text(five.map(\.0)))
        #expect(transfer.accounts.count == 5)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for (account, link) in zip(transfer.accounts, five.map(\.1)) {
            let code = try account.code.get()
            #expect(code.isSameCode(as: link))
            #expect(try #require(TOTP(code.link)).code(at: now) == (try #require(TOTP(link))).code(at: now))
        }
        #expect(transfer.accounts.map(\.issuer) == ["GitHub", "Mail & Co", nil, "Old", "Strong"])
        #expect(transfer.accounts.map(\.name) == ["ada", "ada@example.com", "ngân hàng", "a", "b"])
    }

    /// Not made by the writer above: the example that other readers of these codes are tested with.
    @Test func aCodeMadeElsewhereIsRead() throws {
        let account = try #require(try CodeTransfer(
            "otpauth-migration://offline?data=CjEKCkhlbGxvId6tvu8SGEV4YW1wbGU6YWxpY2VAZ29vZ2xlLmNvbRoHRXhhbXBsZTAC").accounts.first)
        #expect(account.issuer == "Example" && account.name == "alice@google.com")
        #expect(try account.code.get().isSameCode(as: "JBSWY3DPEHPK3PXP"))
    }

    @Test func whatCannotBeMadeIsNamedAndTheRestIsKept() throws {
        let transfer = try CodeTransfer(TransferCode.text([
            .init(key: "JBSWY3DPEHPK3PXP", name: "counts", type: 1), .init(key: "JBSWY3DPEHPK3PXP", name: "md5", algorithm: 4),
            .init(key: "", name: "empty"), .init(key: "GEZDGNBVGY3TQOJQ", name: "fine"),
        ]))
        #expect(transfer.accounts.map(\.name) == ["counts", "md5", "empty", "fine"])
        let refusals = transfer.accounts.map { account -> CodeSetup.Refusal? in
            if case .failure(let refusal) = account.code { refusal } else { nil }
        }
        #expect(refusals == [.counterBased, .unsupported, .unreadable, nil])
    }

    @Test func aSetSaysWhichPartsAreMissing() throws {
        let parts = try five.prefix(3).enumerated().map { try CodeTransfer(TransferCode.text([$1.0], count: 3, index: $0)) }
        var set = CodeTransferSet()
        #expect([parts[2], parts[0], parts[2]].map { set.add($0) } == [true, true, false])
        #expect(set.read == 2 && set.total == 3 && set.accounts.map(\.issuer) == [nil, "GitHub"])
        set.add(parts[1])
        #expect(set.read == 3 && set.total == 3 && set.accounts.count == 3)
        // Exported again later: the same accounts are listed once.
        set.add(try CodeTransfer(TransferCode.text(five.map(\.0), batch: 8)))
        #expect(set.read == 4 && set.total == 4 && set.accounts.count == 5)
    }

    @Test(arguments: ["", "https://example.com", "otpauth://totp/a?secret=JBSWY3DPEHPK3PXP"])
    func anotherTextIsNoTransferCode(text: String) {
        #expect(throws: CodeTransfer.Problem.notATransfer) { try CodeTransfer(text) }
    }

    @Test func brokenCodesAreRefusedWhole() {
        let whole = TransferCode.field(1, TransferCode.field(1, Data("0123456789".utf8)) + TransferCode.number(6, 2))
        let end = TransferCode.number(2, 1) + TransferCode.number(3, 1)
        #expect(throws: Never.self) { try CodeTransfer(TransferCode.link(whole + end)) }
        var broken = ["otpauth-migration://offline", "otpauth-migration://offline?data=", "otpauth-migration://offline?data=%%%",
                      "otpauth-migration://offline?data=" + String(repeating: "A", count: 20_000)]
        // Cut inside the account, no account at all, a place beyond the end, and a length that no memory holds.
        broken += (1..<whole.count).map { TransferCode.link(whole.prefix($0)) }
        broken += [TransferCode.link(end), TransferCode.link(whole + TransferCode.number(3, 2) + TransferCode.number(4, 2)),
                   TransferCode.link(whole + TransferCode.number(3, 0)), TransferCode.link(whole + TransferCode.number(3, -1)),
                   TransferCode.link(Data([0x0A, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F])),
                   TransferCode.link(Data(repeating: 0xFF, count: 40)), TransferCode.link(whole + Data([0x0B]))]
        for text in broken {
            #expect(throws: CodeTransfer.Problem.damaged, "\(text.prefix(80))") { try CodeTransfer(text) }
        }
    }

    @Test func theBestLoginIsOfTheServiceAndTheAccount() throws {
        func login(_ title: String, _ username: String) -> Credential {
            Credential(id: UUID(), draft: CredentialDraft(title: title, username: username), stamp: Stamp(millis: 1, counter: 0, node: UUID()))
        }
        let code = try CodeSetup("otpauth://totp/GitHub:ada?secret=JBSWY3DPEHPK3PXP&issuer=GitHub")
        let ada = login("GitHub", "Ada"), other = login("GitHub", "bob"), bare = login("github.com", ""), elsewhere = login("Slack", "ada")
        #expect(code.bestLogin(in: [other, elsewhere, ada])?.id == ada.id)
        #expect(code.bestLogin(in: [bare, elsewhere])?.id == bare.id)
        func setup(of issuer: String) throws -> CodeSetup { try CodeSetup("otpauth://totp/x:ada?secret=JBSWY3DPEHPK3PXP&issuer=\(issuer)") }
        for (issuer, title) in [("Dropbox", "Box"), ("Meta", "Metabase"), ("Uber", "Kubernetes"), ("Box", "Dropbox")] {
            #expect(try setup(of: issuer).bestLogin(in: [login(title, "ada")]) == nil, "\(issuer)")
        }
        let dropbox = login("Dropbox", "ada")
        #expect(try setup(of: "Dropbox").bestLogin(in: [login("Box", "ada"), dropbox])?.id == dropbox.id)
        #expect(try setup(of: "Dropbox%20Business").bestLogin(in: [dropbox])?.id == dropbox.id)
        // Of someone else, of another service, or not clear which.
        for logins in [[other], [elsewhere], [ada, login("GitHub", "ada")], [bare, login("GitHub", "")], []] {
            #expect(code.bestLogin(in: logins) == nil)
        }
    }
}
