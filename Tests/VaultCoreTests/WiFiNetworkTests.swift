import Foundation
import Testing
@testable import VaultCore

@Suite struct WiFiNetworkTests {
    private func item(_ draft: CredentialDraft) -> Credential {
        Credential(id: UUID(), draft: draft, stamp: Stamp(millis: 1, counter: 0, node: UUID()))
    }

    @Test(arguments: [
        ("Home", "correct horse", #"WIFI:T:WPA;S:Home;P:correct horse;;"#),
        (#"a;b,c"d\e:f"#, #";\"":,"#, #"WIFI:T:WPA;S:a\;b\,c\"d\\e\:f;P:\;\\\"\"\:\,;;"#),
        ("Nhà mình", "matkhau123", "WIFI:T:WPA;S:Nhà mình;P:matkhau123;;"),
    ])
    func signsOfTheFormatAreEscaped(name: String, password: String, text: String) {
        #expect(WiFiNetwork(name: name, password: password).text == text)
    }

    @Test func anOpenNetworkHasNoPasswordInItsCode() {
        #expect(WiFiNetwork(name: "Cafe", password: "x", security: .open).text == "WIFI:T:nopass;S:Cafe;;")
    }

    @Test(arguments: [("abcde", true), ("0123456789", true), ("0123456789abcdef0123456789", true), ("abcdefgh", false)])
    func anOldNetworkSaysSoInItsCode(key: String, fits: Bool) throws {
        let found = try #require(WiFiNetwork(of: item(CredentialDraft(title: "Wi-Fi", username: "Old", password: key, customFields: [
            CustomField(name: "Security", value: "WEP"),
        ]))))
        #expect(found.text == "WIFI:T:WEP;S:Old;P:\(key);;" && found.hasPossiblePassword == fits)
    }

    @Test func theNameAndPasswordComeFromTheItem() {
        let field = item(CredentialDraft(title: "Router", username: "admin", password: "settings-pw", customFields: [
            CustomField(name: "SSID", value: "Home 5G"), CustomField(name: "Wi-Fi password", value: "guest-pass-1", isSecret: true),
            CustomField(name: "Security", value: "None"),
        ]))
        #expect(WiFiNetwork(of: field) == WiFiNetwork(name: "Home 5G", password: "guest-pass-1", security: .open))
        #expect(WiFiNetwork(of: item(CredentialDraft(title: "Our Wi-Fi", username: "Home", password: "pass-word")))
                == WiFiNetwork(name: "Home", password: "pass-word"))
        #expect(WiFiNetwork(of: item(CredentialDraft(title: "Office", password: "pass-word", tags: ["wlan"])))
                == WiFiNetwork(name: "", password: "pass-word"))
        let note = item(CredentialDraft(title: "Flat", customFields: [CustomField(name: "Network", value: "Flat"),
                                                                     CustomField(name: "WLAN-Passwort", value: "x")], kind: .note))
        #expect(WiFiNetwork(of: note) == nil)
    }

    @Test func otherItemsAndThoseWithoutAPasswordAreNone() {
        for draft in [CredentialDraft(title: "GitHub", username: "ada", password: "pw"), CredentialDraft(title: "Wi-Fi", username: "Home"),
                      CredentialDraft(title: "Wi-Fi card", password: "pw", kind: .card), CredentialDraft(title: "Wi-Fi", notes: "x", kind: .note)] {
            #expect(WiFiNetwork(of: item(draft)) == nil, "\(draft.title)")
        }
    }

    @Test func aSavedNameReplacesTheOldOne() {
        var draft = CredentialDraft(title: "Wi-Fi", username: "admin", password: "pass-word")
        draft.setNetworkName("Home")
        #expect(draft.customFields == [CustomField(name: "Network", value: "Home")])
        draft.customFields[0].name = "SSID"
        draft.setNetworkName("Home 2")
        #expect(draft.customFields == [CustomField(name: "SSID", value: "Home 2")])
        #expect(WiFiNetwork(of: item(draft))?.name == "Home 2")
    }

    @Test func aPasswordOrNameThatNoNetworkHasIsNoticed() {
        for (password, fits) in [("1234567", false), ("12345678", true), (String(repeating: "x", count: 63), true),
                                 (String(repeating: "x", count: 64), false), (String(repeating: "aF", count: 32), true), ("mật khẩu nhà", false)] {
            #expect(WiFiNetwork(name: "a", password: password).hasPossiblePassword == fits, "\(password)")
        }
        #expect(WiFiNetwork.isName("a") && !WiFiNetwork.isName("") && !WiFiNetwork.isName(String(repeating: "é", count: 17)))
    }
}
