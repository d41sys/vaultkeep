import Testing
import VaultCore

@Suite struct CodeSetupTests {
    private static let secret = "JBSWY3DPEHPK3PXP"

    private func refusal(_ text: String) -> CodeSetup.Refusal? {
        do { _ = try CodeSetup(text); return nil } catch { return error }
    }

    @Test func readsTheLinkAndItsNames() throws {
        let link = "otpauth://totp/Example:%20alice@example.com?secret=\(Self.secret)&issuer=Example%20Ltd"
        let code = try CodeSetup("  \(link)\n")
        #expect(code.link == link)
        #expect(code.issuer == "Example Ltd")
        #expect(code.account == "alice@example.com")
        #expect(try CodeSetup("otpauth://totp/bob?secret=\(Self.secret)").issuer == nil)
        #expect(try CodeSetup("steam://\(Self.secret)").link == "steam://\(Self.secret)")
    }

    @Test func saysWhyACodeCannotBeUsed() {
        let base = "otpauth://totp/a?secret=\(Self.secret)"
        #expect(refusal("otpauth://hotp/a?secret=\(Self.secret)&counter=1") == .counterBased)
        #expect(refusal(base + "&algorithm=MD5") == .unsupported)
        #expect(refusal(base + "&digits=5") == .unsupported)
        #expect(refusal(base + "&digits=eight") == .unsupported)
        #expect(refusal("otpauth-migration://offline?data=CjEKCkhlbGxv") == .transfer)
        #expect(refusal("otpauth://totp/a?issuer=b") == .unreadable)
        #expect(refusal(base + "&period=0") == .unreadable)
        #expect(refusal("https://example.com") == .notACode)
        // A bare key is what a user types; in a QR code any word would pass for one.
        #expect(refusal(Self.secret) == .notACode)
    }

    @Test func offersEveryUsableCodeOnce() throws {
        let first = "otpauth://totp/A:a?secret=\(Self.secret)"
        let second = "otpauth://totp/B:b?secret=GEZDGNBVGY3TQOJQ"
        let counter = "otpauth://hotp/c?secret=\(Self.secret)&counter=1"
        let codes = try CodeSetup.choices(in: ["https://example.com", first, counter, second, first])
        #expect(codes.map(\.link) == [first, second])
    }

    @Test func withoutAUsableCodeGivesTheMostTellingReason() {
        func reason(_ texts: [String]) -> CodeSetup.Refusal? {
            do { _ = try CodeSetup.choices(in: texts); return nil } catch { return error }
        }
        #expect(reason([]) == .notACode)
        #expect(reason(["hello", "otpauth://hotp/c?secret=\(Self.secret)"]) == .counterBased)
        #expect(reason(["otpauth://totp/a?issuer=b", "otpauth-migration://offline?data=x"]) == .transfer)
    }

    @Test func savingLosesOnlyACodeThatArrivedWhileTheFormWasOpen() {
        let draft = CredentialDraft(totpSecret: Self.secret)
        let other = "GEZDGNBVGY3TQOJQ"
        #expect(draft.losesACode(other, arrivedAfter: ""))
        #expect(CredentialDraft().losesACode(other, arrivedAfter: Self.secret))
        // The one the form opened with is the user's to change.
        #expect(!draft.losesACode(other, arrivedAfter: other))
        #expect(!draft.losesACode(Self.secret.lowercased(), arrivedAfter: ""))
        #expect(!draft.losesACode("", arrivedAfter: other))
    }
}
