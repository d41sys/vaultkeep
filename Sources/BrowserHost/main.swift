import Foundation
import VaultBrowser

// Chrome starts the host as `vaultkeep-browser-host chrome-extension://<id>/` and talks over stdin/stdout.
// Run by hand, `install --extension-id <id>...` registers this binary with every installed Chromium browser.

let usage = """
    usage: vaultkeep-browser-host [--socket <path>]              relay (started by the browser)
           vaultkeep-browser-host install --extension-id <id>... register with installed browsers
           vaultkeep-browser-host uninstall                      remove the registration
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
    let ids = values(of: "--extension-id", in: args)
    guard !ids.isEmpty else { fail(usage) }
    do {
        try NativeHostManifest.checkLasting(executable)
    } catch {
        fail("install failed: this binary is in a temporary or read-only location, so the browser would lose it")
    }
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
case "-h", "--help", "help":
    print(usage)
default:
    signal(SIGPIPE, SIG_IGN)
    let paths = values(of: "--socket", in: args).last.map { [$0] } ?? BrowserConfiguration.hostSocketPaths()
    exit(NativeMessagingRelay.run(client: BrowserSocketClient(paths: paths)))
}
