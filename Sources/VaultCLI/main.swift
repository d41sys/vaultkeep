import Foundation
import VaultCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private enum PasswordInputError: LocalizedError {
    case notATTY
    case terminalControlFailed
    case readFailed
    case tooLong(Int)
    case empty
    case invalidUTF8

    var errorDescription: String? {
        switch self {
        case .notATTY:
            return "Standard input is not a TTY. Pass --password-stdin to supply the master password via stdin."
        case .terminalControlFailed:
            return "Unable to configure terminal echo state for password entry."
        case .readFailed:
            return "Failed to read master password from input."
        case .tooLong(let limit):
            return "Master password input exceeds the \(limit)-byte limit."
        case .empty:
            return "Master password cannot be empty."
        case .invalidUTF8:
            return "Master password input is not valid UTF-8."
        }
    }
}

private let maxPasswordBytes = 4096
private let appGroupIdentifier = "group.dev.vaultkeep"

private func resolveDefaultVaultPath() -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let appSupportPath = home
        .appending(path: "Library/Application Support/VaultKeep/vault.vaultkeep")
        .path(percentEncoded: false)
    let appGroupPath = home
        .appending(path: "Library/Group Containers/\(appGroupIdentifier)/Vault/vault.vaultkeep")
        .path(percentEncoded: false)

    if FileManager.default.fileExists(atPath: appSupportPath) {
        return appSupportPath
    }
    if FileManager.default.fileExists(atPath: appGroupPath) {
        return appGroupPath
    }
    return appSupportPath
}

private func zeroize(_ bytes: inout [UInt8]) {
    guard !bytes.isEmpty else { return }
    bytes.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress, raw.count > 0 else { return }
        _ = memset_s(base, raw.count, 0, raw.count)
    }
}

private func writeAll(_ text: String, to fd: Int32) {
    let data = Array(text.utf8)
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var written = 0
        while written < raw.count {
            let n = write(fd, base.advanced(by: written), raw.count - written)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            written += n
        }
    }
}

private func readBoundedPasswordLine(from fd: Int32, maxBytes: Int) throws -> String {
    var buffer = [UInt8](repeating: 0, count: maxBytes + 1)
    defer { zeroize(&buffer) }

    var byte: UInt8 = 0
    defer {
        withUnsafeMutableBytes(of: &byte) { raw in
            if let base = raw.baseAddress {
                _ = memset_s(base, raw.count, 0, raw.count)
            }
        }
    }

    var count = 0
    while true {
        let n = read(fd, &byte, 1)
        if n < 0 {
            if errno == EINTR { continue }
            throw PasswordInputError.readFailed
        }
        if n == 0 {
            break
        }
        if byte == 0x0A { // LF
            break
        }
        if count >= maxBytes {
            throw PasswordInputError.tooLong(maxBytes)
        }
        buffer[count] = byte
        count += 1
    }

    // Strip optional trailing CR from CRLF line endings.
    if count > 0 && buffer[count - 1] == 0x0D {
        count -= 1
    }
    guard count > 0 else {
        throw PasswordInputError.empty
    }
    guard let password = String(bytes: buffer[0..<count], encoding: .utf8) else {
        throw PasswordInputError.invalidUTF8
    }
    return password
}

private func readPasswordFromTTY(maxBytes: Int) throws -> String {
    guard isatty(STDIN_FILENO) != 0 else {
        throw PasswordInputError.notATTY
    }

    var original = termios()
    guard tcgetattr(STDIN_FILENO, &original) == 0 else {
        throw PasswordInputError.terminalControlFailed
    }

    var noEcho = original
    noEcho.c_lflag &= ~tcflag_t(ECHO)

    guard tcsetattr(STDIN_FILENO, TCSANOW, &noEcho) == 0 else {
        throw PasswordInputError.terminalControlFailed
    }

    defer {
        var restore = original
        _ = tcsetattr(STDIN_FILENO, TCSANOW, &restore)
        writeAll("\n", to: STDERR_FILENO)
    }

    writeAll("Master password: ", to: STDERR_FILENO)
    return try readBoundedPasswordLine(from: STDIN_FILENO, maxBytes: maxBytes)
}

private func readMasterPassword(useStdin: Bool) throws -> String {
    if useStdin {
        return try readBoundedPasswordLine(from: STDIN_FILENO, maxBytes: maxPasswordBytes)
    }
    return try readPasswordFromTTY(maxBytes: maxPasswordBytes)
}

private func emit(_ text: String, to fd: Int32) {
    guard !text.isEmpty else { return }
    if text.hasSuffix("\n") {
        writeAll(text, to: fd)
    } else {
        writeAll(text + "\n", to: fd)
    }
}

signal(SIGPIPE, SIG_IGN)

let arguments = Array(CommandLine.arguments.dropFirst())
let result = VaultCLIEngine.run(
    arguments: arguments,
    defaultVaultPath: resolveDefaultVaultPath(),
    currentDirectory: FileManager.default.currentDirectoryPath,
    readPassword: readMasterPassword(useStdin:)
)

emit(result.stdout, to: STDOUT_FILENO)
emit(result.stderr, to: STDERR_FILENO)
exit(result.exitCode)
