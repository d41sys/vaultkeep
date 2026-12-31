import Foundation
import LocalTransport
import Testing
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
