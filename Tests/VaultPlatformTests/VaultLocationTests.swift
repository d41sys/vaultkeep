import Foundation
import LocalTransport
import Testing
@testable import VaultCore
@testable import VaultPlatform

/// Which folder holds the vault. Only paths are compared: nothing is opened or created.
@Suite struct VaultLocationTests {
    private let applicationSupport = URL.applicationSupportDirectory.appending(path: "VaultKeep", directoryHint: .isDirectory)

    @Test func withoutAnAppGroupItIsApplicationSupport() {
        #expect(VaultSession.vaultDirectory(appGroup: nil, container: { _ in Issue.record("asked"); return nil })
            == applicationSupport)
    }

    @Test func withAnAppGroupItIsTheSharedFolder() {
        let container = URL(filePath: "/containers/shared", directoryHint: .isDirectory)
        #expect(VaultSession.vaultDirectory(appGroup: "TEAMID1234.dev.vaultkeep", container: { _ in container })
            .path(percentEncoded: false) == "/containers/shared/Vault/")
    }

    @Test func aSharedFolderThatCannotBeReachedIsNotReplacedByApplicationSupport() {
        let directory = VaultSession.vaultDirectory(appGroup: "TEAMID1234.dev.vaultkeep", container: { _ in nil })
        #expect(directory.path(percentEncoded: false).hasSuffix("/Library/Group Containers/TEAMID1234.dev.vaultkeep/Vault/"))
    }
}

/// A folder that cannot be looked into is not an empty one.
@MainActor
@Suite struct UnreachableFolderTests {
    private let folder = TemporaryVaultFolder()
    private var path: String { folder.store.directory.path(percentEncoded: false) }

    private func setMode(_ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
    }

    @Test func aFolderTheSystemRefusesIsNotTakenForNoVault() async throws {
        try folder.saveExampleVault()
        let bytes = try folder.store.load()
        try setMode(0o000)
        defer { try? setMode(0o700) }
        let session = folder.session()
        guard case .unreachable = session.state else { Issue.record("\(session.state)"); return }
        await #expect(throws: VaultSession.SessionError.unreachable) {
            try await session.createVault(password: "new", enableBiometrics: false, kdf: TemporaryVaultFolder.kdf)
        }
        // Looking again, once it can be reached.
        try setMode(0o700)
        #expect(try folder.store.load() == bytes)
        try session.reloadFromDisk()
        guard case .locked = session.state else { Issue.record("\(session.state)"); return }
    }

    /// A shared folder the system did not make for this program.
    @Test func nothingIsMadeWhereTheSharedFolderIsNotThere() async throws {
        let container = folder.store.directory.appending(path: "container", directoryHint: .isDirectory)
        let session = VaultSession(store: VaultStore(directory: container.appending(path: "Vault")),
                                   observesSystemEvents: false)
        guard case .unreachable = session.state else { Issue.record("\(session.state)"); return }
        await #expect(throws: VaultSession.SessionError.unreachable) {
            try await session.createVault(password: "new", enableBiometrics: false, kdf: TemporaryVaultFolder.kdf)
        }
        #expect(!FileManager.default.fileExists(atPath: container.path(percentEncoded: false)))
    }

    @Test func aFirstStartIsStillNoVault() {
        // Neither the folder nor a vault yet.
        guard case .noVault = folder.session().state else { Issue.record("not .noVault"); return }
    }
}
