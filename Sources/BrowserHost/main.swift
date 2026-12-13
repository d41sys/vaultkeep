import Foundation
import VaultBrowser

// Browsers start the host and talk over stdin/stdout (Chromium passes `chrome-extension://<id>/`,
// Firefox passes `<manifest-path> <addon-id>`). Run by hand, `install` registers this binary with browsers.

let usage = """
    usage: vaultkeep-browser-host [--socket <path>]                                  relay (started by the browser)
           vaultkeep-browser-host install [--extension-id <id>...] [--firefox-id <id>...]
                                                                                     register with installed browsers
           vaultkeep-browser-host uninstall                                          remove the registration
    The socket is $\(BrowserConfiguration.socketPathEnvironmentKey) if set; otherwise the first of these that accepts:
    \(BrowserConfiguration.hostSocketPaths(environment: [:]).joined(separator: "\n"))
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

let args = Array(CommandLine.arguments.dropFirst())

switch args.first {
case "install":
    guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { fail("cannot locate own executable") }
    let hostPath = executable.path(percentEncoded: false)
    let extensionIDs = values(of: "--extension-id", in: args)
    let firefoxIDs = values(of: "--firefox-id", in: args)
    guard !extensionIDs.isEmpty || !firefoxIDs.isEmpty else { fail(usage) }
    do {
        let chromiumManifest = extensionIDs.isEmpty
            ? nil
            : try NativeHostManifest(hostPath: hostPath, extensionIDs: extensionIDs)
        if !firefoxIDs.isEmpty {
            _ = try FirefoxNativeHostManifest.manifestJSON(hostPath: hostPath, addOnIDs: firefoxIDs)
        }
        if let chromiumManifest {
            for url in try chromiumManifest.install() { print(url.path(percentEncoded: false)) }
        }
        if !firefoxIDs.isEmpty {
            for url in try FirefoxNativeHostManifest.install(hostPath: hostPath, addOnIDs: firefoxIDs) {
                print(url.path(percentEncoded: false))
            }
        }
    } catch {
        fail("install failed: \(error)")
    }
case "uninstall":
    do {
        for url in try NativeHostManifest.uninstall() { print(url.path(percentEncoded: false)) }
        for url in try FirefoxNativeHostManifest.uninstall() { print(url.path(percentEncoded: false)) }
    } catch {
        fail("uninstall failed: \(error)")
    }
case "-h", "--help", "help":
    print(usage)
default:
    signal(SIGPIPE, SIG_IGN)
    let paths = values(of: "--socket", in: args).last.map { [$0] } ?? BrowserConfiguration.hostSocketPaths()
    exit(NativeMessagingRelay.run(client: BrowserSocketClient(paths: paths)))
}
