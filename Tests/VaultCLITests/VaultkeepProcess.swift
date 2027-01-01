import Foundation
import Testing

/// What a finished run of `vaultkeep` showed.
struct CLIResult: Sendable {
    var output: Data
    var errorOutput: Data
    var exitCode: Int32

    var text: String { String(decoding: output, as: UTF8.self) }
    var errorText: String { String(decoding: errorOutput, as: UTF8.self) }
}

/// Runs the built `vaultkeep` with `arguments` and `input` on standard input, and waits for it to end without
/// blocking, so a test can answer it from the same process. Standard output is
/// what `standardOutput` says; standard error is never a terminal. Cancelling the calling
/// task, for example by a time limit, ends the program.
///
/// `socket` is where the program looks for the app. It is always set, so that no test reaches a VaultKeep the person
/// running the tests has open: without one, nothing listens there. `program` is a link to it under another name.
func vaultkeep(_ arguments: [String], input: Data = Data(), socket: String = "/nonexistent/cli.sock",
               standardOutput: StandardOutput = .file, program: URL? = nil) async throws -> CLIResult {
    // Files instead of pipes: no amount of output can stall the program while nobody reads.
    let folder = FileManager.default.temporaryDirectory.appending(path: "vaultkeep-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let stdin = folder.appending(path: "in"), stdout = folder.appending(path: "out"),
        stderr = folder.appending(path: "err")
    try input.write(to: stdin)
    try Data().write(to: stdout)
    try Data().write(to: stderr)

    let process = Process()
    process.executableURL = try program ?? builtExecutable()
    process.arguments = arguments
    process.environment = ProcessInfo.processInfo.environment
        .merging(["VAULTKEEP_CLI_SOCKET": socket]) { _, new in new }
    process.standardInput = try FileHandle(forReadingFrom: stdin)
    let terminal = standardOutput == .terminal ? try Terminal() : nil
    switch standardOutput {
    case .file: process.standardOutput = try FileHandle(forWritingTo: stdout)
    case .terminal: process.standardOutput = terminal?.program
    // Every write to it fails.
    case .unwritable: process.standardOutput = try FileHandle(forReadingFrom: stdin)
    case .closedPipe:
        let pipe = Pipe()
        try pipe.fileHandleForReading.close()
        process.standardOutput = pipe.fileHandleForWriting
    }
    process.standardError = try FileHandle(forWritingTo: stderr)

    let (ended, end) = AsyncStream.makeStream(of: Void.self)
    process.terminationHandler = { _ in end.finish() }
    try process.run()
    await withTaskCancellationHandler {
        for await _ in ended {}
    } onCancel: {
        process.terminate()
    }
    try Task.checkCancellation()
    process.waitUntilExit()
    // A crash reports the signal number, which reads like one of the program's own exit codes.
    guard process.terminationReason == .exit else { throw Crashed(signal: process.terminationStatus) }

    return CLIResult(output: try terminal?.shown() ?? Data(contentsOf: stdout),
                     errorOutput: try Data(contentsOf: stderr),
                     exitCode: process.terminationStatus)
}

/// `closedPipe` is a pipe whose reader has left, which ends a program with a signal unless it ignores it.
enum StandardOutput: Sendable { case file, terminal, unwritable, closedPipe }

/// A pseudo-terminal that passes on the bytes unchanged. It is read while the program writes: it holds only a little,
/// and a program waits for room.
private final class Terminal: @unchecked Sendable {
    private let screen: Int32
    let program: FileHandle
    private let queue = DispatchQueue(label: "vaultkeep-terminal")
    private let source: DispatchSourceRead
    /// Only touched on `queue`.
    private var data = Data()

    init() throws {
        var screen: Int32 = 0, program: Int32 = 0
        var mode = termios()
        cfmakeraw(&mode)
        guard openpty(&screen, &program, nil, &mode, nil) == 0 else { throw NoTerminal() }
        _ = fcntl(screen, F_SETFL, O_NONBLOCK)
        self.screen = screen
        self.program = FileHandle(fileDescriptor: program, closeOnDealloc: true)
        source = DispatchSource.makeReadSource(fileDescriptor: screen, queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        source.setCancelHandler { close(screen) }
        source.activate()
    }

    deinit { source.cancel() }

    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(screen, &buffer, buffer.count)
            guard count > 0 else { return }
            data.append(contentsOf: buffer.prefix(count))
        }
    }

    /// What the program wrote, all of it once the program has ended. Our end of the terminal is still open then, so
    /// that nothing is discarded.
    func shown() -> Data {
        queue.sync {
            drain()
            return data
        }
    }
}

private struct NoTerminal: Error {}
struct Crashed: Error, Equatable { var signal: Int32 }
private struct ExecutableNotBuilt: Error {}

private final class InThisBundle {}

/// The `vaultkeep` product next to this test bundle (same build directory), never one from an earlier build.
func builtExecutable() throws -> URL {
    let found = Bundle(for: InThisBundle.self).bundleURL.deletingLastPathComponent().appending(path: "vaultkeep")
    guard FileManager.default.isExecutableFile(atPath: found.path(percentEncoded: false))
    else { throw ExecutableNotBuilt() }
    return found
}

/// `vaultkeep` in a session of its own, as started with no terminal or in one of its own, which is then its controlling
/// terminal. The helper above cannot do this: its program shares the terminal of whoever runs the tests.
final class DetachedVaultkeep {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "vaultkeep-tty-\(UUID().uuidString)")
    /// Our end and the program's end of the terminal. -1 without one.
    private var screen: Int32 = -1, program: Int32 = -1
    private var pid: pid_t = 0
    private var shown = Data()

    init(_ arguments: [String], terminal: Bool, socket: String = "/nonexistent/cli.sock") throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        var input = "/dev/null"
        if terminal {
            guard openpty(&screen, &program, nil, nil, nil) == 0, let name = ttyname(program) else { throw NoTerminal() }
            _ = fcntl(screen, F_SETFL, O_NONBLOCK)
            input = String(cString: name)
        }

        var files: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&files)
        defer { posix_spawn_file_actions_destroy(&files) }
        posix_spawn_file_actions_addopen(&files, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&files, 1, path("out"), O_WRONLY | O_CREAT, 0o600)
        posix_spawn_file_actions_addopen(&files, 2, path("err"), O_WRONLY | O_CREAT, 0o600)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var all = sigset_t(), none = sigset_t()
        sigfillset(&all)
        sigemptyset(&none)
        // Whatever the test runner ignores or blocks is not handed on.
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))

        let executable = try builtExecutable().path(percentEncoded: false)
        let environment = ProcessInfo.processInfo.environment
            .merging(["VAULTKEEP_CLI_SOCKET": socket]) { _, new in new }
        // A terminal becomes the controlling one only when the session's leader opens it itself, which a shell does
        // for us before it becomes `vaultkeep`.
        let shell = ["/bin/sh", "-c", #"exec "$@" <>"$0""#, input, executable]
        let argv = (shell + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        guard posix_spawn(&pid, shell[0], &files, &attributes, argv, envp) == 0 else { throw NotStarted() }
    }

    deinit {
        if pid > 0 {
            kill(pid, SIGKILL)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
        }
        if screen >= 0 { close(screen) }
        if program >= 0 { close(program) }
        try? FileManager.default.removeItem(at: folder)
    }

    private func path(_ file: String) -> String { folder.appending(path: file).path(percentEncoded: false) }

    /// Everything the terminal has shown so far.
    var screenText: String {
        var buffer = [UInt8](repeating: 0, count: 1024)
        while screen >= 0 {
            let count = read(screen, &buffer, buffer.count)
            guard count > 0 else { break }
            shown.append(contentsOf: buffer.prefix(count))
        }
        return String(decoding: shown, as: UTF8.self)
    }

    /// Whether the terminal shows what is typed.
    var echoes: Bool {
        var mode = termios()
        return tcgetattr(screen, &mode) == 0 && mode.c_lflag & tcflag_t(ECHO) != 0
    }

    func type(_ text: String) {
        _ = text.withCString { write(screen, $0, strlen($0)) }
    }

    nonisolated(nonsending) func wait(until shows: String) async throws {
        while !screenText.contains(shows) { try await Task.sleep(for: .milliseconds(5)) }
    }

    /// How the program ended: its exit code, or the signal that killed it.
    nonisolated(nonsending) func end() async throws -> (exitCode: Int32?, signal: Int32?, output: String, errorText: String) {
        var status: Int32 = 0
        while waitpid(pid, &status, WNOHANG) == 0 {
            // Read, so that the program is never stopped by a full terminal.
            _ = screenText
            try await Task.sleep(for: .milliseconds(5))
        }
        pid = 0
        let signal = status & 0x7F
        return (signal == 0 ? (status >> 8) & 0xFF : nil, signal == 0 ? nil : signal,
                try String(contentsOfFile: path("out"), encoding: .utf8),
                try String(contentsOfFile: path("err"), encoding: .utf8))
    }
}

private struct NotStarted: Error {}

/// The built command signed again as it would be in a signed or a source build. The group's name is too long for a
/// socket, so the command says where it would look without trying it, and it may connect nowhere: nothing of the
/// user's is reached.
@Suite struct VaultkeepSignatureTests {
    private static let group = "TEAMID1234.dev.vaultkeep." + String(repeating: "x", count: 80)

    @Test(arguments: [(String?.some(group), true), (String?.none, false),
                      // The team identifier was empty.
                      (".dev.vaultkeep", false)])
    func theCommandTakesItsFolderFromItsOwnSignature(group: String?, shared: Bool) throws {
        let folder = URL.temporaryDirectory.appending(path: "vk-signed-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let command = folder.appending(path: "vaultkeep")
        try FileManager.default.copyItem(at: builtExecutable(), to: command)
        var arguments = ["--force", "--sign", "-"]
        if let group {
            let entitlements = folder.appending(path: "command.entitlements")
            try PropertyListSerialization.data(
                fromPropertyList: ["com.apple.security.application-groups": [group]], format: .xml, options: 0
            ).write(to: entitlements)
            arguments += ["--entitlements", entitlements.path(percentEncoded: false)]
        }
        #expect(try run(URL(filePath: "/usr/bin/codesign"), arguments + [command.path(percentEncoded: false)]).status == 0)
        let status = try run(URL(filePath: "/usr/bin/sandbox-exec"),
                             ["-p", "(version 1)(allow default)(deny network-outbound)",
                              command.path(percentEncoded: false), "status"])
        #expect(status.status != 0)
        #expect(status.error.contains("/Library/Group Containers/\(Self.group)/") == shared)
    }

    private func run(_ program: URL, _ arguments: [String]) throws -> (status: Int32, error: String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = program
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("VAULTKEEP_") }
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
