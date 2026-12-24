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
/// blocking, so a test can answer it from the same process. Neither stream is a terminal. Cancelling the calling
/// task, for example by a time limit, ends the program.
func vaultkeep(_ arguments: [String], input: Data = Data()) async throws -> CLIResult {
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
    process.standardInput = try FileHandle(forReadingFrom: stdin)
    process.standardOutput = try FileHandle(forWritingTo: stdout)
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

    return CLIResult(output: try Data(contentsOf: stdout), errorOutput: try Data(contentsOf: stderr),
                     exitCode: process.terminationStatus)
}

private struct ExecutableNotBuilt: Error {}

/// The `vaultkeep` product next to this test bundle (same build directory).
private func builtExecutable() throws -> URL {
    let packageRoot = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let candidates = Bundle.allBundles.map { $0.bundleURL.deletingLastPathComponent() }
        + [packageRoot.appending(path: ".build/debug")]
    guard let found = candidates.map({ $0.appending(path: "vaultkeep") })
        .first(where: { FileManager.default.isExecutableFile(atPath: $0.path(percentEncoded: false)) })
    else { throw ExecutableNotBuilt() }
    return found
}
