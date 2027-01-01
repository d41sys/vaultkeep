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
    /// Why the last check ended before its end.
    public private(set) var problem: Problem?
    /// When the last answer came in.
    public private(set) var lastChecked: Date?

    private static let requestsAtOnce = 4

    /// How often passwords, as UTF-8, were seen in breaches.
    @ObservationIgnored private var answers: [Data: Int] = [:]
    @ObservationIgnored private var isOpen = false
    @ObservationIgnored private var isAsking = false
    /// What is started before the latest of these comes to nothing.
    @ObservationIgnored private var check = 0
    @ObservationIgnored private var look = 0
    @ObservationIgnored private(set) var checking: Task<Void, Never>?
    @ObservationIgnored private(set) var looking: Task<Void, Never>?
    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let stub: URLProtocol.Type?

    public convenience init(session: VaultSession) { self.init(session: session, stub: nil) }

    init(session: VaultSession, stub: URLProtocol.Type?) {
        self.session = session
        self.stub = stub
        session.onVaultChange { [weak self] in self?.lookAgain() }
        session.onLock { [weak self] in self?.forget() }
    }

    /// The page opened.
    public func open() {
        isOpen = true
        lookAgain()
    }

    /// The page closed: a running check ends. The answers stay.
    public func close() {
        cancel()
        isOpen = false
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
        answers = [:]
        problem = nil
        lastChecked = nil
        showNothing()
    }

    /// Asks Have I Been Pwned about every password that has no answer yet, or about all again if each has one. Only for
    /// a press of the button that says so.
    public func startCheck() {
        cancel()
        guard let vault = session.vault else { return }
        session.noteActivity()
        problem = nil
        let passwords = Set(vault.credentials.map { Data($0.password.value.utf8) }).filter { !$0.isEmpty }
        var open = passwords.filter { answers[$0] == nil }
        if open.isEmpty {
            answers = [:]
            open = passwords
            lookAgain()
        }
        guard !open.isEmpty else { return }
        isAsking = true
        progress = Progress(total: open.count)
        let number = check
        checking = Task { [weak self, stub, open] in
            let questions = await Self.questions(for: Array(open))
            let service = PwnedPasswords(stub: stub)
            defer { service.close() }
            await self?.ask(questions, of: service, in: number)
        }
    }

    private func ask(_ questions: [PwnedPasswords.Question], of service: PwnedPasswords, in number: Int) async {
        guard number == check else { return }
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
                    answers.merge(counts) { $1 }
                    progress?.checked += counts.count
                    lastChecked = .now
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

    private func lookAgain() {
        guard isOpen, let vault = session.vault else { return showNothing() }
        look += 1
        let number = look, logins = vault.credentials, answers = answers
        looking = Task { [weak self] in
            let found = await Self.findings(in: logins, answers: answers)
            // While a lock saves for the last time, the vault is still there.
            guard let self, number == look, session.vault === vault else { return }
            findings = found
            if !isAsking { progress = nil }
        }
    }

    private func showNothing() {
        look += 1
        findings = nil
        progress = nil
    }

    // Off the main actor: a vault can have many thousand logins.

    private nonisolated static func findings(in logins: [Credential], answers: [Data: Int]) async -> PasswordCheck {
        PasswordCheck(logins, answers: answers)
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
