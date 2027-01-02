import Foundation
import Testing
@testable import VaultKeepUI

@Suite struct PasswordChoicesTests {
    @Test(arguments: PasswordChoices.pinLengths)
    func aPINHasOnlyDigitsAndTheAskedLength(length: Int) throws {
        var choices = PasswordChoices()
        choices.kind = .pin
        choices.pinLength = length
        for _ in 0..<50 {
            let pin = try choices.generate()
            #expect(pin.count == length && pin.allSatisfy { ("0"..."9").contains($0) })
        }
    }

    @Test func choicesComeBackAndNoPasswordIsKept() throws {
        let name = "PasswordChoicesTests-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(defaults.passwordChoices == PasswordChoices())
        var choices = PasswordChoices()
        choices.kind = .passphrase
        choices.words = 9
        choices.separator = "·"
        defaults.passwordChoices = choices
        #expect(defaults.passwordChoices == choices)
        defaults.set(Data("{}".utf8), forKey: "VaultKeepPasswordChoices")
        #expect(defaults.passwordChoices == PasswordChoices())
    }
}
