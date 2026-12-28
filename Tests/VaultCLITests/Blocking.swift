import Foundation

/// Runs work that blocks its thread, such as reading from a socket or waiting for a program, off the few threads Swift
/// runs tasks on. What it waits for may need one of those, and a small machine has only two or three.
func blocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async { continuation.resume(with: Result { try work() }) }
    }
}
