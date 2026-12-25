import Foundation
import LocalTransport
import VaultCore
import VaultPlatform

// Ends a program with SIGKILL while it saves, again and again, and looks at the vault after every time:
//
//   KillTrial <times>
//
// `scripts/try-kill.sh` runs it. The program that is killed is this one again, as `KillTrial save <master password>`: it
// changes the vault through `VaultSession`, as the app does, and says on its output what it is about to save, and when
// that is saved. The vault must then hold exactly what was saved, with or without the one change that was on its way.

/// One change to the vault, of every kind that is saved.
enum Change: Codable {
    case add(title: String, password: String)
    case edit(title: String, password: String)
    case delete(title: String)
    case generate(password: String)
    case changeMasterPassword(to: String)
}

/// Everything a vault holds that a change can touch.
struct Contents: Equatable {
    var masterPassword: String
    /// The passwords of every login by its title, the current one first.
    var logins: [String: [String]] = [:]
    /// Newest first.
    var generated: [String] = []

    init(masterPassword: String) { self.masterPassword = masterPassword }

    init(of vault: UnlockedVault, masterPassword: String) {
        self.masterPassword = masterPassword
        for login in vault.credentials {
            // With the title of another login it would be one too many.
            logins[login.title.value, default: []] += [login.password.value] + login.passwordHistory.map(\.password)
        }
        generated = vault.generatedPasswords.map(\.password)
    }

    func applying(_ change: Change) -> Contents {
        var new = self
        switch change {
        case .add(let title, let password): new.logins[title] = [password]
        case .edit(let title, let password): new.logins[title]?.insert(password, at: 0)
        case .delete(let title): new.logins[title] = nil
        case .generate(let password): new.generated = Array(([password] + generated).prefix(GeneratedPassword.limit))
        case .changeMasterPassword(let password): new.masterPassword = password
        }
        return new
    }
}

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(code)
}

guard let trial = TrialDirectory.url() else { fail("not a trial run: this never opens the user's own vault", code: 2) }

/// So that as much time as possible goes into saving. It has nothing to do with what is written when.
func quickKDF() -> KDFParams {
    var quick = KDFParams.standard()
    (quick.memoryKiB, quick.iterations, quick.parallelism) = (8, 1, 1)
    return quick
}

/// A session as the app starts it.
@MainActor func openSession() -> VaultSession {
    var store = VaultStore(directory: VaultSession.vaultDirectory(appGroup: nil))
    // A backup with every save, so that it is often a backup that is cut short.
    store.backupInterval = 0
    let settings = UserDefaults(suiteName: trial.appending(path: "settings").path(percentEncoded: false))!
    return VaultSession(store: store, defaults: settings, autoLockInterval: nil, publishesAutoFillIdentities: false,
                        observesSystemEvents: false)
}

// MARK: The program that is killed

/// Never returns by itself.
@MainActor func saveForever(masterPassword: String) async throws {
    func say(_ line: Data) throws { try FileHandle.standardOutput.write(contentsOf: line + Data("\n".utf8)) }
    let session = openSession()
    try await session.unlock(password: masterPassword)
    var masterPassword = masterPassword
    let count = session.vault?.credentials.count ?? 0
    while let vault = session.vault {
        let logins = vault.credentials, login = logins.randomElement(), secret = "Made-up-\(UUID().uuidString)"
        let change: Change = switch (Int.random(in: 0..<10), login) {
        case (0..<3, let login?): .edit(title: login.title.value, password: secret)
        // About as many as were added, so that a save takes the same time in every round.
        case (3..<6, let login?) where logins.count > count: .delete(title: login.title.value)
        case (6, _): .generate(password: secret)
        case (7, _): .changeMasterPassword(to: secret)
        default: .add(title: "Login \(UUID().uuidString)", password: secret)
        }
        try say(JSONEncoder().encode(change))
        switch change {
        case .add(let title, let password):
            try session.add(CredentialDraft(title: title, username: "mai", password: password))
        case .edit(_, let password):
            var draft = CredentialDraft(login!)
            draft.password = password
            try session.update(login!.id, to: draft)
        case .delete:
            try session.delete(login!.id)
        case .generate(let password):
            try session.save(adding: (password, "https://example.com"))
        case .changeMasterPassword(let password):
            try await session.changeMasterPassword(from: masterPassword, to: password, kdf: quickKDF())
            masterPassword = password
        }
        if let failed = session.failedSave { throw failed.error }
        try say(Data("saved".utf8))
    }
}

// MARK: The program that kills

/// Returns as soon as a file is made, renamed or deleted in `folder`, or after a second.
func waitForChange(in folder: URL) throws {
    let folder = open(folder.path(percentEncoded: false), O_EVTONLY | O_CLOEXEC), queue = kqueue()
    guard folder >= 0, queue >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    defer { close(folder); close(queue) }
    var wanted = kevent(ident: UInt(folder), filter: Int16(EVFILT_VNODE), flags: UInt16(EV_ADD | EV_CLEAR),
                        fflags: UInt32(NOTE_WRITE), data: 0, udata: nil)
    var event = kevent(), second = timespec(tv_sec: 1, tv_nsec: 0)
    guard kevent(queue, &wanted, 1, &event, 1, &second) >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
}

/// What a killed program left of files it had not finished writing, by their paths.
func unfinishedFiles(in store: VaultStore) throws -> Set<String> {
    let files = FileManager.default.enumerator(atPath: store.directory.path(percentEncoded: false))
    return Set((files?.allObjects as? [String] ?? []).filter { !["vault.lock", "Backups"].contains($0) && !$0.hasSuffix(".vaultkeep") })
}

/// Opens the vault again and compares it with what was `saved`, and with what it is if the change on its way made it.
@MainActor func check(saved: Contents, onItsWay change: Change?) async throws -> Contents {
    let session = openSession()
    guard case .locked = session.state else { throw Failure("the vault is not simply locked, but: \(session.state)") }
    var found: Contents?
    for expected in [saved] + (change.map { [saved.applying($0)] } ?? []) {
        do {
            try await session.unlock(password: expected.masterPassword)
        } catch VaultError.wrongPasswordOrCorrupted {
            continue
        }
        guard let vault = session.vault else { throw Failure("the vault did not open") }
        for backup in try session.store.datedBackups() where try vault.openCopy(Data(contentsOf: backup.url)) == nil {
            throw Failure("a backup is of another vault: \(backup.url.lastPathComponent)")
        }
        found = Contents(of: vault, masterPassword: expected.masterPassword)
        if found == expected { return expected }
    }
    guard let found else { throw Failure("neither the old nor the new master password opens the vault") }
    let lost = saved.logins.filter { found.logins[$0.key] != $0.value }.keys.sorted()
    let extra = found.logins.keys.filter { saved.logins[$0] == nil }.sorted()
    throw Failure("""
        the vault is not what was saved
        on its way: \(change.map { "\($0)" } ?? "nothing")
        logins missing or changed: \(lost)
        logins that were not saved: \(extra)
        generated passwords as saved: \(found.generated == saved.generated)
        """)
}

@MainActor func killWhileSaving(times: Int) async throws {
    let store = openSession().store
    var contents = Contents(masterPassword: "trial")
    do {
        let session = openSession()
        try await session.createVault(password: contents.masterPassword, enableBiometrics: false, kdf: quickKDF())
        for number in 1...300 {
            let change = (title: "Login \(number)", password: "Made-up-\(number)")
            session.vault?.add(CredentialDraft(title: change.title, username: "mai", password: change.password))
            contents = contents.applying(.add(title: change.title, password: change.password))
        }
        try session.save()
    }

    var saves = 0, cutShort = 0, made = 0, halfWritten = 0
    var unfinished: Set<String> = []
    for time in 1...times {
        let program = Process(), output = Pipe()
        program.executableURL = Bundle.main.executableURL
        program.arguments = ["save", contents.masterPassword]
        program.standardOutput = output
        try program.run()
        // From its first word on, so that it is not killed while it still starts.
        let first = output.fileHandleForReading.availableData
        usleep(.random(in: 0..<200_000))
        // Most of a save is encrypting. Every other time the program is killed around the moment a file is written: the
        // vault or a backup, both start with a new file in their folder.
        if time.isMultiple(of: 2) {
            try waitForChange(in: Bool.random() ? store.directory : store.backupsURL)
            usleep(.random(in: 0..<500))
        }
        kill(program.processIdentifier, SIGKILL)
        let said = try first + (output.fileHandleForReading.readToEnd() ?? Data())
        program.waitUntilExit()
        guard program.terminationReason == .uncaughtSignal, program.terminationStatus == SIGKILL else {
            throw Failure("time \(time): the program that saves ended by itself")
        }

        var onItsWay: Change?
        var savesNow = 0
        for line in said.split(separator: UInt8(ascii: "\n")) {
            if line == Data("saved".utf8), let change = onItsWay {
                contents = contents.applying(change)
                onItsWay = nil
                savesNow += 1
            } else {
                onItsWay = try JSONDecoder().decode(Change.self, from: line)
            }
        }
        let before = contents
        do {
            contents = try await check(saved: before, onItsWay: onItsWay)
        } catch {
            throw Failure("time \(time): \(error)")
        }
        let left = try unfinishedFiles(in: store)
        if savesNow > 0, !left.isDisjoint(with: unfinished) {
            throw Failure("time \(time): files a killed program had not finished are still there: \(left.intersection(unfinished).sorted())")
        }
        saves += savesNow
        if onItsWay != nil { cutShort += 1 }
        if contents != before { made += 1 }
        if !left.subtracting(unfinished).isEmpty { halfWritten += 1 }
        unfinished = left
        if time.isMultiple(of: 20) { print("\(time) of \(times)") }
    }

    // Otherwise nothing was tried.
    if times >= 50, halfWritten == 0 { throw Failure("no file was ever cut short: this shows nothing") }
    print("""

        PASS  killed \(times) times; the vault opened every time and held each of the \(saves) changes that were saved
        killed between the start and the end of a save: \(cutShort), of which the change is in the vault: \(made)
        killed while a file was being written:          \(halfWritten)
        """)
}

let arguments = CommandLine.arguments.dropFirst()
do {
    if arguments.count == 2, arguments.first == "save", let password = arguments.last {
        try await saveForever(masterPassword: password)
    } else if arguments.count == 1, let times = Int(arguments.first!), times > 0 {
        setlinebuf(stdout)
        // The system unlocks it when this program is gone, however it ended.
        let lock = open(trial.path(percentEncoded: false), O_RDONLY | O_EXLOCK | O_NONBLOCK | O_CLOEXEC)
        guard lock >= 0 else { fail("this trial is running already", code: 1) }
        let folder = VaultSession.vaultDirectory(appGroup: nil)
        if FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) { try FileManager.default.removeItem(at: folder) }
        try await killWhileSaving(times: times)
        try FileManager.default.removeItem(at: folder)
    } else {
        fail("usage: KillTrial <times>", code: 2)
    }
} catch {
    fail("FAIL  \(error)", code: 1)
}
