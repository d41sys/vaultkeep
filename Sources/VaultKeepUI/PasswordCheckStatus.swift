#if os(macOS)
import Foundation
import VaultCore
import VaultPlatform

/// What the page says about exposed passwords. Passwords that were not checked are never passed over in silence.
struct PasswordCheckStatus {
    enum Kind {
        case notChecked, checking, incomplete, done
    }

    /// Said before the button that sends it.
    static let disclosure = "For each password, VaultKeep sends the first 5 characters of its hash to Have I Been Pwned (api.pwnedpasswords.com). It does not send the password, or which login it is for."

    let kind: Kind
    let title: String
    let message: String
    /// Nil while a check is running.
    let buttonTitle: String?
    /// What to say in place of a list where there is nothing to list. Nil if there is.
    let nothingFound: (title: String, message: String)?

    /// `outdated` passwords have an answer, but not yet from the last "Check Again".
    init(findings: PasswordCheck, outdated: Int = 0, progress: PasswordChecker.Progress?, problem: PasswordChecker.Problem?,
         checkedAt: ClosedRange<Date>?, now: Date = .now) {
        let open = findings.unchecked + outdated, checked = findings.total - open
        let unchecked = findings.unchecked == 1 ? "1 password is not checked and may be exposed."
            : "\(findings.unchecked.formatted()) passwords are not checked and may be exposed."
        let exposed = switch findings.exposed.count {
        case 0: "None is in a breach that Have I Been Pwned knows."
        case 1: "1 login has an exposed password. Change it first."
        case let count: "\(count.formatted()) logins have an exposed password. Change these first."
        }
        let time = checkedAt.map {
            let first = Self.time($0.lowerBound, now: now)
            return $0.lowerBound == $0.upperBound ? "Last checked \(first)." : "The oldest result was found \(first)."
        }
        let parts: [String?]
        if let progress {
            kind = .checking
            title = "Checked \(progress.checked.formatted()) of \(Self.passwords(progress.total))"
            parts = [findings.unchecked == 0 || !findings.exposed.isEmpty ? "The list below is complete when the check is over."
                : "Exposed passwords are listed when the check is over."]
        } else if outdated > 0 {
            kind = .incomplete
            title = checked == 0 ? "No password was checked again"
                : "Checked only \(checked.formatted()) of \(Self.passwords(findings.total)) again"
            let before = checked == 0 && findings.unchecked == 0 ? "You see the results from before."
                : outdated == 1 ? "1 result is from before." : "\(outdated.formatted()) results are from before."
            parts = [problem?.text, findings.unchecked > 0 ? unchecked : nil, before, time]
        } else if open > 0 {
            kind = problem == nil && checked == 0 ? .notChecked : .incomplete
            if kind == .notChecked {
                title = "Exposed passwords are not checked yet"
                parts = ["Find out which passwords are in known breaches. Nothing is sent until you press the button."]
            } else {
                title = checked == 0 ? "No password was checked"
                    : "Checked only \(checked.formatted()) of \(Self.passwords(findings.total))"
                parts = [problem?.text, unchecked]
            }
        } else {
            kind = .done
            title = "Checked \(Self.passwords(findings.total))"
            parts = [exposed, time]
        }
        message = parts.compactMap(\.self).joined(separator: " ")
        buttonTitle = switch kind {
        case .checking: nil
        case .done: "Check Again"
        case .notChecked, .incomplete: "Check \(Self.passwords(open, capitalized: true))"
        }
        nothingFound = if !findings.exposed.isEmpty || !findings.reused.isEmpty || !findings.weak.isEmpty || !findings.insecure.isEmpty
            || !findings.withoutCode.isEmpty {
            nil
        } else if kind == .done {
            ("No problems found", "No password is weak, reused or in a breach that Have I Been Pwned knows.")
        } else if findings.unchecked == 0 {
            ("No weak or reused passwords", "The new check for exposed ones is not complete.")
        } else {
            ("No weak or reused passwords", "Whether any is exposed is not known until all are checked.")
        }
    }

    private static func passwords(_ count: Int, capitalized: Bool = false) -> String {
        "\(count.formatted()) \(capitalized ? "Password" : "password")\(count == 1 ? "" : "s")"
    }

    private static func time(_ date: Date, now: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        return Calendar.current.isDate(date, inSameDayAs: now) ? "at \(time)"
            : "on \(date.formatted(date: .abbreviated, time: .omitted)) at \(time)"
    }
}

private extension PasswordChecker.Problem {
    var text: String {
        switch self {
        case .offline: "This Mac is not connected to the internet."
        case .unreachable: "VaultKeep could not reach Have I Been Pwned."
        case .tooManyRequests: "Have I Been Pwned gets too many requests right now. Try again in a few minutes."
        case .serverProblem: "Have I Been Pwned has a problem. Try again later."
        case .unexpectedAnswer: "Have I Been Pwned sent an answer that VaultKeep does not understand."
        }
    }
}
#endif
