import Testing
import VaultCore
@testable import VaultPlatform

@Suite struct SmartPasteTests {
    private let link = "otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP&algorithm=MD5"

    @Test func aSecretTheModelLeavesOutGetsItsOwnDraft() {
        let other = CustomField(name: "Unused", value: "GEZDGNBVGY3TQOJQ", isSecret: true)
        // The rules may have taken text with a password in it for the title.
        let rules = [CredentialDraft(title: "mail carol hunter2", username: "alice", totpSecret: link, customFields: [other])]
        let model = [CredentialDraft(username: "carol", password: "hunter2")]

        #expect(SmartPasteParser.keepingSecrets(of: rules, in: model)
            == model + [CredentialDraft(username: "alice", totpSecret: link, customFields: [other])])
    }

    /// The bare secret would give codes of the default kind, which the site does not take.
    @Test func aPartOfALinkBecomesTheWholeLink() {
        let rules = [CredentialDraft(title: "GitHub", username: "alice", totpSecret: link)]
        for part in ["JBSWY3DPEHPK3PXP", "otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP", link] {
            let model = [CredentialDraft(username: "alice", password: "pw", totpSecret: part), CredentialDraft(username: "bob")]
            #expect(SmartPasteParser.keepingSecrets(of: rules, in: model)
                == [CredentialDraft(username: "alice", password: "pw", totpSecret: link), CredentialDraft(username: "bob")])
        }
        // The same key also stands alone in the paste.
        let key = CustomField(name: "Unused", value: "JBSWY3DPEHPK3PXP", isSecret: true)
        let both = [CredentialDraft(totpSecret: link, customFields: [key])]
        let model = [CredentialDraft(username: "alice", totpSecret: "JBSWY3DPEHPK3PXP")]
        #expect(SmartPasteParser.keepingSecrets(of: both, in: model) == model + [CredentialDraft(totpSecret: link)])
    }

    @Test func wordsTheRulesTookForASecretAreNotAdded() {
        let rules = [CredentialDraft(totpSecret: "Google,logincarol,passwordhunter2")]
        let model = [CredentialDraft(username: "carol", password: "hunter2")]
        #expect(SmartPasteParser.keepingSecrets(of: rules, in: model) == model)
    }

    @Test func aSecretTheModelFoundIsNotRepeated() {
        let rules = [CredentialDraft(title: "GitHub", totpSecret: "JBSWY3DPEHPK3PXP")]
        let model = [CredentialDraft(username: "alice", password: "pw", totpSecret: "JBSW Y3DP EHPK 3PXP")]

        #expect(SmartPasteParser.keepingSecrets(of: rules, in: model) == model)
    }

    @Test func onlyTheSecretTheModelLeftOutIsAdded() {
        let other = CustomField(name: "Unused", value: link, isSecret: true)
        let rules = [CredentialDraft(title: "GitHub", username: "alice", totpSecret: "JBSWY3DPEHPK3PXP", customFields: [other])]
        let model = [CredentialDraft(username: "alice", totpSecret: "JBSWY3DPEHPK3PXP")]

        #expect(SmartPasteParser.keepingSecrets(of: rules, in: model) == model + [CredentialDraft(totpSecret: link)])
    }
}
