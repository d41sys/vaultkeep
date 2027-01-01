import Foundation
import Testing
@testable import VaultCore

/// What counts as weak: what the strength meter and Password Check both say.
@Suite struct PasswordStrengthTests {
    @Test(arguments: ["Password123!", "P@ssw0rd2024", "P@ssw0rd", "pa$$word", "$ecret1234567", "!!Dragon!!2024",
                      "1234567890!", "Password12345678901234567890", "1q2w3e4r5t6y", "123456#%^&*()", "123456#%^&*()-_",
                      "!@$!@$!@$123456!@$!@$!@$", "#%^&*()-_1234", "123456#%^&*()2024", "I L0VE Y0U 1999",
                      "pass!word1", "pass_word1", "i$love$you2024"])
    func aCommonPasswordWithAdditionsIsWeak(password: String) {
        let strength = PasswordStrength(password)
        #expect(strength.level == .weak)
        #expect(strength.guess == .commonPassword)
    }

    @Test func theUsernameWithAdditionsIsWeak() {
        for (username, password) in [("mai", "mai12345"), ("mai.tran@example.com", "Mai.Tran2024!"),
                                     ("mai.tran@example.com", "maitran-1990"), ("mai_tran88", "M@iTran#2024"),
                                     ("mai.tran@example.com", "mai.tran@example.com1"), ("mai+bank", "maibank2024"), ("ngân.đỗ", "NganDo123456"),
                                     ("Ngân", "nga\u{302}n123456"),
                                     ("0912873465", "0912873465#%^&*()-_"), ("0912873465", "!!!0912873465!!!2024"), ("0912 873 465", "0912-873-465#%^&*()")] {
            #expect(PasswordStrength(password, username: username).guess == .ownName, "\(username) \(password)")
            #expect(PasswordStrength(password, username: username).level == .weak)
        }
        // For anybody else it is judged by itself.
        #expect(PasswordStrength("maitran-1990", username: "linh").guess == nil)
    }

    @Test func theSiteNameWithAdditionsIsWeak() {
        for (url, password) in [("https://www.netflix.com/login", "netflix1!"), ("netflix.com", "Netflix.com2024"),
                                ("https://accounts.northwind.co.uk", "N0rthw1nd#2024"),
                                ("https://www.docomo.ne.jp", "docomo2024!"), ("https://shop.example.or.kr", "Example#2024-77"),
                                ("https://my-bank.example", "MyBank20242024"), ("https://login.web.de", "Web.de-20242024")] {
            #expect(PasswordStrength(password, urls: [url]).guess == .ownName, "\(url) \(password)")
        }
        #expect(PasswordStrength("NorthwindMail-2024", title: "Northwind Mail").guess == .ownName)
        #expect(PasswordStrength("co.uk-2024-2024", urls: ["https://northwind.co.uk"]).guess == nil)
    }

    @Test func aPasswordThatOnlyContainsAWordIsNotWeak() {
        for password in ["passwordxkcdmonkeyhouse", "horse-password-lamp-river", "k7mQvmai9sLpw2"] {
            #expect(PasswordStrength(password, username: "mai").guess == nil, "\(password)")
            #expect(PasswordStrength(password, username: "mai").level != .weak)
        }
    }

    @Test func randomPasswordsAreNotWeak() throws {
        var rng = Seeded(state: 7)
        let plain = PasswordOptions(length: 12, symbols: false)
        for _ in 0..<300 {
            for password in [try PasswordGenerator.password(PasswordOptions(), using: &rng),
                             try PasswordGenerator.password(PasswordOptions(length: 12), using: &rng),
                             try PasswordGenerator.password(plain, using: &rng),
                             // 16 random digits are not a common number because "1234" is somewhere in them.
                             try PasswordGenerator.password(PasswordOptions(length: 16, lowercase: false, uppercase: false,
                                                                            symbols: false), using: &rng),
                             try PasswordGenerator.passphrase(.init(wordCount: 4), using: &rng),
                             try PasswordGenerator.passphrase(.init(wordCount: 4, separator: " "), using: &rng)] {
                let strength = PasswordStrength(password, username: "mai", title: "Netflix", urls: ["netflix.com"])
                #expect(strength.level != .weak, "\(password)")
            }
        }
    }

    /// Without letters, a random password can hold a number that looks like "1994" with symbols added. Hardly any does.
    @Test func randomDigitsAndSymbolsAreHardlyEverWeak() throws {
        var rng = Seeded(state: 7)
        let options = PasswordOptions(length: 16, lowercase: false, uppercase: false)
        let weak = try (0..<3000).count { _ in
            PasswordStrength(try PasswordGenerator.password(options, using: &rng), username: "mai").level == .weak
        }
        #expect(weak <= 6)
    }

    @Test func theEstimateIsWhatTheMeterAlwaysShowed() {
        #expect(PasswordStrength("").bits == 0)
        #expect(PasswordStrength("").level == .weak)
        #expect(Int(PasswordStrength("xkqzvb").bits) == 28)
        #expect(PasswordStrength("xkqzvbmw").level == .weak)
        #expect(PasswordStrength("xkqzvbmwtr").level == .fair)
        #expect(PasswordStrength("xkqzvbmwtrhn").level == .fair)
        #expect(PasswordStrength("xkqZvbmw7rhn").level == .good)
        #expect(PasswordStrength("xkqZvbmw7rhn-pl").level == .strong)
        // One character over and over counts as three.
        #expect(Int(PasswordStrength("zzzzzzzzzzzzzzzzzzzz").bits) == 14)
    }

    /// An imported value can be of any size.
    @Test(.timeLimit(.minutes(1))) func aHugePasswordIsJudgedAtOnce() {
        let digits = String(repeating: "0123456789", count: 100_000)
        #expect(PasswordStrength(digits, username: digits, title: digits, urls: [digits]).guess == nil)
    }
}

/// The same numbers on every run.
private struct Seeded: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
