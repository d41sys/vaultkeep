import LocalAuthentication

/// What `DeviceOwnerAuthentication` needs of `LAContext`, so that tests can stand in for the system.
public protocol AuthenticationContext: AnyObject {
    func canEvaluatePolicy(_ policy: LAPolicy, error: NSErrorPointer) -> Bool
    func evaluatePolicy(_ policy: LAPolicy, localizedReason: String) async throws -> Bool
    /// Takes down the system's dialog, if one is up.
    func invalidate()
}

extension LAContext: AuthenticationContext {}

/// The user confirming, with Touch ID or the account password, something a click must not be enough for: someone at
/// an unattended Mac, or a script that sends clicks, could give that.
public struct DeviceOwnerAuthentication: Sendable {
    private let makeContext: @Sendable () -> any AuthenticationContext

    public init(makeContext: @escaping @Sendable () -> any AuthenticationContext = { LAContext() }) {
        self.makeContext = makeContext
    }

    /// Call after the user clicked to allow. `reason` completes the system's sentence "VaultKeep is trying to …".
    /// True also if the system reports that the account has no password, so that there is nothing to ask for. Any
    /// other error is a refusal. Cancelling the task takes the dialog down.
    public func confirm(_ reason: String) async -> Bool {
        // `invalidate()` may be called from any thread, also while the context is evaluating.
        nonisolated(unsafe) let context = makeContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return error.map(Self.meansNoPassword) ?? false
        }
        return await withTaskCancellationHandler {
            do {
                return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            } catch {
                return Self.meansNoPassword(error as NSError)
            }
        } onCancel: {
            context.invalidate()
        }
    }

    private static func meansNoPassword(_ error: NSError) -> Bool {
        error.domain == LAError.errorDomain && error.code == LAError.Code.passcodeNotSet.rawValue
    }
}
