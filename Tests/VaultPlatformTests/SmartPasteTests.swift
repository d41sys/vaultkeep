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
        let key = "JBSWY3DPEHPK3PXP", short = "otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP"
        for text in ["My login is alice, codes: \(link)", "(\(link)), login alice", "\(link).", "\"\(link)\"\nalice"] {
            for part in [key, short, link] { #expect(SmartPasteParser.wholeSecret(part, in: text) == link, "\(text)") }
        }
        let spaced = link.replacingOccurrences(of: "GitHub:", with: "Git Hub: ")
        #expect(SmartPasteParser.wholeSecret(key, in: "login alice \(spaced) yes") == spaced)
        // The same key or link also stands alone in the paste.
        #expect(SmartPasteParser.wholeSecret(key, in: "2fa:\(key)\n\(link)") == key)
        #expect(SmartPasteParser.wholeSecret(short, in: "\(link)\n\(short)") == short)
        #expect(SmartPasteParser.wholeSecret("", in: link) == "")
    }

    /// What the model returns is right here; the words after the link are not part of it.
    @Test func wordsAfterALinkAreNotAddedToIt() {
        let link = "otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP"
        for end in [", login carol, password hunter2", " login carol", ";pass:hunter2", " (password: hunter2)", ":hunter2", "\nlogin carol"] {
            #expect(SmartPasteParser.wholeSecret(link, in: "2fa: \(link)\(end)") == link, "\(end)")
        }
        // Where the link ends is not clear, so nothing is guessed and the rules' link gets a card of its own.
        for query in ["&digits=8", "&algorithm=MD5", "&amp;digits=8", "&digits =8"] {
            let long = "\(link)&issuer=My Company\(query)"
            #expect(SmartPasteParser.wholeSecret("JBSWY3DPEHPK3PXP", in: long) == "JBSWY3DPEHPK3PXP")
            for part in ["JBSWY3DPEHPK3PXP", link, "\(link)&issuer=My"] {
                let model = [CredentialDraft(username: "alice", totpSecret: part)]
                #expect(SmartPasteParser.keepingSecrets(of: PasteParser.parse(long), in: model).count == 2, "\(part)")
            }
        }
        #expect(SmartPasteParser.wholeSecret("JBSWY3DPEHPK3PXP", in: "\(link)\nhttps://a.com/?b=1&c=2") == link)
        #expect(SmartPasteParser.wholeSecret("JBSWY3DPEHPK3PXP", in: "\(link)&issuer=A!&digits=8 x") == "JBSWY3DPEHPK3PXP")
    }

    @Test func aLinkTheRulesReadWithWordsIsNotRepeated() {
        let link = "otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP"
        let model = [CredentialDraft(username: "carol", password: "hunter2", totpSecret: link)]
        let rules = PasteParser.parse("2fa: \(link), login carol, password hunter2")
        #expect(rules.first?.totpSecret.hasPrefix(link + ",") == true)
        #expect(SmartPasteParser.keepingSecrets(of: rules, in: model) == model)
        // Another link for the same key has its own parameters.
        let other = CredentialDraft(totpSecret: link + "&digits=8")
        #expect(SmartPasteParser.keepingSecrets(of: [other], in: model) == model + [other])
    }

    @Test func wordsTheRulesTookForASecretAreNotAdded() {
        let model = [CredentialDraft(username: "carol", password: "hunter2")]
        for words in ["Google,logincarol,passwordhunter2", "Google", "enabled"] {
            #expect(SmartPasteParser.keepingSecrets(of: [CredentialDraft(totpSecret: words)], in: model) == model, "\(words)")
        }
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
