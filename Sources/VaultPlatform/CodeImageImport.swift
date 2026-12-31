import Foundation
import Observation
import VaultCore

/// Reads the one-time codes in an image for an open login editor, off the main thread. What arrives after the editor
/// cancelled or the vault locked is dropped.
@MainActor
@Observable
public final class CodeImageImport {
    public enum Problem: Error, Equatable, Sendable {
        case tooLarge
        case notAnImage
        case noCode(CodeSetup.Refusal)
    }

    public enum State: Equatable, Sendable {
        case idle
        case reading
        /// The image holds several codes.
        case choosing([CodeSetup])
        case failed(Problem)
    }

    public private(set) var state = State.idle
    private(set) var task: Task<Void, Never>?
    private let session: VaultSession

    public init(session: VaultSession) {
        self.session = session
    }

    /// A code is being read or waits to be chosen, so saving the form now would leave it out.
    public var isPending: Bool {
        switch state {
        case .reading, .choosing: true
        case .idle, .failed: false
        }
    }

    /// Whether putting `code` into the form would lose another code: the one in its field, the one it opened with, or
    /// the one `login` has by now, which may have arrived by sync meanwhile.
    public func wouldReplaceACode(with code: CodeSetup, field: String, opened: String, login: UUID?) -> Bool {
        let new = CredentialDraft(totpSecret: code.link)
        let saved = login.flatMap { session.vault?[$0]?.totpSecret.value }
        return [field, opened, saved ?? ""].contains { new.isOtherCode(than: $0) }
    }

    /// Reads `image` in place of whatever was being read. `found` gets the code if there is just one.
    public func read(_ image: @escaping @Sendable () async throws -> QRImage,
                     found: @escaping @MainActor (CodeSetup) -> Void) {
        cancel()
        state = .reading
        task = Task {
            let result = await Task.detached(priority: .userInitiated) { await Self.codes(in: image) }.value
            guard !Task.isCancelled else { return }
            guard case .unlocked = session.state else { return state = .idle }
            switch result {
            case .success(let codes) where codes.count == 1:
                state = .idle
                found(codes[0])
            case .success(let codes): state = .choosing(codes)
            case .failure(let problem): state = .failed(problem)
            }
        }
    }

    /// Forgets what is being read, what was offered and what went wrong.
    public func cancel() {
        task?.cancel()
        task = nil
        state = .idle
    }

    private nonisolated static func codes(in image: @Sendable () async throws -> QRImage) async
        -> Result<[CodeSetup], Problem> {
        do {
            return .success(try CodeSetup.choices(in: try await image().texts()))
        } catch let refusal as CodeSetup.Refusal {
            return .failure(.noCode(refusal))
        } catch QRImage.Failure.tooLarge {
            return .failure(.tooLarge)
        } catch {
            return .failure(.notAnImage)
        }
    }
}
