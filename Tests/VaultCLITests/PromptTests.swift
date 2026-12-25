import Foundation
import LocalTransport
import Testing
import VaultCore
@testable import VaultPlatform

#if DEBUG
/// Waits until something another task or process brings about.
@MainActor
private func until(_ condition: () -> Bool) async throws {
    while !condition() { try await Task.sleep(for: .milliseconds(5)) }
}

/// Starts a command, and ends it as Ctrl-C does once its prompt is up.
@MainActor
private func abandonAPrompt(of app: RunningApp, session: pid_t) async throws {
    app.caller = RunningApp.terminal(session)
    let command = try await app.startCommand("list")
    _ = try await app.prompt()
    command.cancel()
    _ = try? await command.value
    try await until { app.commands.pendingApproval == nil }
}

/// Whether a command from a session that has no approval gets to ask. The user refuses it.
@MainActor
private func canAsk(_ app: RunningApp, session: pid_t = 9000) async throws -> Bool {
    app.caller = RunningApp.terminal(session)
    app.user = .refuses
    let result = try await app.vaultkeep("list")
    #expect(result.exitCode == 12)
    #expect(result.text == "")
    app.user = .ignores
    return result.errorText.contains("Waiting for approval")
}

/// A request handed to the service itself, for what has to happen within one turn of the main actor.
@MainActor
private func request(_ service: CommandService) -> Task<CommandResponse, Error> {
    Task {
        let reply = await service.handle(CommandProtocol.encode(CommandRequest.list(query: nil, url: nil)),
                                         from: LocalPeer(pid: getpid(), auditToken: audit_token_t()))
        return try CommandProtocol.decode(CommandResponse.self, from: reply)
    }
}

/// A service of its own on the app's vault, whose prompt the test answers by hand.
@MainActor
private final class BareService {
    var answers: [@MainActor (Bool) -> Void] = []
    var elapsed: Duration = .zero
    var caller = RunningApp.terminal(1000)
    private let start = ContinuousClock.now
    private(set) var service: CommandService!

    init(_ app: RunningApp) {
        service = CommandService(
            session: app.session, identify: { [unowned self] _ in caller },
            approve: { [unowned self] _, answer in
                answers.append(answer)
                return {}
            },
            now: { [unowned self] in start + elapsed },
            // The timer never fires, as after a sleep of the Mac when it is late.
            sleep: { _ in for await _ in AsyncStream<Void>.makeStream().stream {} })
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct PromptTests {
    enum End: CaseIterable {
        case allowed, refused, authenticationCancelled, authenticationFailed, timedOut, clientsGone, locked, accessOff

        var pauses: Bool {
            switch self {
            case .refused, .authenticationCancelled, .authenticationFailed, .timedOut: true
            case .allowed, .clientsGone, .locked, .accessOff: false
            }
        }

        /// What each command that waited exits with. Nil if the user ended it.
        var exitCode: Int32? {
            switch self {
            case .allowed: 0
            case .refused, .authenticationCancelled, .authenticationFailed, .timedOut: 12
            case .clientsGone: nil
            case .locked: 11
            case .accessOff: 10
            }
        }
    }

    @Test(arguments: End.allCases) func everyWayAPromptEnds(_ end: End) async throws {
        let app = try await appWithLogins()
        let first = try await app.startCommand("list")
        let prompt = try await app.prompt()
        let second = try await app.startCommand("list")
        // The second waits for the first one's answer.
        #expect(app.commands.pendingApproval?.id == prompt.id)
        #expect(app.commands.service.waiting == 2)

        switch end {
        case .allowed: app.commands.answer(prompt.id, allow: true)
        case .refused: app.commands.answer(prompt.id, allow: false)
        case .authenticationCancelled:
            app.system.behaviour = .fails(.userCancel)
            app.commands.answer(prompt.id, allow: true)
        case .authenticationFailed:
            app.system.behaviour = .fails(.authenticationFailed)
            app.commands.answer(prompt.id, allow: true)
        case .timedOut:
            app.wait(.seconds(59))
            try await Task.sleep(for: .milliseconds(50))
            #expect(app.commands.pendingApproval?.id == prompt.id)
            app.wait(.seconds(1))
        case .clientsGone:
            first.cancel()
            second.cancel()
        case .locked: app.session.lock()
        case .accessOff: app.commands.isAccessEnabled = false
        }

        for command in [first, second] {
            guard let exitCode = end.exitCode else {
                _ = try? await command.value
                continue
            }
            let result = try await command.value
            #expect(result.exitCode == exitCode)
            // Turning access off can close the socket before the line is sent.
            if end != .accessOff { #expect(result.errorText.contains("Waiting for approval")) }
            #expect(result.text.isEmpty == (end != .allowed))
        }
        try await until { app.commands.pendingApproval == nil }
        // An answer that comes late.
        app.commands.answer(prompt.id, allow: true)
        #expect(app.commands.grants.count == (end == .allowed ? 1 : 0))
        #expect((app.commands.pausedUntil != nil) == end.pauses)
        #expect(app.system.dialogs <= 1)

        if end == .locked { try await app.session.unlock(password: RunningApp.password) }
        if end == .accessOff { app.turnOnAccess() }
        app.system.behaviour = .confirms
        #expect(try await canAsk(app) == !end.pauses)
    }

    @Test(arguments: [End.timedOut, .clientsGone, .locked, .accessOff])
    func aPromptThatClosesTakesTheSystemsDialogDown(_ end: End) async throws {
        let app = try await appWithLogins()
        app.system.behaviour = .staysOpen
        let command = try await app.startCommand("list")
        let prompt = try await app.prompt()
        app.commands.answer(prompt.id, allow: true)
        try await until { app.system.dialogs == 1 }

        switch end {
        case .timedOut: app.wait(.seconds(60))
        case .clientsGone: command.cancel()
        case .locked: app.session.lock()
        default: app.commands.isAccessEnabled = false
        }
        _ = try? await command.value
        try await until { app.system.dismissed == 1 }

        #expect(app.commands.pendingApproval == nil)
        #expect(app.commands.grants.isEmpty)
        #expect((app.commands.pausedUntil != nil) == end.pauses)
    }

    @Test func aCommandThatLeavesDoesNotCloseThePromptOthersWaitFor() async throws {
        let app = try await appWithLogins()
        let first = try await app.startCommand("list")
        let prompt = try await app.prompt()
        let second = try await app.startCommand("list")

        // The one whose request the prompt shows.
        first.cancel()
        _ = try? await first.value
        try await until { app.commands.service.waiting == 1 }
        #expect(app.commands.pendingApproval?.id == prompt.id)
        app.commands.answer(prompt.id, allow: true)

        #expect(try await second.value.exitCode == 0)
        #expect(app.commands.grants.count == 1)
    }

    /// Each waiting command holds one of the socket's few connections.
    @Test func waitingCommandsLeaveRoomForOthers() async throws {
        let app = try await appWithLogins()
        app.user = .allows
        app.caller = RunningApp.terminal(2000)
        #expect(try await app.vaultkeep("list").exitCode == 0)

        app.user = .ignores
        app.caller = RunningApp.terminal(1000)
        var waiting: [Task<CLIResult, Error>] = []
        for _ in 1...CommandService.maxWaiting { waiting.append(try await app.startCommand("list")) }
        let oneMore = try await app.vaultkeep("list")
        #expect(oneMore.exitCode == 12)
        #expect(!oneMore.errorText.contains("Waiting"))
        app.caller = RunningApp.terminal(3000)
        #expect(try await app.vaultkeep("list").exitCode == 12)
        app.caller = RunningApp.terminal(2000)
        #expect(try await app.vaultkeep("list").exitCode == 0)
        #expect(try await app.vaultkeep("lock").exitCode == 0)

        for command in waiting { #expect(try await command.value.exitCode == 11) }
    }

    @Test func aPauseLastsAMinuteWhateverSessionAsks() async throws {
        let app = try await appWithLogins()
        app.user = .refuses
        #expect(try await app.vaultkeep("list").exitCode == 12)

        for session: pid_t in [1000, 2000, 1] {
            app.wait(.seconds(19))
            #expect(try await !canAsk(app, session: session))
        }
        // 57 seconds so far. Requests refused because of the pause did not make it longer.
        app.wait(.seconds(3))
        #expect(app.commands.pausedUntil == nil)
        #expect(try await canAsk(app, session: 2000))
    }

    @Test func approvedSessionsKeepWorkingAndSettingsCanEndThePause() async throws {
        let app = try await appWithLogins()
        app.user = .allows
        #expect(try await app.vaultkeep("list").exitCode == 0)
        #expect(try await canAsk(app, session: 2000))

        app.caller = RunningApp.terminal(1000)
        #expect(try await app.vaultkeep("list").exitCode == 0)
        app.caller = RunningApp.terminal(2000)
        let paused = try await app.vaultkeep("list")
        #expect(paused.exitCode == 12)
        #expect(paused.errorText.contains("Settings"))

        app.commands.endPause()
        #expect(app.commands.pausedUntil == nil)
        #expect(try await canAsk(app, session: 2000))
    }

    @Test func aLockedVaultSaysSoDuringAPause() async throws {
        let app = try await appWithLogins()
        #expect(try await canAsk(app))

        app.session.lock()

        #expect(try await app.vaultkeep("list").exitCode == 11)
    }

    @Test(arguments: [(59, false), (60, true)])
    func twoAbandonedPromptsWithinAMinuteStartAPause(apart: Int, canStillAsk: Bool) async throws {
        let app = try await appWithLogins()
        try await abandonAPrompt(of: app, session: 1000)
        #expect(app.commands.pausedUntil == nil)

        app.wait(.seconds(apart))
        try await abandonAPrompt(of: app, session: 2000)

        #expect(try await canAsk(app) == canStillAsk)
    }

    @Test func endingThePauseForgetsTheAbandonedPrompts() async throws {
        let app = try await appWithLogins()
        try await abandonAPrompt(of: app, session: 1000)
        try await abandonAPrompt(of: app, session: 2000)
        app.commands.endPause()

        try await abandonAPrompt(of: app, session: 3000)

        #expect(app.commands.pausedUntil == nil)
    }

    @Test func automaticRefusalsDoNotCountTowardsAPause() async throws {
        let app = try await appWithLogins()
        let command = try await app.startCommand("list")
        _ = try await app.prompt()
        for session: pid_t in [2000, 3000] {
            app.caller = RunningApp.terminal(session)
            let other = try await app.vaultkeep("list")
            #expect(other.exitCode == 12)
            #expect(!other.errorText.contains("Waiting"))
        }
        app.caller = nil
        #expect(try await app.vaultkeep("list").exitCode == 12)
        command.cancel()
        _ = try? await command.value
        try await until { app.commands.pendingApproval == nil }

        #expect(app.commands.pausedUntil == nil)
    }

    @Test func aSecondProgramStartedByLaunchdDoesNotWaitAndIsAskedForItself() async throws {
        let app = try await appWithLogins()
        app.caller = RunningApp.terminal(1)
        let first = try await app.startCommand("list")
        let prompt = try await app.prompt()

        let second = try await app.vaultkeep("list")
        #expect(second.exitCode == 12)
        #expect(second.text == "")
        #expect(!second.errorText.contains("Waiting"))

        app.commands.answer(prompt.id, allow: true)
        #expect(try await first.value.exitCode == 0)
        #expect(app.commands.grants.isEmpty)
        #expect(app.commands.pausedUntil == nil)
        #expect(try await canAsk(app, session: 1))
    }

    // MARK: Within one turn

    @Test(arguments: [(false, true), (false, false), (true, true), (true, false)])
    func anAnswerInTheSameTurnAsALock(lockFirst: Bool, allow: Bool) async throws {
        let app = try await appWithLogins()
        let command = try await app.startCommand("list")
        let prompt = try await app.prompt()

        if lockFirst { app.session.lock() }
        app.commands.answer(prompt.id, allow: allow)
        if !lockFirst { app.session.lock() }

        #expect(try await command.value.exitCode == 11)
        #expect(app.commands.grants.isEmpty)
        // The user's refusal counts if it came before the lock took the prompt away.
        #expect((app.commands.pausedUntil != nil) == (!lockFirst && !allow))
    }

    /// What a lock or turning access off do, without the vault staying locked for the request to notice.
    @Test(arguments: [pid_t(1000), 1])
    func anEndingAfterTheApprovalStillStopsTheRequest(session: pid_t) async throws {
        let app = try await appWithLogins()
        let bare = BareService(app)
        bare.caller = RunningApp.terminal(session)
        let reply = request(bare.service)
        try await until { !bare.answers.isEmpty }

        bare.answers[0](true)
        bare.service.endAllGrants()

        #expect(try await reply.value == .failed(.refused))
        #expect(bare.service.activeGrants.isEmpty)
    }

    @Test func anApprovalRevokedBeforeTheRequestRunsOnGivesNothing() async throws {
        let app = try await appWithLogins()
        let bare = BareService(app)
        let reply = request(bare.service)
        try await until { !bare.answers.isEmpty }

        bare.answers[0](true)
        bare.service.revoke(try #require(bare.service.activeGrants.first).id)

        #expect(try await reply.value == .failed(.refused))
    }

    @Test func anAnswerAfterTheClientLeftCreatesNoGrant() async throws {
        let app = try await appWithLogins()
        let bare = BareService(app)
        let reply = request(bare.service)
        try await until { !bare.answers.isEmpty }

        // The service has not yet run anything for the disconnect.
        reply.cancel()
        bare.answers[0](true)

        #expect(try await reply.value == .failed(.refused))
        #expect(bare.service.activeGrants.isEmpty)
    }

    @Test func anAnswerAfterTheMinuteCreatesNoGrantEvenIfTheTimerIsLate() async throws {
        let app = try await appWithLogins()
        let bare = BareService(app)
        let reply = request(bare.service)
        try await until { !bare.answers.isEmpty }

        bare.elapsed = .seconds(60)
        bare.answers[0](true)

        #expect(try await reply.value == .failed(.approvalTimedOut))
        #expect(bare.service.activeGrants.isEmpty)
        #expect(bare.service.pausedUntil != nil)
    }

    @Test(arguments: [false, true]) func thePauseEndsInSettingsAsARequestArrives(endedFirst: Bool) async throws {
        let app = try await appWithLogins()
        let bare = BareService(app)
        let refused = request(bare.service)
        try await until { !bare.answers.isEmpty }
        bare.answers[0](false)
        #expect(try await refused.value == .failed(.refused))

        // The request is on its way; which of the two the main actor takes first decides.
        let arriving = request(bare.service)
        if endedFirst {
            bare.service.endPause()
            try await until { bare.answers.count == 2 }
            bare.answers[1](true)
            guard case .logins = try await arriving.value else {
                Issue.record("Not listed")
                return
            }
        } else {
            #expect(try await arriving.value == .failed(.paused))
            bare.service.endPause()
            #expect(bare.answers.count == 1)
            #expect(bare.service.activeGrants.isEmpty)
        }
    }
}
#endif
