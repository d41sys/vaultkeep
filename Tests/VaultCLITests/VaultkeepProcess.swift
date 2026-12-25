import Foundation

/// What a finished run of `vaultkeep` showed.
struct CLIResult: Sendable {
    var output: Data
    var errorOutput: Data
    var exitCode: Int32

    var text: String { String(decoding: output, as: UTF8.self) }
    var errorText: String { String(decoding: errorOutput, as: UTF8.self) }
}

/// Runs the built `vaultkeep` with `arguments` and `input` on standard input, and waits for it to end without
/// blocking, so a test can answer it from the same process. The streams named in `terminals` are terminals, the
/// others are not. Cancelling the calling
/// task, for example by a time limit, ends the program.
///
/// `socket` is where the program looks for the app. It is always set, so that no test reaches a VaultKeep the person
/// running the tests has open: without one, nothing listens there.
func vaultkeep(_ arguments: [String], input: Data = Data(), socket: String = "/nonexistent/cli.sock",
               terminals: Set<OutputStream> = []) async throws -> CLIResult {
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
    process.executableURL = try builtExecutable()
    process.arguments = arguments
    process.environment = ProcessInfo.processInfo.environment
        .merging(["VAULTKEEP_CLI_SOCKET": socket]) { _, new in new }
    process.standardInput = try FileHandle(forReadingFrom: stdin)
    let outputTerminal = terminals.contains(.output) ? try Terminal() : nil
    let errorTerminal = terminals.contains(.error) ? try Terminal() : nil
    process.standardOutput = try outputTerminal?.program ?? FileHandle(forWritingTo: stdout)
    process.standardError = try errorTerminal?.program ?? FileHandle(forWritingTo: stderr)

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

    return CLIResult(output: try outputTerminal?.shown() ?? Data(contentsOf: stdout),
                     errorOutput: try errorTerminal?.shown() ?? Data(contentsOf: stderr),
                     exitCode: process.terminationStatus)
}

enum OutputStream: Sendable { case output, error }

/// A pseudo-terminal that passes on the bytes unchanged. It holds what is written until it is read, which is enough
/// for the few lines of a test.
private struct Terminal {
    private let screen: FileHandle
    let program: FileHandle

    init() throws {
        var screen: Int32 = 0, program: Int32 = 0
        var mode = termios()
        cfmakeraw(&mode)
        guard openpty(&screen, &program, nil, &mode, nil) == 0 else { throw NoTerminal() }
        _ = fcntl(screen, F_SETFL, O_NONBLOCK)
        self.screen = FileHandle(fileDescriptor: screen, closeOnDealloc: true)
        self.program = FileHandle(fileDescriptor: program, closeOnDealloc: true)
    }

    /// What the program wrote. Read while our end of it is still open, so that nothing is discarded.
    func shown() throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(screen.fileDescriptor, &buffer, buffer.count)
            guard count > 0 else { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}

private struct NoTerminal: Error {}
private struct Crashed: Error { var signal: Int32 }
private struct ExecutableNotBuilt: Error {}

private final class InThisBundle {}

/// The `vaultkeep` product next to this test bundle (same build directory), never one from an earlier build.
func builtExecutable() throws -> URL {
    let found = Bundle(for: InThisBundle.self).bundleURL.deletingLastPathComponent().appending(path: "vaultkeep")
    guard FileManager.default.isExecutableFile(atPath: found.path(percentEncoded: false))
    else { throw ExecutableNotBuilt() }
    return found
}
