#if os(macOS)
import Foundation
import Testing
@testable import VaultCore
@testable import VaultKeepUI
@testable import VaultPlatform

/// What Password Check says: never more than was checked.
@Suite struct PasswordCheckStatusTests {
    private func login(_ password: String) -> Credential {
        Credential(id: UUID(), draft: CredentialDraft(title: "Example", password: password),
                   stamp: Stamp(millis: 0, counter: 0, node: UUID()))
    }

    private func status(_ passwords: [String], answers: [String: Int] = [:], outdated: Int = 0,
                        progress: PasswordChecker.Progress? = nil, problem: PasswordChecker.Problem? = nil,
                        checkedAt: ClosedRange<Date>? = nil) -> PasswordCheckStatus {
        let findings = PasswordCheck(passwords.map(login),
                                     answers: Dictionary(uniqueKeysWithValues: answers.map { (Data($0.utf8), $1) }))
        return PasswordCheckStatus(findings: findings, outdated: outdated, progress: progress, problem: problem,
                                   checkedAt: checkedAt)
    }

    private let good = ["k7#Qv-9pLw2x", "n3w-R4ndom-value"]

    @Test func allIsWellOnlyOnceEveryPasswordWasChecked() {
        #expect(status(good).nothingFound?.title == "No weak or reused passwords")
        #expect(status(good, answers: [good[0]: 0]).nothingFound?.title == "No weak or reused passwords")
        #expect(status(good, answers: [good[0]: 0], problem: .offline).nothingFound?.title == "No weak or reused passwords")
        #expect(status(good, answers: [good[0]: 0], progress: .init(total: 1)).nothingFound?.title
            == "No weak or reused passwords")
        #expect(status(good, answers: [good[0]: 0, good[1]: 0]).nothingFound?.title == "No problems found")
        #expect(status(good, answers: [good[0]: 0, good[1]: 4]).nothingFound == nil)
        #expect(status(["abc"], answers: ["abc": 0]).nothingFound == nil)
    }

    @Test func anIncompleteCheckSaysHowManyAreMissing() {
        let partial = status(good + ["abc"], answers: [good[0]: 0], problem: .serverProblem)
        #expect(partial.kind == .incomplete)
        #expect(partial.title == "Checked only 1 of 3 passwords")
        #expect(partial.message.hasSuffix("2 passwords are not checked and may be exposed."))
        #expect(partial.buttonTitle == "Check 2 Passwords")

        let offline = status(good, problem: .offline)
        #expect(offline.title == "No password was checked")
        #expect(offline.message == "This Mac is not connected to the internet. 2 passwords are not checked and may be exposed.")

        // A password changed since.
        let changed = status(good, answers: [good[0]: 0])
        #expect(changed.kind == .incomplete)
        #expect(changed.title == "Checked only 1 of 2 passwords")
        #expect(changed.message == "1 password is not checked and may be exposed.")
        #expect(changed.buttonTitle == "Check 1 Password")
    }

    @Test func checkingAgainSaysWhichResultsAreShown() {
        let answers = [good[0]: 0, good[1]: 4]
        let running = status(good, answers: answers, progress: .init(total: 2))
        #expect(running.message == "The list below is complete when the check is over.")

        #expect(status(good, answers: [good[0]: 0, good[1]: 0], progress: .init(total: 2)).nothingFound?.title
            == "No weak or reused passwords")
    }

    /// With and without a reason: it failed, or it was cancelled or left.
    @Test(arguments: [PasswordChecker.Problem.offline, nil])
    func anIncompleteCheckAgainNeverLooksComplete(problem: PasswordChecker.Problem?) {
        let answers = [good[0]: 0, good[1]: 0]
        let some = status(good, answers: answers, outdated: 1, problem: problem)
        #expect(some.kind == .incomplete)
        #expect(some.title == "Checked only 1 of 2 passwords again")
        #expect(some.message.contains("not connected") == (problem != nil))
        #expect(some.message.contains("1 result is from before."))
        #expect(some.nothingFound?.title == "No weak or reused passwords")
        #expect(some.buttonTitle == "Check 1 Password")

        let none = status(good, answers: answers, outdated: 2, problem: problem)
        #expect(none.kind == .incomplete)
        #expect(none.title == "No password was checked again")
        #expect(none.message.contains("You see the results from before."))
        #expect(none.nothingFound?.title == "No weak or reused passwords")

        // And a login was added since.
        let added = status(good + ["abc"], answers: answers, outdated: 1, problem: problem)
        #expect(added.title == "Checked only 1 of 3 passwords again")
        #expect(added.message.contains("1 password is not checked and may be exposed. 1 result is from before."))
        #expect(added.buttonTitle == "Check 2 Passwords")
    }

    @Test func theTimeIsTrueForEveryResult() {
        let answers = [good[0]: 0, good[1]: 0], now = Date.now
        #expect(status(good, answers: answers, checkedAt: now...now).message.contains("Last checked at "))
        let mixed = status(good, answers: answers, checkedAt: now.addingTimeInterval(-4 * 86_400)...now).message
        #expect(mixed.contains("The oldest result was found on "))
        #expect(!mixed.contains("Last checked"))
    }

    @Test func aLoginWithSeveralProblemsIsOnceInEachList() {
        let findings = PasswordCheck(["abc", "abc", good[0]].map(login), answers: [Data("abc".utf8): 1])
        let sections = PasswordFinding.sections(findings)
        #expect(sections.map(\.title) == ["Exposed in known breaches", "Reused", "Weak"])
        #expect(sections.map(\.items.count) == [2, 2, 2])
        #expect(Set(sections.flatMap(\.items).map(\.id)).count == 6)
    }

    @Test func eachInsecureAddressOfALoginHasItsRow() {
        var insecure = login(good[0])
        insecure.urls.value = ["http://a.example", "http://b.example"]
        let findings = PasswordCheck([insecure], answers: [Data(good[0].utf8): 0])
        let sections = PasswordFinding.sections(findings)
        #expect(sections.map(\.title) == ["Website without a secure connection"])
        #expect(sections.flatMap(\.items).map(\.detail) == ["http://a.example", "http://b.example"])
        #expect(Set(sections.flatMap(\.items).map(\.id)).count == 2)
        #expect(PasswordCheckStatus(findings: findings, progress: nil, problem: nil, checkedAt: nil).nothingFound == nil)
    }
}
#endif
