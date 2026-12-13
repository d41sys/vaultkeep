#if canImport(Darwin)
import Darwin
#endif
import Foundation

/// Argument parser for the `vaultkeep-browser-host` native-messaging executable.
public enum BrowserHostCLI {
    public enum Command: Equatable, Sendable {
        case help
        case install(extensionIDs: [String])
        case uninstall
        case relay(socketPath: String?)
    }

    public enum Error: Swift.Error, Equatable, Sendable, CustomStringConvertible {
        case missingValue(flag: String)
        case missingExtensionID
        case unknownFlag(String)
        case unexpectedArgument(String)
        case invalidSocketPath(String)
        case duplicateFlag(String)

        public var description: String {
            switch self {
            case .missingValue(let flag):
                "missing value for \(flag)"
            case .missingExtensionID:
                "install requires at least one --extension-id <id>"
            case .unknownFlag(let flag):
                "unknown flag: \(flag)"
            case .unexpectedArgument(let argument):
                "unexpected argument: \(argument)"
            case .invalidSocketPath(let path):
                "invalid socket path (must be an absolute path of at most \(BrowserHostCLI.maxSocketPathBytes) UTF-8 bytes without NUL): \(path)"
            case .duplicateFlag(let flag):
                "duplicate flag: \(flag)"
            }
        }
    }

    /// Maximum UTF-8 byte length that fits inside `sockaddr_un.sun_path` with a trailing NUL byte.
    public static var maxSocketPathBytes: Int {
        MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1
    }

    public static let usage: String = """
        usage: vaultkeep-browser-host [--socket <path>]              relay (started by the browser)
               vaultkeep-browser-host install --extension-id <id>... register with installed browsers
               vaultkeep-browser-host uninstall                      remove the registration
               vaultkeep-browser-host help | --help | -h             show this help
        The socket is $\(BrowserConfiguration.socketPathEnvironmentKey) if set; otherwise the first of these that accepts:
        \(BrowserConfiguration.hostSocketPaths(environment: [:]).joined(separator: "\n"))
        """

    /// Parses command-line arguments (excluding `argv[0]`).
    public static func parse(_ args: [String]) throws(Error) -> Command {
        switch args.first {
        case nil:
            return .relay(socketPath: nil)
        case "help", "-h", "--help":
            return .help
        case "install":
            return try parseInstall(Array(args.dropFirst()))
        case "uninstall":
            return try parseUninstall(Array(args.dropFirst()))
        default:
            return try parseRelay(args)
        }
    }

    private static func parseInstall(_ args: [String]) throws(Error) -> Command {
        var ids: [String] = []
        var seen: Set<String> = []
        var index = 0

        while index < args.count {
            let arg = args[index]
            switch arg {
            case "-h", "--help":
                return .help
            case "--extension-id":
                guard index + 1 < args.count else { throw .missingValue(flag: "--extension-id") }
                let value = args[index + 1]
                guard !value.isEmpty, !value.hasPrefix("-") else { throw .missingValue(flag: "--extension-id") }
                if seen.insert(value).inserted {
                    ids.append(value)
                }
                index += 2
            default:
                if arg.hasPrefix("-") {
                    throw .unknownFlag(arg)
                }
                throw .unexpectedArgument(arg)
            }
        }

        guard !ids.isEmpty else { throw .missingExtensionID }
        return .install(extensionIDs: ids)
    }

    private static func parseUninstall(_ args: [String]) throws(Error) -> Command {
        for arg in args {
            switch arg {
            case "-h", "--help":
                return .help
            default:
                if arg.hasPrefix("-") {
                    throw .unknownFlag(arg)
                }
                throw .unexpectedArgument(arg)
            }
        }
        return .uninstall
    }

    private static func parseRelay(_ args: [String]) throws(Error) -> Command {
        var socketPath: String?
        var index = 0

        while index < args.count {
            let arg = args[index]
            switch arg {
            case "-h", "--help":
                return .help
            case "--socket":
                guard socketPath == nil else { throw .duplicateFlag("--socket") }
                guard index + 1 < args.count else { throw .missingValue(flag: "--socket") }
                let value = args[index + 1]
                guard !value.hasPrefix("-") else { throw .missingValue(flag: "--socket") }
                try validateSocketPath(value)
                socketPath = value
                index += 2
            default:
                if arg.hasPrefix("-") {
                    throw .unknownFlag(arg)
                }
                guard isBrowserOriginArgument(arg) else {
                    throw .unexpectedArgument(arg)
                }
                index += 1
            }
        }

        return .relay(socketPath: socketPath)
    }

    private static func validateSocketPath(_ path: String) throws(Error) {
        guard !path.isEmpty,
              path.hasPrefix("/"),
              !path.utf8.contains(0),
              path.utf8.count <= maxSocketPathBytes else {
            throw .invalidSocketPath(path)
        }
    }

    private static func isBrowserOriginArgument(_ arg: String) -> Bool {
        for prefix in ["chrome-extension://", "moz-extension://"] where arg.hasPrefix(prefix) {
            let remainder = arg.dropFirst(prefix.count)
            let host = remainder.prefix(while: { $0 != "/" })
            return !host.isEmpty && !arg.utf8.contains(0)
        }
        return false
    }
}
