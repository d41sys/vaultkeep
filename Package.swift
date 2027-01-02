// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VaultKeep",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "VaultCore", targets: ["VaultCore"]),
        .library(name: "VaultSync", targets: ["VaultSync"]),
        .library(name: "VaultBrowser", targets: ["VaultBrowser"]),
        .library(name: "VaultPlatform", targets: ["VaultPlatform"]),
        .executable(name: "vaultkeep", targets: ["VaultCLI"]),
        .executable(name: "vaultkeep-browser-host", targets: ["BrowserHost"]),
        .library(name: "VaultKeepUI", targets: ["VaultKeepUI"]),
    ],
    dependencies: [
        // Argument parsing for the command-line tool, and for nothing else.
        .package(url: "https://github.com/apple/swift-argument-parser", exact: "1.8.2"),
    ],
    targets: [
        // Argon2 reference implementation (CC0 / Apache-2.0), vendored from P-H-C/phc-winner-argon2.
        .target(name: "CArgon2", exclude: ["LICENSE"]),
        // Pure model, crypto, merge, parsing. No UI, no platform services.
        .target(name: "VaultCore", dependencies: ["CArgon2"], exclude: ["PasswordRulesList-LICENSE.txt", "CommonPasswordsList-LICENSE.txt",
                                                                   "TwoFactorSitesList-LICENSE.txt"]),
        // Device pairing and encrypted peer-to-peer sync protocol, plus the Multipeer transport.
        .target(name: "VaultSync", dependencies: ["VaultCore"]),
        // Message framing and the owner-only unix socket, server and client. Knows nothing about its messages.
        .target(name: "LocalTransport"),
        // Chrome native-messaging protocol and the app-side request handler.
        .target(name: "VaultBrowser", dependencies: ["VaultCore", "LocalTransport"]),
        // Keychain/biometrics, AutoFill identity store, Credential Exchange, on-device AI, app session.
        .target(name: "VaultPlatform", dependencies: ["VaultCore", "VaultSync", "VaultBrowser", "LocalTransport"]),
        // SwiftUI screens and the app model shared by the iOS and macOS apps.
        .target(name: "VaultKeepUI", dependencies: ["VaultPlatform", "LocalTransport"]),
        // App and extension entry points. Xcode (project.yml) builds them into signed bundles; these SwiftPM
        // targets exist so `swift build` type-checks them on a Mac without Xcode. iOS-only files are `#if os(iOS)`.
        .executableTarget(name: "VaultKeepMac", dependencies: ["VaultKeepUI"], path: "Apps/macOS",
                          exclude: ["Info.plist", "VaultKeep.entitlements", "Helper.entitlements"]),
        .target(name: "AutoFillExtension", dependencies: ["VaultPlatform"], path: "Apps/AutoFill",
                exclude: ["Info-iOS.plist", "Info-macOS.plist", "AutoFill-iOS.entitlements", "AutoFill-macOS.entitlements"]),
        // The `vaultkeep` command-line tool. No platform or UI modules.
        .executableTarget(name: "VaultCLI", dependencies: [
            "VaultCore", "LocalTransport", .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
        // Native messaging host Chrome launches; relays messages to the app's Unix socket.
        .executableTarget(name: "BrowserHost", dependencies: ["VaultBrowser"]),
        // Makes the invented vault `scripts/trial.sh` opens. Not part of a release.
        .executableTarget(name: "TrialVault", dependencies: ["VaultCore", "VaultPlatform", "LocalTransport"]),
        // The program `scripts/try-kill.sh` kills while it saves, again and again. Not part of a release.
        .executableTarget(name: "KillTrial", dependencies: ["VaultCore", "VaultPlatform", "LocalTransport"]),
        .testTarget(name: "LocalTransportTests", dependencies: ["LocalTransport"]),
        // Starts the built `vaultkeep`, so it depends on the executable.
        .testTarget(name: "VaultCLITests", dependencies: ["VaultCLI", "VaultCore", "VaultPlatform", "LocalTransport"]),
        .testTarget(name: "VaultCoreTests", dependencies: ["VaultCore"]),
        .testTarget(name: "VaultSyncTests", dependencies: ["VaultSync"]),
        .testTarget(name: "VaultBrowserTests", dependencies: ["VaultBrowser", "LocalTransport"]),
        .testTarget(name: "VaultPlatformTests", dependencies: ["VaultPlatform"]),
        .testTarget(name: "VaultKeepUITests", dependencies: ["VaultKeepUI", "VaultCore", "VaultPlatform"]),
    ]
)
