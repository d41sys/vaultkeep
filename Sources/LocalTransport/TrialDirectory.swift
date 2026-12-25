import Foundation

/// A folder that stands in for `~/Library/Application Support` in a trial run, so that the run touches nothing of the
/// user's: the vault, the sockets and the browser registrations are in it, and so are the app's settings. The
/// Keychain is not used. The app, the `vaultkeep` command and the browser host all follow it.
///
/// Debug builds only: in a release build, whoever sets the environment must not choose which vault is opened.
public enum TrialDirectory {
    #if DEBUG
    public static let environmentKey = "VAULTKEEP_TRIAL_DIRECTORY"
    #endif

    /// Nil unless this is a trial run. Ends the program if the variable is set to anything but an absolute path, for
    /// example by a script with a mistake in it: to go on would be to open the user's own vault.
    public static func url(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        #if DEBUG
        guard let path = environment[environmentKey] else { return nil }
        guard path.hasPrefix("/") else { fatalError("\(environmentKey) is not an absolute path: \"\(path)\"") }
        return URL(filePath: path, directoryHint: .isDirectory)
        #else
        return nil
        #endif
    }
}
