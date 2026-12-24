import AppKit
import Foundation
@testable import VaultCore
import VaultPlatform

/// The app's side of `vaultkeep`: the real coordinator and command service over a socket of their own, with a
/// temporary vault and temporary settings. What the system would provide is stood in for.
@MainActor
final class RunningApp {
    static let password = "correct horse"

    private let folder = FileManager.default.temporaryDirectory
        // Short: a socket path has room for about 100 characters.
        .appending(path: "vk-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    private let store: VaultStore
    private let defaults: UserDefaults

    var socket: String { folder.appending(path: "cli.sock").path(percentEncoded: false) }
    var socketExists: Bool { FileManager.default.fileExists(atPath: socket) }

    private(set) var session: VaultSession
    private(set) var commands: CommandCoordinator

    /// Command-line access is off, as in a new installation, until `turnOnAccess()`. There is no vault yet.
    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        store = VaultStore(directory: folder.appending(path: "vault", directoryHint: .isDirectory))
        defaults = UserDefaults(suiteName: folder.appending(path: "settings").path(percentEncoded: false))!
        session = Self.makeSession(store: store, defaults: defaults)
        commands = CommandCoordinator(session: session, socketPath: folder.appending(path: "cli.sock").path(percentEncoded: false),
                                      defaults: defaults)
        commands.start()
    }

    deinit {
        let folder = folder
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.appending(path: "vault").path)
        UserDefaults.standard.removePersistentDomain(forName: folder.appending(path: "settings").path(percentEncoded: false))
        try? FileManager.default.removeItem(at: folder)
    }

    private static func makeSession(store: VaultStore, defaults: UserDefaults) -> VaultSession {
        VaultSession(store: store, biometrics: NoBiometrics(),
                     clipboard: ClipboardService(pasteboard: .withUniqueName()), defaults: defaults,
                     publishesAutoFillIdentities: false, observesSystemEvents: false)
    }

    func turnOnAccess() { commands.isAccessEnabled = true }

    /// Quits and starts again, with the same vault and settings.
    func restart() {
        commands.stop()
        session = Self.makeSession(store: store, defaults: defaults)
        commands = CommandCoordinator(session: session, socketPath: socket, defaults: defaults)
        commands.start()
    }

    func createVault() async throws {
        try await session.createVault(
            password: Self.password, enableBiometrics: false,
            kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16)))
    }

    /// While the vault folder cannot be written, every save fails.
    func setVaultWritable(_ writable: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500],
                                              ofItemAtPath: store.directory.path(percentEncoded: false))
    }

    func titlesOnDisk() throws -> [String] {
        try UnlockedVault.open(store.load(), password: Self.password).credentials.map(\.title.value)
    }

    func vaultkeep(_ arguments: String...) async throws -> CLIResult {
        try await VaultCLITests.vaultkeep(arguments, socket: socket)
    }
}

private struct NoBiometrics: BiometricKeyStoring {
    func store(_ key: Data, for vaultID: UUID) throws(BiometricError) { throw .notAvailable }
    func load(for vaultID: UUID, reason: String) async throws(BiometricError) -> Data { throw .notAvailable }
    func delete(for vaultID: UUID) throws(BiometricError) {}
    func hasKey(for vaultID: UUID) -> Bool { false }
}
