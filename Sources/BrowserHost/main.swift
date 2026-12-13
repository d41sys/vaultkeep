import Foundation
import VaultBrowser

// Chrome starts the host as `vaultkeep-browser-host chrome-extension://<id>/` and talks over stdin/stdout.
// Run by hand, `install --extension-id <id>...` registers this binary with every installed Chromium browser.

let appGroupID = BrowserConfiguration.resolvedAppGroupID()
let defaultSocketPaths = BrowserConfiguration.hostSocketPaths(appGroupID: appGroupID)

let usage = """
    usage: vaultkeep-browser-host [--socket <path>]              relay (started by the browser)
           vaultkeep-browser-host install --extension-id <id>... register with installed browsers
           vaultkeep-browser-host uninstall                      remove the registration
           vaultkeep-browser-host doctor [--json] [--application-support <dir>] [--socket <path>]
                                                                 verify manifests and app socket (exits 0 when healthy, 1 otherwise)
    The socket is $\(BrowserConfiguration.socketPathEnvironmentKey) if set; otherwise the first of these that accepts:
    \(BrowserConfiguration.hostSocketPaths(appGroupID: appGroupID, environment: [:]).joined(separator: "\n"))
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(2)
}

func values(of flag: String, in args: [String]) -> [String] {
    args.indices.filter { args[$0] == flag }.map { i in
        guard i + 1 < args.count else { fail(usage) }
        return args[i + 1]
    }
}

func runDoctor(args: [String]) -> Never {
    var jsonOutput = false
    var appSupportURL = NativeHostManifest.applicationSupportDirectory
    var socketOverride: String?
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--json":
            jsonOutput = true
            i += 1
        case "--application-support":
            guard i + 1 < args.count else { fail(usage) }
            appSupportURL = URL(filePath: args[i + 1], directoryHint: .isDirectory)
            i += 2
        case "--socket":
            guard i + 1 < args.count else { fail(usage) }
            socketOverride = args[i + 1]
            i += 2
        default:
            fail(usage)
        }
    }

    let socketPaths = socketOverride.map { [$0] } ?? defaultSocketPaths
    let report = NativeHostManifest.diagnose(applicationSupport: appSupportURL, socketPaths: socketPaths)

    if jsonOutput {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            let data = try encoder.encode(report)
            print(String(decoding: data, as: UTF8.self))
        } catch {
            fail("doctor failed to encode report: \(error)")
        }
    } else {
        print("App group: \(appGroupID)")
        print("Manifests:")
        if report.manifests.isEmpty {
            print("  [FAIL] No native host manifests installed under \(appSupportURL.path(percentEncoded: false))")
        } else {
            for m in report.manifests {
                let status = m.isValid ? "PASS" : "FAIL"
                var details: [String] = []
                if let parseError = m.parseError {
                    details.append("error: \(parseError)")
                } else if let hostPath = m.hostPath {
                    details.append("host: \(hostPath)")
                    if !m.hostExists { details.append("missing") }
                    else if !m.hostExecutable { details.append("not executable") }
                    if m.allowedOrigins.isEmpty { details.append("no allowed_origins") }
                }
                print("  [\(status)] \(m.browser): \(m.manifestPath) (\(details.joined(separator: ", ")))")
            }
        }
        print("Sockets:")
        for s in report.sockets {
            let status = s.reachable ? "PASS" : "FAIL"
            let state = s.reachable ? "reachable" : (s.exists ? "stale (not accepting connections)" : "not found")
            print("  [\(status)] \(s.path) (\(state))")
        }
        if report.isHealthy {
            print("Result: PASS (healthy)")
        } else {
            var reasons: [String] = []
            if !report.hasValidManifests { reasons.append("invalid or missing manifests") }
            if !report.hasReachableSocket { reasons.append("no reachable app socket") }
            print("Result: FAIL (\(reasons.joined(separator: "; ")))")
        }
    }

    exit(report.isHealthy ? 0 : 1)
}

let args = Array(CommandLine.arguments.dropFirst())

switch args.first {
case "install":
    guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { fail("cannot locate own executable") }
    let ids = values(of: "--extension-id", in: args)
    guard !ids.isEmpty else { fail(usage) }
    do {
        let manifest = try NativeHostManifest(hostPath: executable.path(percentEncoded: false), extensionIDs: ids)
        for url in try manifest.install() { print(url.path(percentEncoded: false)) }
    } catch {
        fail("install failed: \(error)")
    }
case "uninstall":
    do {
        for url in try NativeHostManifest.uninstall() { print(url.path(percentEncoded: false)) }
    } catch {
        fail("uninstall failed: \(error)")
    }
case "doctor":
    runDoctor(args: Array(args.dropFirst()))
case "-h", "--help", "help":
    print(usage)
default:
    signal(SIGPIPE, SIG_IGN)
    let paths = values(of: "--socket", in: args).last.map { [$0] } ?? defaultSocketPaths
    exit(NativeMessagingRelay.run(client: BrowserSocketClient(paths: paths)))
}
