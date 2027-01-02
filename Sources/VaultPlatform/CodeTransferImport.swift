#if os(macOS)
import Foundation
import Observation
import VaultCore

/// Takes codes over from pictures of Google Authenticator's transfer codes. The pictures are read in memory; what was in
/// them is dropped when the window closes or the vault locks, and nothing of it is logged or put into an error.
@MainActor
@Observable
public final class CodeTransferImport {
    public enum Target: Hashable, Sendable {
        case leaveOut
        case newLogin
        case login(UUID)
    }

    public struct Row: Identifiable, Equatable, Sendable {
        public let id: Int
        public let account: CodeTransfer.Account
        public var target: Target

        public var code: CodeSetup? { try? account.code.get() }
    }

    /// Why a picture gave nothing.
    public enum Problem: Equatable, Sendable {
        case notAnImage, tooLarge, noCode, damaged
        /// A QR code, but for something else, such as the code of one website.
        case otherCode
        case readBefore
    }

    public enum Outcome: Equatable, Sendable {
        case saved(codes: Int)
        /// These logins have other codes, which the user has not agreed to lose.
        case asksToReplace([UUID])
        /// A chosen login was deleted or got another code meanwhile. Nothing was saved.
        case vaultChanged
    }

    public private(set) var isOpen = false
    public private(set) var isReading = false
    public private(set) var isSaving = false
    public private(set) var rows: [Row] = []
    /// What went wrong with the pictures given last.
    public private(set) var problems: [Problem] = []
    /// How many codes were saved, once they are.
    public private(set) var savedCodes: Int?
    private var transfers = CodeTransferSet()
    private(set) var task: Task<Void, Never>?
    private let session: VaultSession

    public init(session: VaultSession) {
        self.session = session
        session.onLock { [weak self] in self?.close() }
    }

    public var read: Int { transfers.read }
    public var total: Int { transfers.total }

    public func open() {
        guard session.vault != nil, !isOpen else { return }
        isOpen = true
    }

    public func close() {
        task?.cancel()
        task = nil
        (isOpen, isReading, isSaving) = (false, false, false)
        (rows, problems, savedCodes, transfers) = ([], [], nil, CodeTransferSet())
    }

    /// Adds what these pictures hold to what was read before.
    public func read(_ images: [@Sendable () async throws -> QRImage]) {
        guard isOpen, !isReading, !isSaving, savedCodes == nil, !images.isEmpty else { return }
        session.noteActivity()
        isReading = true
        problems = []
        task = Task {
            for image in images {
                let result = await Task.detached(priority: .userInitiated) { await Self.transfers(in: image) }.value
                guard !Task.isCancelled else { return }
                take(result)
            }
            isReading = false
        }
    }

    private func take(_ result: Result<[CodeTransfer], ReadFailure>) {
        switch result {
        case .failure(let failure): note(failure.problem)
        case .success(let parts):
            // One picture can show several codes.
            let new = parts.filter { transfers.add($0) }
            if new.isEmpty { note(.readBefore) }
            let logins = session.vault?.credentials ?? []
            for account in transfers.accounts.dropFirst(rows.count) {
                rows.append(Row(id: rows.count, account: account, target: target(for: account, in: logins)))
            }
        }
    }

    private func note(_ problem: Problem) {
        if !problems.contains(problem) { problems.append(problem) }
    }

    private func target(for account: CodeTransfer.Account, in logins: [Credential]) -> Target {
        guard let code = try? account.code.get(), holder(of: code, in: logins) == nil else { return .leaveOut }
        guard let best = code.bestLogin(in: logins) else { return .newLogin }
        // Never over another code without being asked, and never two codes for one login.
        guard best.totpSecret.value.isEmpty, !isTaken(best.id, except: nil) else { return .leaveOut }
        return .login(best.id)
    }

    /// The login that makes these codes already.
    public func holder(of code: CodeSetup, in logins: [Credential]) -> Credential? {
        logins.first { !$0.totpSecret.value.isEmpty && code.isSameCode(as: $0.totpSecret.value) }
    }

    /// Whether another row gives its code to this login.
    public func isTaken(_ login: UUID, except row: Int?) -> Bool {
        rows.contains { $0.id != row && $0.target == .login(login) }
    }

    public func choose(_ target: Target, for row: Int) {
        guard !isSaving, rows.indices.contains(row), rows[row].code != nil else { return }
        if case .login(let id) = target, isTaken(id, except: row) { return }
        session.noteActivity()
        rows[row].target = target
    }

    public var chosenCount: Int { rows.count { $0.target != .leaveOut } }

    /// Saves every chosen code in one step, after a backup. `agreed` has the codes the user agreed to lose, by login.
    public func save(replacing agreed: [UUID: String] = [:]) async throws -> Outcome {
        guard let vault = session.vault else { throw VaultSession.SessionError.locked }
        var codes: [UUID: CodeSetup] = [:], new: [CredentialDraft] = []
        for row in rows {
            guard let code = row.code else { continue }
            switch row.target {
            case .leaveOut: break
            case .newLogin: new.append(try code.newLogin.cleaned())
            case .login(let id): codes[id] = code
            }
        }
        let count = codes.count + new.count
        guard count > 0, !isSaving else { return .saved(codes: 0) }
        let asks = codes.filter { id, code in
            vault[id].map { Self.loses($0, to: code, agreed: agreed[id]) } ?? false
        }
        guard asks.isEmpty else { return .asksToReplace(rows.compactMap { if case .login(let id) = $0.target, asks[id] != nil { id } else { nil } }) }

        isSaving = true
        defer { isSaving = false }
        let (wanted, drafts) = (codes, new)
        let done = try await session.apply { vault -> (LoginBatch, Void)? in
            var batch = LoginBatch(added: drafts)
            for (id, code) in wanted {
                guard let login = vault.credentials.first(where: { $0.id == id }), !Self.loses(login, to: code, agreed: agreed[id]) else { return nil }
                var draft = CredentialDraft(login)
                draft.totpSecret = code.link
                batch.updated.append(.init(id: id, draft: draft))
            }
            return (batch, ())
        }
        guard done != nil else { return .vaultChanged }
        // A lock meanwhile closed this.
        if isOpen { savedCodes = count }
        return .saved(codes: count)
    }

    private nonisolated static func loses(_ login: Credential, to code: CodeSetup, agreed: String?) -> Bool {
        let draft = CredentialDraft(totpSecret: code.link)
        return draft.losesACode(login.totpSecret.value, arrivedAfter: agreed ?? "")
    }

    private struct ReadFailure: Error {
        let problem: Problem
    }

    private nonisolated static func transfers(in image: @Sendable () async throws -> QRImage) async -> Result<[CodeTransfer], ReadFailure> {
        let texts: [String]
        do {
            texts = try await image().texts()
        } catch QRImage.Failure.tooLarge {
            return .failure(.init(problem: .tooLarge))
        } catch {
            return .failure(.init(problem: .notAnImage))
        }
        var parts: [CodeTransfer] = [], isDamaged = false
        for text in texts {
            do { parts.append(try CodeTransfer(text)) } catch { isDamaged = isDamaged || error == .damaged }
        }
        guard parts.isEmpty else { return .success(parts) }
        return .failure(.init(problem: isDamaged ? .damaged : texts.isEmpty ? .noCode : .otherCode))
    }
}
#endif
