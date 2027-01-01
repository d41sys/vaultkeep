import Foundation
import LocalTransport
import VaultCore
import VaultPlatform

// Makes the vault of a trial run, with invented logins, a secure note, a card and an archived login:
// TrialVault <number of logins>, or only the logins if LOGINS_ONLY is set.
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
                    totpSecret: "JBSWY3DPEHPK3PXP", tags: ["personal"], favorite: true),
    CredentialDraft(title: "Ngân hàng Sông Hồng", urls: ["https://nganhang.example"], username: "0900000000",
                    notes: "Gọi tổng đài nếu quên mã PIN.",
                    customFields: [CustomField(name: "Số tài khoản", value: "0000 1234 5678"),
                                   CustomField(name: "PIN", value: "240816", isSecret: true)],
                    tags: ["tài chính"], favorite: true),
    CredentialDraft(title: "Harbor Code", urls: ["https://code.harbor.example", "https://harbor-code.test/login"],
                    username: "maitran", totpSecret: "JBSWY3DPEHPK3PXP", tags: ["work", "development"]),
    CredentialDraft(title: "Harbor Code", urls: ["https://code.harbor.example"], username: "harbor-deploy-bot", tags: ["work"]),
    CredentialDraft(title: "Home Wi-Fi", notes: "Router: http://router.test"),
    CredentialDraft(title: "Department of Extraordinarily Long Service Names, Online Portal for Residents",
                    urls: ["https://residents.a-very-long-subdomain-name.department.example/account/sign-in"],
                    username: "a.really.long.address.that.does.not.fit@residents.department.example"),
    CredentialDraft(title: "Paper Lantern Books", urls: ["https://paperlantern.example"],
                    username: "mai.tran@example.com"),
    CredentialDraft(title: "Đặt vé Tàu Nhanh", urls: ["https://tau-nhanh.example"], username: "mai.tran@example.com"),
    CredentialDraft(title: "Old Forum", urls: ["http://forum.test"], username: "mai"),
    CredentialDraft(title: "Cloud Kitchen", urls: ["https://cloudkitchen.example"], username: "mai.tran@example.com",
                    tags: ["personal"]),
]

/// What is not a login in use. Added first, so that the logins are the newest.
let others = ProcessInfo.processInfo.environment["LOGINS_ONLY"] != nil ? [] : [
    CredentialDraft(title: "Recovery Codes", notes: "Made-up 1111-2222\nMade-up 3333-4444", tags: ["work"], kind: .note),
    CredentialDraft(title: "Everyday Card", kind: .card,
                    card: CardDetails(holder: "MAI TRAN", number: "5555 5555 5555 4444", expiry: "08/29", code: "123", pin: "2468")),
    CredentialDraft(title: "Closed Shop", urls: ["https://closed-shop.example"], username: "mai", password: "Made-up-closed",
                    archived: true),
]

func draft(_ index: Int) -> CredentialDraft {
    let password = "Made-up-\(index)-\(index * 7919)"
    if index < samples.count {
        var sample = samples[index]
        // The login with the long title has a password that does not fit either.
        sample.password = sample.title.count > 40 ? String(repeating: password, count: 5) : password
        return sample
    }
    let first = ["Amber", "Birch", "Cedar", "Delta", "Ember", "Fjord", "Grove", "Hazel", "Iris", "Juniper", "Kite", "Lumen"]
    let second = ["Bank", "Books", "Cloud", "Fitness", "Games", "Market", "Music", "News", "School", "Travel"]
    let title = "\(first[index % first.count]) \(second[index / first.count % second.count]) \(index)"
    return CredentialDraft(
        title: title, urls: ["https://\(title.lowercased().replacing(" ", with: "-")).example"],
        username: index.isMultiple(of: 3) ? "user\(index)" : "mai.tran@example.com", password: password,
        totpSecret: index.isMultiple(of: 10) ? "JBSWY3DPEHPK3PXP" : "",
        tags: index.isMultiple(of: 4) ? ["work"] : [], favorite: index.isMultiple(of: 100))
}

let vault = try UnlockedVault.create(password: masterPassword)
for item in others { try vault.add(item.cleaned()) }
for index in 0..<count {
    let login = try vault.add(draft(index).cleaned())
    if index == 0 {
        // Something to show in its password history.
        var edited = CredentialDraft(login)
        for number in 1...2 {
            edited.password = "\(login.password.value)-\(number)"
            try vault.update(login.id, to: edited)
        }
    }
}
try store.save(vault)
print("vault:           \(store.vaultURL.path(percentEncoded: false))")
print("logins:          \(count)")
print("others:          \(others.count)")
print("master password: \(masterPassword)")
