import Foundation

/// Where the app's sockets are. The app listens on one path, and a client of the same kind connects to that one only:
/// a signed build to a signed app, a source build to a source app.
public enum SocketLocation {
    /// The app group's folder when the program has one (`AppGroup.current`), else `developmentPath`. In a debug build,
    /// `$<override>` replaces it.
    public static func path(_ fileName: String, override: String, appGroup: String?,
                            environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let path = overriding(override, environment) { return path }
        // A trial run has no part in the shared folder: it must not reach the user's own app.
        guard TrialDirectory.url(environment: environment) == nil, let appGroup
        else { return developmentPath(fileName, environment: environment) }
        return sharedFolder(appGroup).appending(path: fileName).path(percentEncoded: false)
    }

    /// `~/Library/Group Containers/<appGroup>`, under the user's real home even inside the sandbox. Only a process
    /// signed with the app group may create it: macOS refuses `mkdir` there (EPERM) for anyone else.
    public static func sharedFolder(_ appGroup: String) -> URL {
        userHomeDirectory.appending(path: "Library/Group Containers/\(appGroup)", directoryHint: .isDirectory)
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
