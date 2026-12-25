import Foundation
import LocalTransport
import VaultCore
import VaultPlatform

// Makes the vault of a trial run, with invented logins: TrialVault <number of logins>
// `scripts/trial.sh` runs it. The same number always gives the same logins.

let masterPassword = "trial"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(2)
}

guard CommandLine.arguments.count == 2, let count = Int(CommandLine.arguments[1]), count > 0 else {
    fail("usage: TrialVault <number of logins>")
}
guard TrialDirectory.url() != nil else { fail("not a trial run: this never writes to the user's own vault") }
let store = VaultStore(directory: VaultSession.vaultDirectory(appGroup: nil))
guard !store.exists else { fail("there is a vault already: \(store.vaultURL.path(percentEncoded: false))") }

/// One of each kind the app shows differently.
let samples = [
    CredentialDraft(title: "Northwind Mail", urls: ["https://mail.northwind.example"], username: "mai.tran@example.com",
                    password: "maple-Orbit-41-canyon", totpSecret: "JBSWY3DPEHPK3PXP", tags: ["personal"], favorite: true),
    CredentialDraft(title: "Ngân hàng Sông Hồng", urls: ["https://nganhang.example"], username: "0900000000",
                    password: "Tr4ng-Non!Bien", notes: "Gọi tổng đài nếu quên mã PIN.",
                    customFields: [CustomField(name: "Số tài khoản", value: "0000 1234 5678"),
                                   CustomField(name: "PIN", value: "240816", isSecret: true)],
                    tags: ["tài chính"], favorite: true),
    CredentialDraft(title: "Harbor Code", urls: ["https://code.harbor.example", "https://harbor-code.test/login"],
                    username: "maitran", password: "q7#Lantern_drift", totpSecret: "GEZDGNBVGY3TQOJQ",
                    tags: ["work", "development"]),
    CredentialDraft(title: "Harbor Code", urls: ["https://code.harbor.example"], username: "harbor-deploy-bot",
                    password: "N0-one-types-this", tags: ["work"]),
    CredentialDraft(title: "Home Wi-Fi", password: "seven quiet otters", notes: "Router: http://router.test"),
    CredentialDraft(title: "Department of Extraordinarily Long Service Names, Online Portal for Residents",
                    urls: ["https://residents.a-very-long-subdomain-name.department.example/account/sign-in"],
                    username: "a.really.long.address.that.does.not.fit@residents.department.example",
                    password: "9f2c7e51b8d04a6f9f2c7e51b8d04a6f9f2c7e51b8d04a6f"),
    CredentialDraft(title: "Paper Lantern Books", urls: ["https://paperlantern.example"],
                    username: "mai.tran@example.com", password: "correct-Ink-88"),
    CredentialDraft(title: "Đặt vé Tàu Nhanh", urls: ["https://tau-nhanh.example"], username: "mai.tran@example.com",
                    password: "Ga-Cuoi-1975"),
    CredentialDraft(title: "Old Forum", urls: ["http://forum.test"], username: "mai", password: "abc123"),
    CredentialDraft(title: "Cloud Kitchen", urls: ["https://cloudkitchen.example"], username: "mai.tran@example.com",
                    password: "Basil&Thyme-204", tags: ["personal"]),
]

func draft(_ index: Int) -> CredentialDraft {
    if index < samples.count { return samples[index] }
    let first = ["Amber", "Birch", "Cedar", "Delta", "Ember", "Fjord", "Grove", "Hazel", "Iris", "Juniper", "Kite", "Lumen"]
    let second = ["Bank", "Books", "Cloud", "Fitness", "Games", "Market", "Music", "News", "School", "Travel"]
    let title = "\(first[index % first.count]) \(second[index / first.count % second.count]) \(index)"
    return CredentialDraft(
        title: title, urls: ["https://\(title.lowercased().replacing(" ", with: "-")).example"],
        username: index.isMultiple(of: 3) ? "user\(index)" : "mai.tran@example.com", password: "Made-up-\(index)-\(index * 7919)",
        totpSecret: index.isMultiple(of: 10) ? "JBSWY3DPEHPK3PXP" : "",
        tags: index.isMultiple(of: 4) ? ["work"] : [], favorite: index.isMultiple(of: 100))
}

let vault = try UnlockedVault.create(password: masterPassword)
for index in 0..<count {
    let login = try vault.add(draft(index).cleaned())
    if index == 0 {
        // Something to show in its password history.
        var older = CredentialDraft(login)
        for password in ["maple-Orbit-42-canyon", "maple-Orbit-43-canyon"] {
            older.password = password
            try vault.update(login.id, to: older)
        }
    }
}
try store.save(vault)
print("vault:           \(store.vaultURL.path(percentEncoded: false))")
print("logins:          \(count)")
print("master password: \(masterPassword)")
