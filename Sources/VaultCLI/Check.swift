import ArgumentParser
import Foundation
import VaultCore

struct Check: ParsableCommand {
    /// Of its own, so that a script can tell findings from a check that failed.
    static let findingsCode: Int32 = 17

    static let configuration = CommandConfiguration(
        abstract: "List logins with a weak or repeated password or an unprotected website, and cards that run out.",
        discussion: """
            Finds what Password Check in the app finds, and cards that ran out or do so within two months. Prints one finding per line: its group, the title, the username \
            (of a card, the last digits) and the reason, set apart by tabs. Never prints a password or anything about its length. Logins that share \
            a password have the same number after "reused". Exits with 0 if nothing was found, and with \(findingsCode) if \
            something was. Nothing leaves your Mac, unless you use --breaches.
            """)

    @OptionGroup var source: SourceOptions

    @Option(help: "Only these groups, with commas between them: \(CheckReport.Group.allCases.map(\.rawValue).joined(separator: ", ")).")
    var only: String?

    @Flag(help: "Also look for passwords in known data breaches. Needs the Internet: haveibeenpwned.com gets the first 5 characters of the SHA-1 of each password, never a password.")
    var breaches = false

    @Flag(help: "Print JSON.")
    var json = false

    private func groups() throws -> Set<CheckReport.Group> {
        var groups = Set(CheckReport.Group.allCases)
        if let only {
            groups = Set(try only.split(separator: ",", omittingEmptySubsequences: false).map {
                guard let group = CheckReport.Group(rawValue: $0.trimmingCharacters(in: .whitespaces).lowercased()) else {
                    throw ValidationError("--only takes \(CheckReport.Group.allCases.map(\.rawValue).joined(separator: ", ")).")
                }
                return group
            })
            if groups.contains(.breached), !breaches { throw ValidationError("The group breached needs --breaches, which uses the Internet.") }
            if breaches, !groups.contains(.breached) { throw ValidationError("With --breaches, --only must have the group breached.") }
        }
        return groups
    }

    func validate() throws { _ = try groups() }

    func run() throws {
        let report = try self.report().only(try groups())
        if json { try Output.json(report) } else { try write(report) }
        guard report.isClean else { throw ExitCode(Self.findingsCode) }
    }

    private func report() throws -> CheckReport {
        guard let file = source.vault else {
            guard case .checked(let report) = try AppConnection.send(.check(breaches: breaches)) else { throw AppConnection.unexpectedAnswer() }
            return report
        }
        let (logins, items) = try DirectMode.read(URL(filePath: file), passwordStdin: source.passwordStdin) { ($0.credentials, $0.items) }
        guard breaches else { return CheckReport(logins, items: items) }
        switch Blocking.wait({ () async -> Result<[Data: Int], CommandError> in
            do throws(CommandError) { return .success(try await CheckReport.breaches(of: logins)) } catch { return .failure(error) }
        }) {
        case .success(let counts): return CheckReport(logins, items: items, counts: counts)
        case .failure(let error): throw AppConnection.fail(error)
        }
    }

    private func write(_ report: CheckReport) throws {
        func line(_ group: String, _ login: CommandLogin, _ reason: String? = nil) throws {
            try Output.write([group, login.title, login.lastDigits ?? login.username] + (reason.map { [$0] } ?? []))
        }
        for found in report.breached ?? [] { try line("breached", found.login, "seen \(found.times) \(found.times == 1 ? "time" : "times")") }
        for (index, logins) in (report.reused ?? []).enumerated() {
            for login in logins { try line("reused \(index + 1)", login) }
        }
        for found in report.weak ?? [] {
            let reason = switch found.reason {
            case .commonPassword: "a common password"
            case .ownName: "the username or the name of the site"
            case .simple: "too easy to guess"
            }
            try line("weak", found.login, reason)
        }
        for found in report.websites ?? [] { try line("websites", found.login, found.address) }
        for found in report.codes ?? [] { try line("codes", found.login, "\(found.site) takes one-time codes") }
        for found in report.cards ?? [] { try line("cards", found.login, "\(found.reason == .ranOut ? "ran out" : "runs out") \(found.expiry)") }
        // Apart from the findings, so that a pipe gets only those.
        let logins = "\(report.checked) \(report.checked == 1 ? "login" : "logins") with a password"
        // Without standard error there is nobody to tell.
        try? Output.write(report.isClean ? "Nothing found in \(logins)." : "Checked \(logins).", to: .standardError)
    }
}

/// The commands are synchronous, and the network is not.
private enum Blocking {
    private final class Box<Value>: @unchecked Sendable { var value: Value? }

    static func wait<Value: Sendable>(_ body: @escaping @Sendable () async -> Value) -> Value {
        let box = Box<Value>(), done = DispatchSemaphore(value: 0)
        Task.detached {
            box.value = await body()
            done.signal()
        }
        done.wait()
        return box.value!
    }
}
