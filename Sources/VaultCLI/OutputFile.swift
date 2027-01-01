import ArgumentParser
import Darwin
import Foundation

/// A file that a command writes whole or not at all, and that only the user can read.
enum OutputFile {
    static func write(_ data: Data, to output: String, force: Bool) throws {
        // Beside the output, and moved there once it is whole: if anything fails, the old file is untouched.
        let whole = "\(output).\(UUID().uuidString)"
        let descriptor = open(whole, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Self.failed(output) }
        defer { unlink(whole) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.synchronize()
            try file.close()
        } catch {
            throw AppConnection.fail("\(output) cannot be written: \(error.localizedDescription)", code: 1)
        }
        // Not replacing it is left to the system, so that a file that came meanwhile is safe too.
        guard renamex_np(whole, output, force ? 0 : UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? Self.alreadyThere(output) : Self.failed(output)
        }
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    static func isSame(_ a: String, _ b: String) -> Bool {
        var first = stat(), second = stat()
        return stat(a, &first) == 0 && stat(b, &second) == 0 && first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    static func alreadyThere(_ path: String) -> ExitCode {
        AppConnection.fail("\(path) is already there. To replace it: --force. Nothing was written.", code: 1)
    }

    private static func failed(_ path: String) -> ExitCode {
        let reason = errno
        return AppConnection.fail("\(path) cannot be written: \(String(cString: strerror(reason))).", code: 1)
    }
}
