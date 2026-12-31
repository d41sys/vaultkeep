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
