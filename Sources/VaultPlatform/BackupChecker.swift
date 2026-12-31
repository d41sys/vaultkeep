#if os(macOS)
import Foundation
import Observation
import VaultCore

/// "Check a Backup": whether a master password opens a backup or another vault file, and what is in it. It only
/// reads, and keeps nothing of the opened vault but its summary. A lock drops the password and the result.
@MainActor @Observable
public final class BackupChecker {
    public enum Source: Hashable, Sendable {
        /// A backup in the app's own folder, or a file the user picked.
        case file(URL)
        /// A copy in the backup folder, by name.
        case folderCopy(String)
    }

    public var source: Source? {
        didSet { if source != oldValue { drop() } }
    }
    public var password = "" {
        // A secure field writes back what it already holds, e.g. as it loses the keyboard.
        didSet { if password != oldValue, !password.isEmpty { outcome = nil } }
    }
    /// The file the user picked, offered beside the backups.
    public var pickedFile: URL? {
        didSet { if let pickedFile { source = .file(pickedFile) } }
    }
    public private(set) var outcome: Result<VaultSummary, any Error>?
    public private(set) var isChecking = false
    /// The names of the copies in the backup folder, newest first.
    public private(set) var folderCopies: [String] = []
    public private(set) var isLookingInFolder = false
    public private(set) var folderProblem: (any Error)?

    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let folder: FolderBackup
    /// What is started before the latest of these comes to nothing.
    @ObservationIgnored private var check = 0
    @ObservationIgnored private var screen = 0

    public init(session: VaultSession, folder: FolderBackup) {
        self.session = session
        self.folder = folder
        session.onLock { [weak self] in
            self?.password = ""
            self?.drop()
        }
    }

    /// The user is doing something on the screen.
    public func noteActivity() { session.noteActivity() }

    /// The screen closed.
    public func close() {
        screen += 1
        password = ""
        source = nil
        pickedFile = nil
        drop()
        folderCopies = []
        folderProblem = nil
        isLookingInFolder = false
    }

    private func drop() {
        check += 1
        outcome = nil
        isChecking = false
    }

    /// The vault whose copies the folder is looked through for; a locked vault's file still says which it is. Nil if
    /// the file is missing, out of reach or damaged.
    private var vaultID: UUID? {
        session.vault?.vaultID ?? (try? UnlockedVault.vaultID(in: session.store.load()))
    }

    public func lookInFolder() async {
        guard folder.state != nil else { return }
        let screen = screen
        isLookingInFolder = true
        folderProblem = nil
        let copies: Result<[String], any Error>
        do { copies = .success(try await folder.copies(of: vaultID)) } catch { copies = .failure(error) }
        guard screen == self.screen else { return }
        isLookingInFolder = false
        switch copies {
        case .success(let names): folderCopies = names
        case .failure(let error): folderProblem = error
        }
    }

    public func check() async {
        guard let source, !password.isEmpty, !isChecking else { return }
        drop()
        isChecking = true
        let started = check
        noteActivity()
        let result: Result<VaultSummary, any Error>
        do {
            let data: Data
            switch source {
            case .file(let url):
                // Not on a thread of Swift's own: the file can be on a disk that does not answer.
                data = try await FolderBackup.inBackground { try VaultSession.vaultFileData(at: url) }
            case .folderCopy(let name):
                data = try await folder.data(ofCopy: name)
            }
            // A lock or a closed screen while the file was read: the password is not used any more. It is taken only
            // now, so that no copy of it waits for a disk that may never answer.
            guard started == check else { return }
            result = .success(try await Self.summary(of: data, password: password))
        } catch {
            result = .failure(error)
        }
        guard started == check else { return }
        isChecking = false
        outcome = result
        if case .success = result { self.password = "" }
    }

    /// Opens the whole vault, every login with it, and lets go of it at once.
    private nonisolated static func summary(of data: Data, password: String) async throws -> VaultSummary {
        try UnlockedVault.open(data, password: password).summary
    }
}
#endif
