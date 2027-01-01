#if os(macOS)
import Foundation
import Observation
import VaultCore

/// "Password Check": which logins have a weak, reused or exposed password. Weak and reused are found on this Mac while
/// the page is open, again after every change. Only `startCheck()` uses the network. What it learns is kept by password, in
/// memory, until the vault locks.
@MainActor @Observable
public final class PasswordChecker {
    public enum Problem: Sendable {
        case offline, unreachable, tooManyRequests, serverProblem, unexpectedAnswer
    }

    public struct Progress: Equatable, Sendable {
        public fileprivate(set) var checked = 0
        public let total: Int
    }

    /// Nil while the page is closed, and until the first look at the vault is done.
    public private(set) var findings: PasswordCheck?
    /// Set while a check is running, and until `findings` has what it learned.
    public private(set) var progress: Progress?
    /// How many of the answers in `findings` are older than the last "Check Again", which has not got to them yet.
    public private(set) var outdated = 0
    /// Why the last check ended before its end, while a password it did not get to is still without its answer.
    public private(set) var problem: Problem?
    /// When the checks began that the answers in `findings` are from: the first and the last of them.
    public private(set) var checkedAt: ClosedRange<Date>?

    private struct Answer {
        /// How often the password was seen in breaches.
        let count: Int
        /// When the check began that asked.
        let date: Date
        let round: Int
    }

    private static let requestsAtOnce = 4

    /// By password, as UTF-8. Only of passwords that a login has.
    @ObservationIgnored private var answers: [Data: Answer] = [:]
    @ObservationIgnored private var isOpen = false
    @ObservationIgnored private var isAsking = false
    @ObservationIgnored private var isLocked = false
    /// Checking all passwords again is a new round. It is complete once each has an answer from it, in one check or more.
    @ObservationIgnored private var round = 0
    /// What the last check asked about and has no answer for.
    @ObservationIgnored private var asked: Set<Data> = []
    /// What is started before the latest of these comes to nothing.
    @ObservationIgnored private var check = 0
    @ObservationIgnored private var look = 0
    @ObservationIgnored private(set) var checking: Task<Void, Never>?
    @ObservationIgnored private(set) var looking: Task<Void, Never>?
    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let configure: @Sendable (URLSessionConfiguration) -> Void

    public convenience init(session: VaultSession) { self.init(session: session, configure: { _ in }) }

    /// `configure` is for tests, see `PwnedPasswords`.
    init(session: VaultSession, configure: @escaping @Sendable (URLSessionConfiguration) -> Void) {
        self.session = session
        self.configure = configure
        session.onVaultChange { [weak self] in self?.lookAgain() }
        session.onLock { [weak self] in self?.forget() }
        session.onUnlock { [weak self] in
            self?.isLocked = false
            self?.lookAgain()
        }
    }

    /// The page opened.
    public func open() {
        isOpen = true
        lookAgain()
    }

    /// The page closed: a running check ends. The answers stay, but why the last check failed may not be so later.
    public func close() {
        isOpen = false
        cancel()
        problem = nil
        asked = []
        showNothing()
        lookAgain()
    }

    /// Ends a running check. What it has learned so far stays.
    public func cancel() {
        check += 1
        checking?.cancel()
        guard isAsking else { return }
        isAsking = false
        lookAgain()
    }

    private func forget() {
        check += 1
        checking?.cancel()
        isAsking = false
        isLocked = true
        answers = [:]
        asked = []
        problem = nil
        showNothing()
    }

    /// Asks Have I Been Pwned about every password that has no answer of this round, or about all in a new round if each
    /// has one. Only for a press of the button that says so.
    public func startCheck() {
        cancel()
        guard let vault = session.vault else { return }
        session.noteActivity()
        problem = nil
        let passwords = Set(vault.credentials.map { Data($0.password.value.utf8) }).filter { !$0.isEmpty }
        var open = passwords.filter { answers[$0]?.round != round }
        // Until a new answer is there, the old one stands.
        if open.isEmpty {
            open = passwords
            round += 1
        }
        guard !open.isEmpty else { return }
        isAsking = true
        asked = open
        progress = Progress(total: open.count)
        let number = check
        checking = Task { [weak self, configure, open] in
            let questions = await Self.questions(for: Array(open))
            let service = PwnedPasswords(configure: configure)
            defer { service.close() }
            await self?.ask(questions, of: service, in: number)
        }
    }

    private func ask(_ questions: [PwnedPasswords.Question], of service: PwnedPasswords, in number: Int) async {
        guard number == check else { return }
        let date = Date.now, round = round
        var failure: PwnedPasswords.Failure?
        await withTaskGroup(of: Result<[Data: Int], PwnedPasswords.Failure>.self) { group in
            var waiting = questions.makeIterator()
            func askNext() {
                guard let question = waiting.next() else { return }
                group.addTask {
                    do throws(PwnedPasswords.Failure) {
                        return .success(try await service.counts(for: question))
                    } catch {
                        return .failure(error)
                    }
                }
            }
            for _ in 0..<Self.requestsAtOnce { askNext() }
            for await result in group {
                // Cancelled or locked: whatever still comes in is not kept.
                guard number == check else { return group.cancelAll() }
                switch result {
                case .success(let counts):
                    for (password, count) in counts { answers[password] = Answer(count: count, date: date, round: round) }
                    progress?.checked += counts.count
                case .failure(let error):
                    failure = failure ?? error
                }
                // After a failure nothing more is asked. What was asked already may still answer.
                if failure == nil { askNext() }
            }
        }
        guard number == check else { return }
        isAsking = false
        problem = failure.map(Problem.init)
        lookAgain()
    }

    /// Also lets go of the answers for passwords that no login has any more, and that while the page is closed too.
    private func lookAgain() {
        // While a lock saves for the last time, the vault is still there.
        guard !isLocked, let vault = session.vault, isOpen || !answers.isEmpty else { return showNothing() }
        look += 1
        looking?.cancel()
        let number = look, logins = vault.credentials, answers = answers, round = round, isOpen = isOpen
        looking = Task { [weak self] in
            let found = await Self.look(at: logins, answers: answers, round: round, isOpen: isOpen)
            guard let self, number == look, session.vault === vault else { return }
            self.answers = self.answers.filter { found.passwords.contains($0.key) }
            findings = found.findings
            checkedAt = found.checkedAt
            outdated = found.outdated
            // A new check may have begun since.
            if round == self.round { asked.formIntersection(found.open) }
            if !isAsking, asked.isEmpty { problem = nil }
            if !isAsking { progress = nil }
        }
    }

    private func showNothing() {
        look += 1
        looking?.cancel()
        findings = nil
        checkedAt = nil
        outdated = 0
        progress = nil
    }

    private struct Look: Sendable {
        let passwords: Set<Data>
        /// Those without an answer of this round.
        var open: Set<Data> = []
        var findings: PasswordCheck?
        var outdated = 0
        var checkedAt: ClosedRange<Date>?
    }

    // Off the main actor: a vault can have many thousand logins.

    private nonisolated static func look(at logins: [Credential], answers: [Data: Answer], round: Int,
                                         isOpen: Bool) async -> Look {
        let passwords = Set(logins.map { Data($0.password.value.utf8) }).filter { !$0.isEmpty }
        guard isOpen else { return Look(passwords: passwords) }
        let dates = answers.filter { passwords.contains($0.key) }.values.map(\.date)
        let checkedAt = dates.min().flatMap { first in dates.max().map { first...$0 } }
        let open = passwords.filter { answers[$0]?.round != round }
        let findings = PasswordCheck(logins, answers: answers.mapValues(\.count))
        return Look(passwords: passwords, open: open, findings: findings, outdated: open.count { answers[$0] != nil },
                    checkedAt: checkedAt)
    }

    private nonisolated static func questions(for passwords: [Data]) async -> [PwnedPasswords.Question] {
        PwnedPasswords.questions(for: passwords)
    }
}

private extension PasswordChecker.Problem {
    init(_ failure: PwnedPasswords.Failure) {
        self = switch failure {
        case .offline: .offline
        case .unreachable: .unreachable
        case .tooManyRequests: .tooManyRequests
        case .serverProblem: .serverProblem
        case .unexpectedAnswer: .unexpectedAnswer
        }
    }
}
#endif
