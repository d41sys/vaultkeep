import Foundation
#if os(macOS)
import Security
#endif

/// Where the app's sockets are. The app listens on one path; a client that has no app group of its own cannot tell
/// which kind of app is running, so it tries both.
public enum SocketLocation {
    /// App group whose container holds the sockets. Who listens there must be entitled to it.
    public static let appGroupID = "group.dev.vaultkeep"

    /// The path the app listens on: the app group container when this process is signed with `appGroupID`, else
    /// `developmentPath`. In a debug build, `$<override>` replaces it.
    public static func serverPath(_ fileName: String, override: String, appGroupID: String = appGroupID,
                                  environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let path = overriding(override, environment) { return path }
        return TrialDirectory.url(environment: environment) == nil && isEntitled(toAppGroup: appGroupID)
            ? groupPath(fileName, appGroupID: appGroupID) : developmentPath(fileName, environment: environment)
    }

    /// Paths a client tries, in order; `LocalSocketClient` uses the first that accepts a connection, so a stale
    /// development socket left by a crash is skipped. In a debug build, `$<override>` replaces them.
    public static func clientPaths(_ fileName: String, override: String, appGroupID: String = appGroupID,
                                   environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        if let path = overriding(override, environment) { return [path] }
        // A client in a trial run must not end up at the user's own app because the trial's is not running.
        if TrialDirectory.url(environment: environment) != nil { return [developmentPath(fileName, environment: environment)] }
        return [developmentPath(fileName, environment: environment), groupPath(fileName, appGroupID: appGroupID)]
    }

    /// `~/Library/Group Containers/<appGroupID>/<fileName>`, under the user's real home even inside the sandbox.
    /// Only a process signed with the app group may create this directory: macOS refuses `mkdir` there (EPERM)
    /// for an unsigned or ad-hoc signed build.
    public static func groupPath(_ fileName: String, appGroupID: String = appGroupID) -> String {
        userHomeDirectory.appending(path: "Library/Group Containers/\(appGroupID)/\(fileName)").path(percentEncoded: false)
    }

    /// `~/Library/Application Support/VaultKeep/<fileName>`: where a build without the app group listens: an unsigned
    /// development build, or the ad-hoc signed release. It is
    /// the folder such a build keeps its vault in (`VaultSession.vaultDirectory`).
    public static func developmentPath(_ fileName: String,
                                       environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        applicationSupportDirectory(environment: environment).appending(path: "VaultKeep/\(fileName)")
            .path(percentEncoded: false)
    }

    /// The user's own `~/Library/Application Support`, even inside the sandbox, or what stands in for it in a trial run.
    public static func applicationSupportDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        TrialDirectory.url(environment: environment)
            ?? userHomeDirectory.appending(path: "Library/Application Support", directoryHint: .isDirectory)
    }

    /// Whether this process's code signature grants `group`. macOS hands out group container URLs regardless,
    /// so the entitlement is read from the signature.
    public static func isEntitled(toAppGroup group: String) -> Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let groups = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil)
        else { return false }
        return (groups as? [String])?.contains(group) ?? false
        #else
        return true
        #endif
    }

    /// The account's home directory. Inside an App Sandbox `NSHomeDirectory()` is the container instead.
    public static var userHomeDirectory: URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(filePath: String(cString: dir), directoryHint: .isDirectory)
        }
        return URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)
    }

    /// Debug builds only, for development and tests: in a release build, whoever sets the environment must not
    /// choose where logins are sent.
    private static func overriding(_ variable: String, _ environment: [String: String]) -> String? {
        #if DEBUG
        if let path = environment[variable], !path.isEmpty { return path }
        #endif
        return nil
    }
}
