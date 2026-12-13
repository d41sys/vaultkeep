import Foundation
import VaultBrowser

// Chrome/Firefox start the host over stdin/stdout.
// Run by hand, `install` registers this binary with Chromium browsers (`--extension-id`) and/or Firefox (`--firefox-extension-id`).

let usage = """
    usage: vaultkeep-browser-host [--socket <path>]                        relay (started by the browser)
           vaultkeep-browser-host install [--extension-id <id>...]
                                          [--firefox-extension-id <id>...]
                                          [--application-support <dir>]    register with installed browsers
           vaultkeep-browser-host uninstall [--application-support <dir>]  remove the registration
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
    let chromeIDs = values(of: "--extension-id", in: args)
    let firefoxIDs = values(of: "--firefox-extension-id", in: args)
    let appSupport = values(of: "--application-support", in: args).last
        .map { URL(filePath: $0, directoryHint: .isDirectory) }
        ?? NativeHostManifest.applicationSupportDirectory
    guard !chromeIDs.isEmpty || !firefoxIDs.isEmpty else { fail(usage) }
    do {
        let hostPath = executable.path(percentEncoded: false)
        if !chromeIDs.isEmpty {
            let manifest = try NativeHostManifest(hostPath: hostPath, extensionIDs: chromeIDs)
            for url in try manifest.install(applicationSupport: appSupport) { print(url.path(percentEncoded: false)) }
        }
        if !firefoxIDs.isEmpty {
            let manifest = try FirefoxManifest(hostPath: hostPath, extensionIDs: firefoxIDs)
            let url = try manifest.install(applicationSupport: appSupport)
            print(url.path(percentEncoded: false))
        }
    } catch {
        fail("install failed: \(error)")
    }
case "uninstall":
    let appSupport = values(of: "--application-support", in: args).last
        .map { URL(filePath: $0, directoryHint: .isDirectory) }
        ?? NativeHostManifest.applicationSupportDirectory
    do {
        for url in try NativeHostManifest.uninstall(applicationSupport: appSupport) { print(url.path(percentEncoded: false)) }
        if let url = try FirefoxManifest.uninstall(applicationSupport: appSupport) { print(url.path(percentEncoded: false)) }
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
