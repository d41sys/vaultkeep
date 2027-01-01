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

    init(findings: PasswordCheck, progress: PasswordChecker.Progress?, problem: PasswordChecker.Problem?,
         checkedAt: ClosedRange<Date>?, now: Date = .now) {
        let checked = findings.total - findings.unchecked
        let unchecked = findings.unchecked == 1 ? "1 password is not checked and may be exposed."
            : "\(findings.unchecked.formatted()) passwords are not checked and may be exposed."
        if let progress {
            kind = .checking
            title = "Checked \(progress.checked.formatted()) of \(Self.passwords(progress.total))"
            message = findings.unchecked == 0 ? "Until the check is over, you see the results from before."
                : "Exposed passwords are listed when the check is over."
            buttonTitle = nil
        } else if findings.unchecked == 0 {
            let result = switch findings.exposed.count {
            case 0: "None is in a breach that Have I Been Pwned knows."
            case 1: "1 login has an exposed password. Change it first."
            case let count: "\(count.formatted()) logins have an exposed password. Change these first."
            }
            let time = checkedAt.map {
                let first = Self.time($0.lowerBound, now: now)
                return $0.lowerBound == $0.upperBound ? " Last checked \(first)." : " The oldest result was found \(first)."
            } ?? ""
            if let problem {
                kind = .incomplete
                title = "The new check is not complete"
                message = "\(problem.text) \(result)\(time)"
            } else {
                kind = .done
                title = "Checked \(Self.passwords(findings.total))"
                message = result + time
            }
            buttonTitle = "Check Again"
        } else {
            buttonTitle = "Check \(Self.passwords(findings.unchecked, capitalized: true))"
            if let problem {
                kind = .incomplete
                title = checked == 0 ? "No password was checked"
                    : "Checked only \(checked.formatted()) of \(Self.passwords(findings.total))"
                message = "\(problem.text) \(unchecked)"
            } else if checked > 0 {
                kind = .incomplete
                title = "Checked \(checked.formatted()) of \(Self.passwords(findings.total))"
                message = unchecked
            } else {
                kind = .notChecked
                title = "Exposed passwords are not checked yet"
                message = "Find out which passwords are in known breaches. Nothing is sent until you press the button."
            }
        }
        nothingFound = if !findings.exposed.isEmpty || !findings.reused.isEmpty || !findings.weak.isEmpty {
            nil
        } else if findings.unchecked == 0 {
            ("No problems found", "No password is weak, reused or in a breach that Have I Been Pwned knows.")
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
