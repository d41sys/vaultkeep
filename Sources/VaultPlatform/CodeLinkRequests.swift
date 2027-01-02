import Foundation
import Observation
import VaultCore

/// The set-up link the user clicked, or the code found in a window on the screen, until it is used, cancelled or ten minutes old. It is kept in memory and nowhere
/// else, and nothing of it is logged or put into an error.
@MainActor
@Observable
public final class CodeLinkRequests {
    public struct Pending: Identifiable, Equatable, Sendable {
        public enum Origin: Sendable {
            case link
            case screen
        }

        public enum Content: Equatable, Sendable {
            case code(CodeSetup)
            /// The window shows several codes.
            case choice([CodeSetup])
            case refused(CodeSetup.Refusal)
            /// The system gave no picture of the window.
            case noPicture
        }

        public let id = UUID()
        public let origin: Origin
        public fileprivate(set) var content: Content

        /// Nothing in it can be used, so another may take its place.
        var isUseless: Bool {
            switch content {
            case .code, .choice: false
            case .refused, .noPicture: true
            }
        }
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
            guard pending.isUseless else { return }
            drop()
        }
        do {
            open(Pending(origin: .link, content: .code(try CodeSetup(url.absoluteString))))
        } catch {
            open(Pending(origin: .link, content: .refused(error)))
        }
    }

    /// Whether a window on the screen may be picked. Not while a code waits to be used, which is brought forward.
    public func mayScan() -> Bool {
        guard let pending else { return true }
        if pending.isUseless {
            drop()
            return true
        }
        isSetAside = false
        askedAgainCount += 1
        return false
    }

    /// Takes the texts of the QR codes in the window the user picked, or nil if there was no picture of it. Ignored if
    /// a link was clicked meanwhile.
    public func receiveScan(_ texts: [String]?) {
        guard mayScan() else { return }
        isSetAside = false
        guard let texts else { return open(Pending(origin: .screen, content: .noPicture)) }
        do {
            let codes = try CodeSetup.choices(in: texts)
            open(Pending(origin: .screen, content: codes.count == 1 ? .code(codes[0]) : .choice(codes)))
        } catch {
            open(Pending(origin: .screen, content: .refused(error)))
        }
    }

    /// Settles which of several codes is meant.
    public func choose(_ code: CodeSetup, for id: Pending.ID) {
        guard pending?.id == id, case .choice(let codes) = pending?.content, codes.contains(code) else { return }
        pending?.content = .code(code)
    }

    private func open(_ new: Pending) {
        pending = new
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
        guard let pending, pending.id == id, case .code(let code) = pending.content else { return nil }
        return code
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
