import Foundation
import VaultBrowser

// The browser starts the host as `vaultkeep-browser-host chrome-extension://<id>/` and talks over stdin/stdout.
// Run by hand, `install --extension-id <id>...` registers this binary with every installed Chromium browser.

private func fail(_ message: String, includeUsage: Bool = false, status: Int32 = 2) -> Never {
    var output = "\(message)\n"
    if includeUsage {
        output += "\(BrowserHostCLI.usage)\n"
    }
    FileHandle.standardError.write(Data(output.utf8))
    exit(status)
}

let command: BrowserHostCLI.Command
do {
    command = try BrowserHostCLI.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    fail("error: \(error)", includeUsage: true, status: 2)
}

switch command {
case .help:
    print(BrowserHostCLI.usage)

case .install(let extensionIDs):
    guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
        fail("cannot locate own executable")
    }
    do {
        let manifest = try NativeHostManifest(hostPath: executable.path(percentEncoded: false), extensionIDs: extensionIDs)
        for url in try manifest.install() {
            print(url.path(percentEncoded: false))
        }
    } catch {
        fail("install failed: \(error)")
    }

case .uninstall:
    do {
        for url in try NativeHostManifest.uninstall() {
            print(url.path(percentEncoded: false))
        }
    } catch {
        fail("uninstall failed: \(error)")
    }

case .relay(let socketPath):
    signal(SIGPIPE, SIG_IGN)
    let paths = socketPath.map { [$0] } ?? BrowserConfiguration.hostSocketPaths()
    exit(NativeMessagingRelay.run(client: BrowserSocketClient(paths: paths)))
}
