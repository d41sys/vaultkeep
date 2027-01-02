#if os(macOS)
import Foundation
import LocalTransport
import Observation
import Synchronization
import VaultCore

/// What the user is asked to approve, worded for showing: control characters in it are escaped.
public struct ApprovalRequest: Equatable, Sendable {
    /// The path of the program that asks.
    public let program: String
    /// The path of the app it runs in, if it runs in one.
    public let app: String?
    /// What the app does if the user allows it.
    public let action: String
    /// Whether approving lets the whole terminal session in until the approval ends, or only this one command.
    public let coversSession: Bool
    /// Whether the command is one that the approval of a session does not cover.
    public let isAlwaysAsked: Bool

    init(_ caller: CallerIdentity, action: String, isAlwaysAsked: Bool = false) {
        program = TerminalText.escaped(caller.program)
        app = caller.app.map { TerminalText.escaped($0) }
        coversSession = !caller.session.isLaunchd && !isAlwaysAsked
        self.isAlwaysAsked = isAlwaysAsked
        self.action = action
    }

    static func listing(query: String?, url: String?, kind: ItemKind?, archived: Bool, search: String?) -> String {
        let items = switch kind ?? (url == nil ? nil : .login) {
        case .login?: "logins"
        case .note?: "secure notes"
        case .card?: "cards"
        case nil: "items"
        }
        var action = archived ? "List the \(items) in your archive" : "List your \(items)"
        if let search { action += " from the kept search \(quoted(search))" }
        if let query { action += " matching \(quoted(query))" }
        if let url { action += " for the website \(quoted(url))" }
        return action
    }

    static func checking(breaches: Bool) -> String {
        "List logins with a weak or repeated password or an unprotected website and cards that run out"
            + (breaches ? ", and ask haveibeenpwned.com about your passwords" : "")
    }

    static func showing(_ name: LoginName, reveal: Bool) -> String {
        let secrets = switch name.kind ?? .login {
        case .login: "its password and other secrets"
        case .note: "its text and other secrets"
        case .card: "its number and other secrets"
        }
        return "Show \(naming(name)), \(reveal ? "with \(secrets)" : "without its secrets")"
    }

    static func reading(_ field: LoginField, of name: LoginName) -> String {
        "Read the \(words(field, of: name.kind)) of \(naming(name))"
    }

    /// Names all of them, or says how many it does not name.
    static func giving(_ values: [NamedValue]) -> String {
        let shown = values.prefix(5).map { "the \(words($0.field, of: $0.item.kind)) of \(naming($0.item))" }
        let more = values.count - shown.count
        return "Give a command " + (shown + (more > 0 ? ["\(more) more"] : []))
            .formatted(.list(type: .and).locale(Locale(identifier: "en_GB")))
    }

    static func givingLogin(for urls: [String], username: String?) throws(CommandError) -> String {
        "Give a command the username and the password or token of your login for \(try websites(urls))"
            + (username.map { " with the username \(quoted($0))" } ?? "")
    }

    static func givingAccessKey(in name: LoginName) -> String { "Give a command the AWS access key in \(naming(name))" }

    static func copying(_ field: LoginField?, of name: LoginName) -> String {
        "Copy the \(words(field ?? .main(of: name.kind ?? .login), of: name.kind)) of \(naming(name)) to the clipboard"
    }

    static func adding(_ draft: CredentialDraft) throws(CommandError) -> String {
        var action = "Add the \(word(draft.kind)) \(quoted(draft.title))"
        if !draft.username.isEmpty { action += " with the username \(quoted(draft.username))" }
        // Where Chrome will offer the login.
        if !draft.urls.isEmpty { action += ", for the websites \(try websites(draft.urls))" }
        if !draft.customFields.isEmpty { action += ", with the \(try customFields(draft.customFields.map(\.name)))" }
        return action
    }

    static func editing(_ changes: LoginChanges, of name: LoginName) throws(CommandError) -> String {
        // The names of custom fields come last, and are only looked at for their number and length here.
        _ = try customFields((changes.custom ?? []).map(\.name))
        let fields = changes.fields.map { words($0, of: name.kind) }.formatted(.list(type: .and).locale(Locale(identifier: "en_GB")))
        let removed = changes.removedFields ?? []
        var action = fields.isEmpty ? "" : "Change the \(fields) of \(naming(name))"
        if !removed.isEmpty {
            action += (fields.isEmpty ? "Remove the " : ", and remove the ") + (try customFields(removed))
                + (fields.isEmpty ? " of \(naming(name))" : "")
        }
        // Where Chrome will offer the login from now on.
        let urls = (changes.urls ?? []).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !urls.isEmpty { action += ". New websites: \(try websites(urls))" }
        return action
    }

    /// Names every item. Refuses what would not leave the rest of the prompt on screen.
    static func moving(_ names: [LoginName], to place: ItemPlace) throws(CommandError) -> String {
        guard names.count <= 100 else { throw .tooManyItems }
        let items = names.map(naming).formatted(.list(type: .and).locale(Locale(identifier: "en_GB")))
        guard items.unicodeScalars.count <= 1000 else { throw .tooManyItems }
        return switch place {
        case .archive: "Put in the archive: \(items)"
        case .list: "Take out of the archive: \(items)"
        case .recentlyDeleted: "Delete: \(items)"
        }
    }

    /// Names them all. Refuses what would not leave the rest of the prompt on screen.
    private static func customFields(_ names: [String]) throws(CommandError) -> String {
        guard names.count <= 100 else { throw .tooManyFields }
        let shown = names.map { quoted($0) }.formatted(.list(type: .and).locale(Locale(identifier: "en_GB")))
        guard shown.unicodeScalars.count <= 1000 else { throw .tooManyFields }
        return "custom field\(names.count == 1 ? "" : "s") \(shown)"
    }

    private static func words(_ field: LoginField, of kind: ItemKind? = nil) -> String {
        switch field {
        case .title: "title"
        case .username: "username"
        case .password: "password"
        case .urls: "websites"
        case .notes: kind == .note ? "text" : "notes"
        case .tags: "tags"
        case .holder: "name"
        case .number: "number"
        case .expiry: "expiry date"
        case .code: "security code"
        case .pin: "PIN"
        case .totp: "one-time code"
        case .totpSecret: "one-time-code secret"
        case .custom(let field): "custom field \(quoted(field))"
        }
    }

    private static func word(_ kind: ItemKind) -> String {
        switch kind {
        case .login: "login"
        case .note: "secure note"
        case .card: "card"
        }
    }

    private static func naming(_ name: LoginName) -> String {
        var words = "the \(word(name.kind ?? .login)) \(quoted(name.login))"
        if let username = name.username { words += " with the username \(quoted(username))" }
        return words
    }

    /// Every address Chrome can offer the login on, as it compares them, so that no text can push one out of view.
    /// Refuses what would not leave the rest of the prompt on screen.
    private static func websites(_ urls: [String]) throws(CommandError) -> String {
        var origins: [String] = [], others = 0
        for url in urls {
            guard let origin = URLMatcher.site(url)?.origin else {
                others += 1
                continue
            }
            if !origins.contains(origin) { origins.append(origin) }
            // Far more than fit; no need to compare the rest.
            guard origins.count <= 100 else { throw .tooManyWebsites }
        }
        var parts = origins.map { quoted($0, limit: .max) }
        if others > 0 { parts.append(others == 1 ? "1 address that is no website" : "\(others) addresses that are no websites") }
        let shown = parts.joined(separator: ", ")
        guard shown.unicodeScalars.count <= 1000 else { throw .tooManyWebsites }
        return shown
    }

    /// Words the caller chose: short enough to leave the rest of the prompt in view, and unable to close the quotes
    /// around them.
    private static func quoted(_ text: String, limit: Int = 100) -> String {
        // Counted in scalars: one character can carry any number of combining marks.
        var shown = String(String.UnicodeScalarView(text.unicodeScalars.prefix(limit)))
        if shown.unicodeScalars.count < text.unicodeScalars.count { shown += "…" }
        // By scalar, so that a mark combined with a quote does not hide it.
        shown = TerminalText.escaped(shown).unicodeScalars.reduce(into: "") { result, scalar in
            // Also the dingbats that only look like quotation marks.
            if scalar.properties.isQuotationMark || (0x275B...0x2760).contains(scalar.value) {
                result += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return "“\(shown)”"
    }
}

/// An approval the user gave a terminal session, as Settings shows it.
public struct CommandGrant: Identifiable, Sendable {
    public let id = UUID()
    /// As in `ApprovalRequest`.
    public let program: String
    public let app: String?
    public let approvedAt = Date.now
    fileprivate let approved: ContinuousClock.Instant
    fileprivate var lastUsed: ContinuousClock.Instant
}

/// The one prompt that is open, and the requests that wait for its answer.
@MainActor
private final class Prompt {
    /// How it closed.
    enum Outcome {
        case allowed
        /// The user refused, or the system did not authenticate them.
        case refused
        case timedOut
        /// The last command that was waiting for it disconnected.
        case abandoned
        /// The app took it back: a lock, access turned off, or nothing left to approve.
        case withdrawn
    }

    /// One request that waits.
    final class Waiter: Sendable {
        let peer: LocalPeer
        /// Set at once when the client disconnects, so that an answer that comes in first does not count for it.
        let isGone = Atomic<Bool>(false)
        @MainActor private var outcome: Outcome?
        @MainActor private var continuation: CheckedContinuation<Outcome, Never>?

        init(_ peer: LocalPeer) { self.peer = peer }

        @MainActor func result() async -> Outcome {
            if let outcome { return outcome }
            return await withCheckedContinuation { continuation = $0 }
        }

        @MainActor func finish(_ outcome: Outcome) {
            guard self.outcome == nil else { return }
            self.outcome = outcome
            continuation?.resume(returning: outcome)
            continuation = nil
        }
    }

    let caller: CallerIdentity
    let request: ApprovalRequest
    let deadline: ContinuousClock.Instant
    var waiters: [Waiter] = []
    var timeout: Task<Void, Never>?
    var dismiss: (@MainActor () -> Void)?

    init(caller: CallerIdentity, request: ApprovalRequest, deadline: ContinuousClock.Instant) {
        self.caller = caller
        self.request = request
        self.deadline = deadline
    }

    var isAbandoned: Bool { waiters.allSatisfy { $0.isGone.load(ordering: .acquiring) } }
}

/// Answers the requests of the `vaultkeep` tool. It has nothing in common with the service for the browser: no
/// actions, clients or approvals.
///
/// Nothing a request does counts as user activity, so a script cannot keep the vault from locking itself. Only the
/// user approving does.
@MainActor
@Observable
public final class CommandService {
    /// A grant ends this long after the last request that needed it.
    public static let idleLimit: Duration = .seconds(10 * 60)
    /// And this long after the user approved, however much it is used.
    public static let ageLimit: Duration = .seconds(12 * 60 * 60)
    /// A prompt closes by itself after this long.
    public static let promptLimit: Duration = .seconds(60)
    /// How long no prompt opens after one was refused or ignored.
    public static let pauseLength: Duration = .seconds(60)
    /// Two abandoned prompts closer together than this start a pause.
    public static let abandonmentWindow: Duration = .seconds(60)
    /// How many requests may wait for one prompt. Each holds a connection, and there must be some left for `lock`
    /// and for approved sessions.
    public static let maxWaiting = LocalSocketServer.maxConnections / 2

    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let identify: @MainActor (LocalPeer) -> CallerIdentity?
    /// Shows the question, and calls `answer` when the user has decided. Returns what takes it down again.
    @ObservationIgnored private let approve: Approve
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant
    /// Returns once the time has come, or when its task is cancelled.
    @ObservationIgnored private let sleep: @MainActor (ContinuousClock.Instant) async -> Void
    @ObservationIgnored private let codesElsewhere: @MainActor () -> Set<UUID>
    @ObservationIgnored private let keptSearches: @MainActor () -> [KeptSearch]
    @ObservationIgnored private let configure: @Sendable (URLSessionConfiguration) -> Void
    @ObservationIgnored private var prompt: Prompt?
    /// Counts `endAllGrants()`, so that a request can tell that one happened while it waited.
    @ObservationIgnored private var endings = 0
    @ObservationIgnored private var lastAbandonment: ContinuousClock.Instant?
    private var pause: (ends: ContinuousClock.Instant, date: Date)?
    private var grants: [CallerIdentity.Session: CommandGrant] = [:]

    public typealias Approve = @MainActor (
        _ request: ApprovalRequest, _ answer: @escaping @MainActor (Bool) -> Void
    ) -> @MainActor () -> Void

    public init(session: VaultSession, identify: @escaping @MainActor (LocalPeer) -> CallerIdentity?,
                approve: @escaping Approve,
                now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
                sleep: @escaping @MainActor (ContinuousClock.Instant) async -> Void = {
                    try? await Task.sleep(until: $0, clock: .continuous)
                },
                codesElsewhere: @escaping @MainActor () -> Set<UUID> = { [] },
                keptSearches: @escaping @MainActor () -> [KeptSearch] = { [] },
                configure: @escaping @Sendable (URLSessionConfiguration) -> Void = { _ in }) {
        self.session = session
        self.identify = identify
        self.approve = approve
        self.now = now
        self.sleep = sleep
        self.codesElsewhere = codesElsewhere
        self.keptSearches = keptSearches
        self.configure = configure
        session.onLock { [weak self] in self?.endAllGrants() }
    }

    /// One request as it came over the socket, and the reply to send back.
    public func handle(_ message: Data, from peer: LocalPeer) async -> Data {
        CommandProtocol.encode(await response(to: message, from: peer))
    }

    // MARK: Grants

    public var activeGrants: [CommandGrant] {
        let now = now()
        return grants.values.filter { !Self.hasEnded($0, now) }.sorted { $0.approved < $1.approved }
    }

    /// Forgets the grants and the pause that time has ended, so that what shows them updates.
    public func dropExpired() {
        let now = now()
        let live = grants.filter { !Self.hasEnded($0.value, now) }
        if live.count != grants.count { grants = live }
        if let pause, pause.ends <= now { self.pause = nil }
    }

    public func revoke(_ id: CommandGrant.ID) {
        grants = grants.filter { $0.value.id != id }
    }

    /// Ends every grant, and takes down the prompt, whose answer then grants nothing.
    public func endAllGrants() {
        endings += 1
        if let prompt { close(prompt, .withdrawn) }
        if !grants.isEmpty { grants = [:] }
    }

    // MARK: Pause

    /// Until when no prompt opens, if that is so now.
    public var pausedUntil: Date? {
        guard let pause, pause.ends > now() else { return nil }
        return pause.date
    }

    /// The user lets programs ask again.
    public func endPause() {
        pause = nil
        lastAbandonment = nil
    }

    private func startPause() {
        let length = Self.pauseLength
        pause = (now().advanced(by: length), Date.now.addingTimeInterval(TimeInterval(length.components.seconds)))
        lastAbandonment = nil
    }

    private static func hasEnded(_ grant: CommandGrant, _ now: ContinuousClock.Instant) -> Bool {
        grant.lastUsed.duration(to: now) >= idleLimit || grant.approved.duration(to: now) >= ageLimit
    }

    /// Returns if the caller may read the vault, after asking the user if need be. With `always` the user is asked about
    /// this very request: no approval counts for it that was given for anything else, and theirs counts for nothing else.
    private func authorize(_ action: @autoclosure () throws(CommandError) -> String, always: Bool = false,
                           from peer: LocalPeer) async throws(CommandError) {
        // A locked vault is never a reason to ask for anything.
        try requireUnlocked()
        guard let caller = identify(peer) else { throw .unidentifiedCaller }
        if !always, renewGrant(of: caller.session) { return }
        let action = try action()

        // Only a terminal session of its own waits for the question that is open: what launchd started is not one
        // program, and each of those asks for itself.
        if let prompt, prompt.caller.session != caller.session || !prompt.request.coversSession || always
            || prompt.waiters.count >= Self.maxWaiting { throw .approvalOpen }
        if prompt == nil, pausedUntil != nil { throw .paused }
        // Gone before it could be asked for.
        if Task.isCancelled { throw .refused }

        let waiter = Prompt.Waiter(peer)
        let endingsBefore = endings
        if let prompt {
            prompt.waiters.append(waiter)
        } else {
            open(ApprovalRequest(caller, action: action, isAlwaysAsked: always), for: caller, with: waiter)
        }
        let outcome = await withTaskCancellationHandler {
            await peer.notify(CommandProtocol.encode(CommandResponse.waitingForApproval))
            return await waiter.result()
        } onCancel: {
            waiter.isGone.store(true, ordering: .releasing)
            Task { @MainActor [weak self] in self?.leave(waiter) }
        }

        // Everything is read again: meanwhile the vault may have locked, access been turned off, the approval been
        // revoked, or the caller or its session gone.
        try requireUnlocked()
        if outcome == .timedOut { throw .approvalTimedOut }
        guard outcome == .allowed, endings == endingsBefore, identify(peer)?.session == caller.session
        else { throw .refused }
        // Everything started from the Dock or Finder shares launchd's session, so an approval there is for this
        // request only, and there is no grant to read.
        guard always || caller.session.isLaunchd || renewGrant(of: caller.session) else { throw .refused }
    }

    private func renewGrant(of session: CallerIdentity.Session) -> Bool {
        let now = now()
        guard let grant = grants[session], !Self.hasEnded(grant, now) else { return false }
        grants[session]?.lastUsed = now
        return true
    }

    // MARK: Prompt

    /// How many requests wait for the prompt's answer.
    var waiting: Int { prompt?.waiters.count ?? 0 }

    private func open(_ request: ApprovalRequest, for caller: CallerIdentity, with waiter: Prompt.Waiter) {
        let prompt = Prompt(caller: caller, request: request, deadline: now().advanced(by: Self.promptLimit))
        prompt.waiters = [waiter]
        self.prompt = prompt
        prompt.dismiss = approve(request) { [weak self] allowed in self?.answered(prompt, allowed: allowed) }
        prompt.timeout = Task { [weak self, sleep] in
            await sleep(prompt.deadline)
            if !Task.isCancelled { self?.close(prompt, .timedOut) }
        }
    }

    /// The user's answer, which counts only if the prompt is still open for someone.
    private func answered(_ prompt: Prompt, allowed: Bool) {
        guard prompt === self.prompt else { return }
        let outcome: Prompt.Outcome = if session.vault == nil {
            .withdrawn
        } else if prompt.isAbandoned {
            .abandoned
        } else if now() >= prompt.deadline {
            .timedOut
        } else if !allowed {
            .refused
        } else if prompt.waiters.contains(where: {
            !$0.isGone.load(ordering: .acquiring) && identify($0.peer)?.session == prompt.caller.session
        }) {
            .allowed
        } else {
            .withdrawn
        }
        close(prompt, outcome)
    }

    private func leave(_ waiter: Prompt.Waiter) {
        guard let prompt, prompt.waiters.contains(where: { $0 === waiter }) else { return }
        if prompt.isAbandoned {
            close(prompt, .abandoned)
        } else {
            // Its connection is not held for an answer nobody will read.
            prompt.waiters.removeAll { $0 === waiter }
            waiter.finish(.abandoned)
        }
    }

    /// The one end of a prompt, whatever brought it about. Later answers, timeouts and disconnects find it gone.
    private func close(_ prompt: Prompt, _ outcome: Prompt.Outcome) {
        guard prompt === self.prompt else { return }
        self.prompt = nil
        prompt.timeout?.cancel()
        prompt.dismiss?()

        switch outcome {
        case .allowed:
            session.noteActivity()
            // Made here, in the same turn as the answer, so that a lock that follows ends it.
            if prompt.request.coversSession {
                let instant = now()
                grants[prompt.caller.session] = CommandGrant(
                    program: prompt.request.program, app: prompt.request.app, approved: instant, lastUsed: instant)
            }
        case .refused, .timedOut:
            startPause()
        case .abandoned:
            // Counted over all sessions: a program can start a new one for every attempt.
            let now = now()
            if let lastAbandonment, lastAbandonment.duration(to: now) < Self.abandonmentWindow {
                startPause()
            } else {
                lastAbandonment = now
            }
        case .withdrawn:
            break
        }
        for waiter in prompt.waiters { waiter.finish(outcome) }
    }

    private func requireUnlocked() throws(CommandError) {
        switch session.state {
        case .unlocked: return
        case .noVault: throw .noVault
        case .locked: throw .vaultLocked
        case .recovery: throw .needsRecovery
        case .unreachable: throw .unreachable
        }
    }

    // MARK: Requests

    private func response(to message: Data, from peer: LocalPeer) async -> CommandResponse {
        do {
            let request = try CommandProtocol.decode(CommandRequest.self, from: message)
            switch request {
            case .status:
                return .status(status(for: peer))
            case .lock:
                return lock()
            case .list(let query, let url, let kind, let archived, let search):
                // Before the name is looked up: whether there is such a search is for who may read the vault.
                try await authorize(ApprovalRequest.listing(query: query, url: url, kind: kind, archived: archived,
                                                            search: search), from: peer)
                return try read(request, keptSearches: search == nil ? [] : keptSearches())
            case .get(let name, let reveal):
                try await authorize(ApprovalRequest.showing(titled(name), reveal: reveal), from: peer)
                return try read(request)
            case .field(let name, let field):
                try await authorize(ApprovalRequest.reading(field, of: titled(name, forValue: true)), from: peer)
                return try read(request)
            case .values(let values):
                let named = values.map { NamedValue(titled($0.item, forValue: true), $0.field) }
                try await authorize(ApprovalRequest.giving(named), from: peer)
                return try read(request)
            case .loginSecret(let urls, let username):
                try await authorize(ApprovalRequest.givingLogin(for: urls, username: username), from: peer)
                return try read(request)
            case .accessKey(let name):
                try await authorize(ApprovalRequest.givingAccessKey(in: titled(name)), from: peer)
                return try read(request)
            case .totp(let name):
                try await authorize(ApprovalRequest.reading(.totp, of: titled(name, onlyLogins: true)), from: peer)
                return try read(request)
            case .copy(let name, let field):
                try await authorize(ApprovalRequest.copying(field, of: titled(name, forValue: true)), from: peer)
                return try copy(field, of: name)
            case .add(let changes, let kind, let allowDuplicate, let needsNewTitle):
                guard changes.fit(kind) else { throw CommandError.badRequest }
                // Before the user is asked: it needs nothing from the vault.
                let draft = try changes.applied(to: CredentialDraft(kind: kind))
                try await authorize(ApprovalRequest.adding(draft), from: peer)
                return try add(draft, allowDuplicate: allowDuplicate, needsNewTitle: needsNewTitle)
            case .edit(let name, let changes):
                guard changes.fit(name.kind ?? .login) else { throw CommandError.badRequest }
                let shown = titled(name, onlyLogins: name.kind ?? .login == .login)
                try await authorize(ApprovalRequest.editing(changes, of: shown), from: peer)
                return try edit(name, changes)
            case .move(let names, let place):
                return try await move(names, to: place, from: peer)
            case .check(let breaches):
                try await authorize(ApprovalRequest.checking(breaches: breaches), from: peer)
                return try await check(breaches: breaches)
            }
        } catch let error as CommandError {
            return .failed(error)
        } catch {
            return .failed(.badRequest)
        }
    }

    /// `name` as the prompt shows it, with the kind of what it means: an identifier says nothing to the user, so the
    /// item's title and username stand for it.
    private func titled(_ name: LoginName, onlyLogins: Bool = false, forValue: Bool = false) -> LoginName {
        var shown = name
        if onlyLogins { shown.kind = .login }
        guard let vault = session.vault else { return shown }
        guard let id = UUID(uuidString: name.login), let item = vault[id], !onlyLogins || item.kind == .login,
              !item.title.value.isEmpty
        else {
            shown.kind = (try? vault.item(shown, forValue: forValue))?.kind ?? shown.kind
            return shown
        }
        // With its username, which tells apart logins that share a title.
        return LoginName(item.title.value, username: item.username.value.isEmpty ? name.username : item.username.value,
                         kind: item.kind)
    }

    private func read(_ request: CommandRequest, keptSearches: [KeptSearch] = []) throws(CommandError) -> CommandResponse {
        guard let vault = session.vault else { throw .vaultLocked }
        return try vault.answer(request, keptSearches: keptSearches)
    }

    /// Not user activity, unlike a copy button: a script must not keep the vault open this way.
    private func copy(_ field: LoginField?, of name: LoginName) throws(CommandError) -> CommandResponse {
        guard let vault = session.vault else { throw .vaultLocked }
        // A list is copied as `get --field` prints it, one value per line.
        let item = try vault.item(name, forValue: true)
        let value = try item.values(of: field ?? .main(of: item.kind)).joined(separator: "\n")
        guard session.clipboard.copy(value) else { throw .copyFailed }
        return .copied
    }

    // Writes change the vault themselves and save it: the session's `add` and `update` count as use of the app. Nothing
    // here waits, so no lock or other change comes between reading the vault and saving it.

    private func add(_ draft: CredentialDraft, allowDuplicate: Bool, needsNewTitle: Bool) throws(CommandError) -> CommandResponse {
        guard let vault = session.vault else { throw .vaultLocked }
        if needsNewTitle {
            let named = vault.credentials.filter { $0.title.value.caseInsensitiveCompare(draft.title) == .orderedSame }
            guard named.isEmpty else { throw .titleTaken(named.map(CommandLogin.init)) }
        }
        let duplicates = allowDuplicate ? [] : vault.duplicates(of: draft)
        guard duplicates.isEmpty else {
            // The login may be one whose save failed: it must not pass for saved.
            try save()
            throw .duplicate(duplicates.map(CommandLogin.init))
        }
        let id = vault.add(draft).id
        try save()
        return .saved(id, changed: true)
    }

    private func edit(_ name: LoginName, _ changes: LoginChanges) throws(CommandError) -> CommandResponse {
        guard let vault = session.vault else { throw .vaultLocked }
        // Looked up only now: meanwhile it may have been changed or deleted.
        let login = if let kind = name.kind, kind != .login { try vault.item(name) } else { try vault.credentials.login(name) }
        let saved = CredentialDraft(login)
        let draft = try changes.applied(to: saved)
        let changed = draft.differs(from: saved)
        if changed {
            // It cannot be gone: it was just found.
            guard (try? vault.update(login.id, to: draft)) != nil else { throw .noSuchLogin }
        }
        // Also with nothing new: an earlier save of these values may have failed.
        try save()
        return .saved(login.id, changed: changed)
    }

    private func move(_ names: [LoginName], to place: ItemPlace, from peer: LocalPeer) async throws(CommandError) -> CommandResponse {
        guard !names.isEmpty else { throw .badRequest }
        try requireUnlocked()
        let found = items(names, toMoveTo: place)
        let isAlwaysAsked = place == .recentlyDeleted
        // Who may read the vault can know at once that a name is wrong. Others are told nothing before the user agrees.
        if isAlwaysAsked, hasGrant(peer), case .failure(let response) = found { return response }
        try await authorize(ApprovalRequest.moving(shown(names, found), to: place), always: isAlwaysAsked, from: peer)
        // Looked up again: meanwhile they may have been changed or deleted, and a name may mean another item.
        switch items(names, toMoveTo: place) {
        case .failure(let response): return response
        case .items(let items):
            let ids = items.map(\.id)
            guard case .items(let asked) = found, asked.map(\.id) == ids else { throw .refused }
            guard let vault = session.vault else { throw .vaultLocked }
            let edits = ItemEdits(place == .recentlyDeleted ? .setDeleted(true) : .setArchived(place == .archive), of: ids)
            let changed = Set(vault.effective(edits).ids)
            vault.apply(LoginBatch(edits: edits))
            try save()
            return .moved(ids.map { MovedItem(id: $0, changed: changed.contains($0)) })
        }
    }

    private func check(breaches: Bool) async throws(CommandError) -> CommandResponse {
        guard let vault = session.vault else { throw .vaultLocked }
        guard breaches else { return .checked(CheckReport(vault.credentials, items: vault.items, codesElsewhere: codesElsewhere())) }
        let counts = try await CheckReport.breaches(of: vault.credentials, configure: configure)
        // It may have been locked meanwhile, or a password changed, which then has no answer.
        guard let vault = session.vault else { throw .vaultLocked }
        return .checked(CheckReport(vault.credentials, items: vault.items, counts: counts, codesElsewhere: codesElsewhere()))
    }

    private enum Found {
        case items([Credential])
        /// The answer for the first name that does not mean one item.
        case failure(CommandResponse)
    }

    /// Every item that `names` mean, once.
    private func items(_ names: [LoginName], toMoveTo place: ItemPlace) -> Found {
        guard let vault = session.vault else { return .failure(.failed(.vaultLocked)) }
        var items: [Credential] = [], ids = Set<UUID>()
        for (index, name) in names.enumerated() {
            do {
                let item = try vault.item(name, toMoveTo: place)
                if ids.insert(item.id).inserted { items.append(item) }
            } catch {
                return .failure(.valueFailed(index, error))
            }
        }
        return .items(items)
    }

    /// What the prompt calls them: as they are in the vault, or as they were named if one of them was not found.
    private func shown(_ names: [LoginName], _ found: Found) -> [LoginName] {
        guard case .items(let items) = found else { return names }
        return items.map {
            LoginName($0.title.value.isEmpty ? $0.id.uuidString : $0.title.value,
                      username: $0.username.value.isEmpty ? nil : $0.username.value, kind: $0.kind)
        }
    }

    private func save() throws(CommandError) {
        do { try session.saveUnsavedChanges() } catch { throw .saveFailed }
    }

    private func status(for peer: LocalPeer) -> CommandStatus {
        let vault: CommandStatus.Vault = switch session.state {
        case .noVault: .noVault
        // There is a vault, and it is not open.
        case .locked, .recovery: .locked
        case .unlocked: .unlocked
        case .unreachable: .unreachable
        }
        return CommandStatus(vault: vault, grant: hasGrant(peer))
    }

    private func hasGrant(_ peer: LocalPeer) -> Bool {
        guard let grant = identify(peer).flatMap({ grants[$0.session] }) else { return false }
        return !Self.hasEnded(grant, now())
    }

    private func lock() -> CommandResponse {
        do {
            try session.lockAfterSaving()
            return .locked
        } catch {
            return .failed(.notSaved)
        }
    }
}
#endif
