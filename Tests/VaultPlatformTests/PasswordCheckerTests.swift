#if os(macOS)
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import VaultCore
@testable import VaultPlatform

/// Answers in place of api.pwnedpasswords.com, and keeps what it was asked.
private final class RangeStub: URLProtocol {
    enum Answer: Sendable {
        case lines(String)
        case status(Int)
        case redirect(String)
        case error(URLError.Code)
        /// Nothing, until the app gives up.
        case silence
    }

    struct State {
        var answer: @Sendable (_ prefix: String) -> Answer = { _ in .status(404) }
        var requests: [URLRequest] = []
        var stopped = 0
    }

    static let state = Mutex(State())

    static var requests: [URLRequest] { state.withLock(\.requests) }
    static var prefixes: [String] { requests.map { $0.url!.lastPathComponent } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { Self.state.withLock { $0.stopped += 1 } }

    /// Leaves this stub as the only way out.
    static func isolate(_ configuration: URLSessionConfiguration) {
        configuration.protocolClasses = [RangeStub.self]
        // Should the system ever pass the stub by, it finds a proxy that nobody runs.
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": 9,
            "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 9,
        ]
        // They go on while the Mac sleeps, and then end a request before the stub has seen it.
        configuration.timeoutIntervalForRequest = 86_400
        configuration.timeoutIntervalForResource = 86_400
    }

    override func startLoading() {
        let url = request.url!
        if url.scheme != "https" || url.host() != "api.pwnedpasswords.com" { Issue.record("Asked \(url.host() ?? "nobody")") }
        let answer = Self.state.withLock { state in
            state.requests.append(request)
            return state.answer(url.lastPathComponent)
        }
        func respond(_ status: Int, _ body: String = "", headers: [String: String] = [:]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        }
        switch answer {
        case .lines(let text):
            client?.urlProtocol(self, didReceive: respond(200), cacheStoragePolicy: .allowed)
            client?.urlProtocol(self, didLoad: Data(text.utf8))
            client?.urlProtocolDidFinishLoading(self)
        case .status(let status):
            client?.urlProtocol(self, didReceive: respond(status), cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .redirect(let target):
            let response = respond(302, headers: ["Location": target])
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: target)!), redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .error(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .silence:
            break
        }
    }
}

/// Password Check from the button to what the page shows. Nothing here reaches the network.
@MainActor
@Suite(.serialized) struct PasswordCheckerTests {
    private let folder = TemporaryVaultFolder()

    init() { RangeStub.state.withLock { $0 = .init() } }

    private nonisolated static func hash(_ password: String) -> String {
        Insecure.SHA1.hash(data: Data(password.utf8)).map { String(format: "%02X", $0) }.joined()
    }

    private nonisolated static let others = "0018A45C4D1DEF81644B54AB7F969B88D65:1\r\n00D4F6E8FA6EECAD2A3AA415EEC418D38EC:0\r\n"

    /// An answer that has `exposed` and hashes nobody asked about.
    private nonisolated static func lines(_ prefix: String, exposed: [String: Int] = [:]) -> RangeStub.Answer {
        .lines(others + exposed.filter { hash($0.key).hasPrefix(prefix) }
            .map { "\(hash($0.key).dropFirst(5)):\($0.value)\r\n" }.joined())
    }

    private func answer(_ answer: @escaping @Sendable (String) -> RangeStub.Answer) {
        RangeStub.state.withLock { $0.answer = answer }
    }

    /// An unlocked vault with one login for each password, and the open page.
    private func start(_ passwords: [String]) async throws -> (VaultSession, PasswordChecker) {
        let vault = try UnlockedVault.create(password: TemporaryVaultFolder.password, kdf: TemporaryVaultFolder.kdf)
        for (index, password) in passwords.enumerated() {
            vault.add(CredentialDraft(title: "Login \(index)", username: "user", password: password))
        }
        try folder.store.save(vault)
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let checker = PasswordChecker(session: session, configure: RangeStub.isolate)
        checker.open()
        await checker.looking?.value
        return (session, checker)
    }

    private func check(_ checker: PasswordChecker) async {
        checker.startCheck()
        await checker.checking?.value
        await checker.looking?.value
    }

    private func settle(until condition: () -> Bool) async {
        for _ in 0..<1000 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private func exposed(_ checker: PasswordChecker) -> [String: Int]? {
        checker.findings.map { Dictionary(uniqueKeysWithValues: $0.exposed.map { ($0.login.title.value, $0.count) }) }
    }

    @Test func openingThePageSendsNothing() async throws {
        let (_, checker) = try await start(["abc", "abc"])
        #expect(checker.findings?.weak.count == 2)
        #expect(checker.findings?.reused.count == 1)
        #expect(checker.findings?.unchecked == 1)
        #expect(RangeStub.requests.isEmpty)
    }

    @Test func onlyTheFirstFiveCharactersOfEachHashLeaveTheMac() async throws {
        let passwords = ["alpha-1", "beta-2", "gamma-3", "alpha-1", ""]
        let (_, checker) = try await start(passwords)
        answer { Self.lines($0, exposed: ["beta-2": 17]) }
        await check(checker)

        #expect(RangeStub.prefixes.sorted() == Set(["alpha-1", "beta-2", "gamma-3"].map { String(Self.hash($0).prefix(5)) }).sorted())
        for request in RangeStub.requests {
            #expect(request.url?.absoluteString == "https://api.pwnedpasswords.com/range/\(request.url!.lastPathComponent)")
            #expect(request.httpMethod == "GET")
            #expect(request.httpBody == nil && request.httpBodyStream == nil)
            #expect(request.value(forHTTPHeaderField: "Add-Padding") == "true")
            #expect(request.value(forHTTPHeaderField: "User-Agent") == "VaultKeep")
            #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        }
        #expect(exposed(checker) == ["Login 1": 17])
        #expect(checker.findings?.unchecked == 0)
        #expect(checker.problem == nil)
        #expect(checker.checkedAt != nil)
    }

    /// Two passwords whose hashes begin alike, found by trying numbers.
    @Test func passwordsWithTheSamePrefixAreOneRequest() async throws {
        let (first, second) = ("vk-331", "vk-626")
        try #require(Self.hash(first).prefix(5) == Self.hash(second).prefix(5))
        let (_, checker) = try await start([first, second])
        answer { Self.lines($0, exposed: [second: 3]) }
        await check(checker)
        #expect(RangeStub.requests.count == 1)
        #expect(exposed(checker) == ["Login 1": 3])
        #expect(checker.findings?.unchecked == 0)
    }

    @Test func paddingIsNotAFinding() async throws {
        let (_, checker) = try await start(["alpha-1"])
        answer { Self.lines($0, exposed: ["alpha-1": 0]) }
        await check(checker)
        #expect(exposed(checker) == [:])
        #expect(checker.findings?.unchecked == 0)
    }

    @Test func aServerErrorForOnePrefixGivesAPartialResult() async throws {
        let (_, checker) = try await start(["alpha-1", "beta-2", "gamma-3"])
        let broken = String(Self.hash("gamma-3").prefix(5))
        answer { $0 == broken ? .status(500) : Self.lines($0, exposed: ["beta-2": 17]) }
        await check(checker)
        #expect(checker.problem == .serverProblem)
        #expect(checker.progress == nil)
        #expect(checker.findings?.unchecked == 1)
        #expect(exposed(checker) == ["Login 1": 17])

        // The next check asks only for what is missing.
        RangeStub.state.withLock { $0.requests = [] }
        answer { Self.lines($0) }
        await check(checker)
        #expect(RangeStub.prefixes == [broken])
        #expect(checker.problem == nil)
        #expect(checker.findings?.unchecked == 0)
        #expect(exposed(checker) == ["Login 1": 17])
    }

    @Test(arguments: [(429, PasswordChecker.Problem.tooManyRequests), (503, .serverProblem), (403, .unexpectedAnswer)])
    func aRefusalStopsTheCheckWithoutTryingAgain(status: Int, problem: PasswordChecker.Problem) async throws {
        let (_, checker) = try await start((0..<40).map { "password-\($0)-k7Qv" })
        answer { _ in .status(status) }
        await check(checker)
        #expect(checker.problem == problem)
        #expect(checker.findings?.unchecked == 40)
        #expect(RangeStub.requests.count <= 4)
        #expect(checker.checkedAt == nil)
    }

    @Test(arguments: [(URLError.Code.notConnectedToInternet, PasswordChecker.Problem.offline),
                      (.timedOut, .unreachable), (.serverCertificateUntrusted, .unreachable)])
    func withoutAConnectionNothingCountsAsChecked(code: URLError.Code, problem: PasswordChecker.Problem) async throws {
        let (_, checker) = try await start(["alpha-1"])
        answer { _ in .error(code) }
        await check(checker)
        #expect(checker.problem == problem)
        #expect(checker.findings?.unchecked == 1)
    }

    @Test(arguments: ["https://elsewhere.example/range/", "http://api.pwnedpasswords.com/range/"])
    func aRedirectIsNotFollowed(target: String) async throws {
        let (_, checker) = try await start(["alpha-1"])
        answer { .redirect(target + $0) }
        await check(checker)
        #expect(checker.problem == .unexpectedAnswer)
        #expect(checker.findings?.unchecked == 1)
        #expect(RangeStub.requests.map { $0.url?.host() } == ["api.pwnedpasswords.com"])
    }

    @Test(arguments: ["", "<html>Sign in to this Wi-Fi</html>", "0018A45C4D1DEF81644B54AB7F969B88D65",
                      "0018A45C4D1DEF81644B54AB7F969B88D65:", "0018A45C4D1DEF81644B54AB7F969B88D65:-1",
                      "0018A45C4D1DEF81644B54AB7F969B88D65:99999999999999999999", "0018A45C4D1DEF81644B54AB7F969B88D6:1",
                      "0018a45c4d1def81644b54ab7f969b88d65:1", "0018A45C4D1DEF81644B54AB7F969B88D65:1\n\n"])
    func anAnswerThatIsNotAListOfHashesIsNotUsed(text: String) async throws {
        let (_, checker) = try await start(["alpha-1"])
        answer { _ in .lines(text) }
        await check(checker)
        #expect(checker.problem == .unexpectedAnswer)
        #expect(checker.findings?.unchecked == 1)
    }

    @Test func anEndlessAnswerIsNotReadToItsEnd() async throws {
        let (_, checker) = try await start(["alpha-1"])
        let line = "0018A45C4D1DEF81644B54AB7F969B88D65:1\n"
        let text = String(repeating: line, count: PwnedPasswords.maxAnswerSize / line.utf8.count + 1)
        answer { _ in .lines(text) }
        await check(checker)
        #expect(checker.problem == .unexpectedAnswer)
        #expect(checker.findings?.unchecked == 1)
    }

    @Test func aLockDuringACheckLeavesNothing() async throws {
        let (session, checker) = try await start(["alpha-1", "beta-2"])
        let slow = String(Self.hash("beta-2").prefix(5))
        answer { $0 == slow ? .silence : Self.lines($0, exposed: ["alpha-1": 5]) }
        checker.startCheck()
        let running = checker.checking
        await settle { checker.progress?.checked == 1 && RangeStub.requests.count == 2 }
        #expect(checker.progress == .init(checked: 1, total: 2))

        session.lock()
        #expect(checker.progress == nil)
        #expect(checker.findings == nil)
        #expect(checker.checkedAt == nil)
        await running?.value
        #expect(checker.progress == nil && checker.problem == nil && checker.checkedAt == nil)
        await settle { RangeStub.state.withLock { $0.stopped } == 2 }
        #expect(RangeStub.state.withLock { $0.stopped } == 2)

        try await session.unlock(password: TemporaryVaultFolder.password)
        await checker.looking?.value
        #expect(checker.findings?.unchecked == 2)
        #expect(exposed(checker) == [:])
    }

    @Test(arguments: [false, true]) func cancellingAndLeavingThePageKeepWhatIsKnown(leaves: Bool) async throws {
        let (_, checker) = try await start(["alpha-1", "beta-2"])
        let slow = String(Self.hash("beta-2").prefix(5))
        answer { $0 == slow ? .silence : Self.lines($0, exposed: ["alpha-1": 5]) }
        checker.startCheck()
        let running = checker.checking
        await settle { checker.progress?.checked == 1 }
        if leaves { checker.close() } else { checker.cancel() }
        await running?.value
        await settle { RangeStub.state.withLock { $0.stopped } == 2 }
        #expect(RangeStub.state.withLock { $0.stopped } == 2)
        if leaves {
            #expect(checker.findings == nil)
            checker.open()
        }
        await checker.looking?.value
        #expect(checker.progress == nil)
        #expect(exposed(checker) == ["Login 0": 5])
        #expect(checker.findings?.unchecked == 1)
        #expect(checker.problem == nil)
    }

    /// The page would say for a moment that nothing was checked.
    @Test func theResultIsThereWhenTheProgressGoesAway() async throws {
        let (_, checker) = try await start(["alpha-1"])
        answer { Self.lines($0) }
        checker.startCheck()
        while checker.progress != nil { await Task.yield() }
        #expect(checker.findings?.unchecked == 0)
    }

    @Test func aChangedPasswordIsNotCheckedAndItsGroupIsGone() async throws {
        let (session, checker) = try await start(["alpha-1", "alpha-1"])
        answer { Self.lines($0, exposed: ["alpha-1": 5]) }
        await check(checker)
        #expect(checker.findings?.reused.count == 1)
        #expect(exposed(checker) == ["Login 0": 5, "Login 1": 5])

        let login = try #require(session.vault?.credentials.first)
        var draft = CredentialDraft(login)
        draft.password = "n3w-R4ndom-value"
        try session.update(login.id, to: draft)
        await checker.looking?.value
        #expect(checker.findings?.reused.isEmpty == true)
        #expect(exposed(checker) == ["Login 1": 5])
        #expect(checker.findings?.unchecked == 1)
    }

    @Test func checkingAgainAsksAboutEveryPassword() async throws {
        let (_, checker) = try await start(["alpha-1", "beta-2"])
        answer { Self.lines($0) }
        await check(checker)
        answer { Self.lines($0, exposed: ["beta-2": 9]) }
        await check(checker)
        #expect(RangeStub.requests.count == 4)
        #expect(exposed(checker) == ["Login 1": 9])
    }

    @Test func checkingAgainKeepsAnAnswerUntilTheNextOneIsThere() async throws {
        let (_, checker) = try await start(["alpha-1", "beta-2"])
        answer { Self.lines($0, exposed: ["alpha-1": 5, "beta-2": 9]) }
        await check(checker)
        let first = try #require(checker.checkedAt)
        #expect(first.lowerBound == first.upperBound)

        let broken = String(Self.hash("alpha-1").prefix(5))
        answer { $0 == broken ? .error(.notConnectedToInternet) : Self.lines($0) }
        await check(checker)
        #expect(checker.problem == .offline)
        #expect(checker.findings?.unchecked == 0)
        #expect(exposed(checker) == ["Login 0": 5])
        #expect(checker.outdated == 1)
        // One result is as old as the first check.
        #expect(checker.checkedAt?.lowerBound == first.lowerBound)
        #expect(try #require(checker.checkedAt).upperBound > first.upperBound)

        // The next press asks only for that one.
        RangeStub.state.withLock { $0.requests = [] }
        answer { Self.lines($0) }
        await check(checker)
        #expect(RangeStub.prefixes == [broken])
        #expect(checker.outdated == 0 && checker.problem == nil)
        #expect(exposed(checker) == [:])
        // And the one after it for all.
        await check(checker)
        #expect(RangeStub.requests.count == 3)
    }

    @Test(arguments: [false, true]) func anAnswerGoesWithTheLastLoginThatHasThePassword(isOpen: Bool) async throws {
        let (session, checker) = try await start(["alpha-1", "beta-2"])
        answer { Self.lines($0) }
        await check(checker)
        if !isOpen { checker.close() }
        let login = try #require(session.vault?.credentials.first { $0.password.value == "alpha-1" })
        try session.delete(login.id)
        await checker.looking?.value
        // With the password back, it is not known.
        try session.add(CredentialDraft(title: "New", password: "alpha-1"))
        checker.open()
        await checker.looking?.value
        #expect(checker.findings?.total == 2)
        #expect(checker.findings?.unchecked == 1)
    }

    @Test func anOldFailureIsNotShownAgain() async throws {
        let (session, checker) = try await start(["alpha-1"])
        answer { _ in .error(.notConnectedToInternet) }
        await check(checker)
        #expect(checker.problem == .offline)
        checker.close()
        checker.open()
        #expect(checker.problem == nil)

        await check(checker)
        #expect(checker.problem == .offline)
        // Another login does not change that this one was not checked.
        try session.add(CredentialDraft(title: "New", password: "beta-2"))
        await checker.looking?.value
        #expect(checker.problem == .offline)
        let login = try #require(session.vault?.credentials.first { $0.password.value == "alpha-1" })
        try session.delete(login.id)
        await checker.looking?.value
        #expect(checker.problem == nil)
        #expect(checker.findings?.unchecked == 1)
    }

    enum End: CaseIterable { case failed, cancelled, left }

    @Test(arguments: End.allCases, [0, 1])
    func anIncompleteCheckAgainStaysIncomplete(end: End, answered: Int) async throws {
        let (session, checker) = try await start(["alpha-1", "beta-2"])
        answer { Self.lines($0, exposed: ["beta-2": 9]) }
        await check(checker)
        #expect(checker.outdated == 0)

        let first = String(Self.hash("alpha-1").prefix(5)), last: RangeStub.Answer = end == .failed ? .status(503) : .silence
        answer { $0 == first && answered == 1 ? Self.lines($0) : last }
        checker.startCheck()
        let running = checker.checking
        if end != .failed {
            await settle { checker.progress?.checked == answered && RangeStub.requests.count == 4 }
            if end == .left { checker.close() } else { checker.cancel() }
        }
        await running?.value
        if end == .left { checker.open() }
        await checker.looking?.value
        #expect(checker.progress == nil)
        #expect(checker.outdated == 2 - answered)
        #expect(checker.problem == (end == .failed ? .serverProblem : nil))
        #expect(exposed(checker) == ["Login 1": 9])

        // A change that has nothing to do with it.
        let login = try #require(session.vault?.credentials.first)
        try session.setFavorite(true, for: login.id)
        await checker.looking?.value
        #expect(checker.outdated == 2 - answered)
        #expect(checker.problem == (end == .failed ? .serverProblem : nil))
    }

    @Test func aLockEndsALookAndStartsNoOther() async throws {
        let (session, checker) = try await start(["alpha-1"])
        // Not saved yet, so that the lock saves.
        try session.add(CredentialDraft(title: "New", password: "beta-2"))
        let looking = try #require(checker.looking)
        session.lock()
        #expect(looking.isCancelled)
        #expect(checker.looking == looking)
        await looking.value
        #expect(checker.findings == nil)
    }

    @Test func aFavoriteKeepsTheNewPassword() async throws {
        let (session, _) = try await start(["alpha-1"])
        let login = try #require(session.vault?.credentials.first)
        var draft = CredentialDraft(login)
        draft.password = "beta-2"
        try session.update(login.id, to: draft)
        try session.setFavorite(true, for: login.id)
        #expect(session.vault?[login.id]?.password.value == "beta-2")
        #expect(session.vault?[login.id]?.favorite.value == true)
    }

    /// Without the stub there is no way out either. The name is one that no server can ever have.
    @Test func aRequestThatPassesTheStubByGoesNowhere() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        RangeStub.isolate(configuration)
        configuration.protocolClasses = []
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let error = await #expect(throws: (any Error).self) { try await session.data(from: URL(string: "https://vaultkeep.invalid/")!) }
        // The proxy, and not the name, is what failed.
        #expect((error as? NSError)?.code == Int(CFNetworkErrors.cfErrorHTTPSProxyConnectionFailure.rawValue))
    }

    @Test func anEmptyVaultAsksNothing() async throws {
        let (_, checker) = try await start([])
        await check(checker)
        #expect(RangeStub.requests.isEmpty)
        #expect(checker.progress == nil && checker.checkedAt == nil)
        #expect(checker.findings?.total == 0)
    }
}
#endif
