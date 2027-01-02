import Foundation
import Observation
import VaultCore

/// The set-up link the user clicked, until it is used, cancelled or ten minutes old. It is kept in memory and nowhere
/// else, and nothing of it is logged or put into an error.
@MainActor
@Observable
public final class CodeLinkRequests {
    public struct Pending: Identifiable, Equatable, Sendable {
        public let id = UUID()
        /// The code of the link, or why it sets up none.
        public let content: Result<CodeSetup, CodeSetup.Refusal>
    }

    public enum Outcome: Equatable, Sendable {
        /// The login has the code. If the file could not be written, only in memory so far.
        case saved(UUID, isOnDisk: Bool)
        /// The login has another code, `over`, and the user has not agreed to lose it.
        case asksToReplace(over: String)
        /// The link was used, cancelled or dropped meanwhile.
        case gone
    }

    public private(set) var pending: Pending?
    /// Counts the links clicked while one was open, so the UI can bring its window forward.
    public private(set) var askedAgainCount = 0
    /// The vault locked while the link was open: its window stays closed until the next unlock.
    private var isSetAside = false
    private(set) var expiry: Task<Void, Never>?
    private let session: VaultSession
    private let lifetime: Duration

    public init(session: VaultSession, lifetime: Duration = .seconds(600)) {
        self.session = session
        self.lifetime = lifetime
        session.onLock { [weak self] in
            if self?.pending != nil { self?.isSetAside = true }
        }
    }

    /// Whether the window for the link is to be open.
    public var showsWindow: Bool { pending != nil && (!isSetAside || session.vault != nil) }

    /// Takes a link the system handed over. Another one is ignored while a code is open: a page cannot swap what the user
    /// is about to confirm. The click does bring the window back.
    public func receive(_ url: URL) {
        guard url.scheme?.lowercased() == "otpauth" else { return }
        isSetAside = false
        if let pending {
            askedAgainCount += 1
            // A link that sets up no code makes room for the next.
            guard case .failure = pending.content else { return }
            drop()
        }
        pending = Pending(content: Result { () throws(CodeSetup.Refusal) in try CodeSetup(url.absoluteString) })
        expiry = Task { [weak self, lifetime] in
            try? await Task.sleep(for: lifetime)
            if !Task.isCancelled { self?.drop() }
        }
    }

    public func cancel(_ id: Pending.ID) {
        if pending?.id == id { drop() }
    }

    /// Puts the code into `login`. `agreed` is the code of the login the user agreed to lose.
    public func add(_ id: Pending.ID, to login: UUID, replacing agreed: String? = nil) throws -> Outcome {
        guard let code = code(of: id) else { return .gone }
        guard let vault = session.vault else { throw VaultSession.SessionError.locked }
        guard let saved = vault[login] else { throw VaultError.unknownRecord(login) }
        var draft = CredentialDraft(saved)
        draft.totpSecret = code.link
        if draft.losesACode(saved.totpSecret.value, arrivedAfter: agreed ?? "") {
            return .asksToReplace(over: saved.totpSecret.value)
        }
        try session.update(login, to: draft)
        return used(login)
    }

    public func addNewLogin(_ id: Pending.ID) throws -> Outcome {
        guard let code = code(of: id) else { return .gone }
        return used(try session.add(code.newLogin.cleaned()).id)
    }

    private func code(of id: Pending.ID) -> CodeSetup? {
        pending?.id == id ? try? pending?.content.get() : nil
    }

    private func used(_ login: UUID) -> Outcome {
        drop()
        return .saved(login, isOnDisk: session.failedSave == nil)
    }

    private func drop() {
        expiry?.cancel()
        expiry = nil
        pending = nil
    }
}
