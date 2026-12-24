import Testing
import VaultCore
@testable import VaultPlatform

@Suite struct SmartPasteTests {
    private let link = "otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP&algorithm=MD5"

    @Test func aSecretTheModelLeavesOutGetsItsOwnDraft() {
        let other = CustomField(name: "Unused", value: "GEZDGNBVGY3TQOJQ", isSecret: true)
        let rules = [CredentialDraft(title: "GitHub", totpSecret: link, customFields: [other])]
        let model = [CredentialDraft(username: "alice", password: "pw")]

        #expect(SmartPasteParser.keepingSecrets(of: rules, in: model) == model + rules)
    }

    @Test func aSecretTheModelFoundIsNotRepeated() {
        let rules = [CredentialDraft(title: "GitHub", totpSecret: "JBSWY3DPEHPK3PXP")]
        let model = [CredentialDraft(username: "alice", password: "pw", totpSecret: "JBSW Y3DP EHPK 3PXP")]

        #expect(SmartPasteParser.keepingSecrets(of: rules, in: model) == model)
    }

    @Test func onlyTheSecretTheModelLeftOutIsAdded() {
        let other = CustomField(name: "Unused", value: link, isSecret: true)
        let rules = [CredentialDraft(title: "GitHub", totpSecret: "JBSWY3DPEHPK3PXP", customFields: [other])]
        let model = [CredentialDraft(username: "alice", totpSecret: "JBSWY3DPEHPK3PXP")]

        #expect(SmartPasteParser.keepingSecrets(of: rules, in: model) == model + [CredentialDraft(title: "GitHub", totpSecret: link)])
    }
}
