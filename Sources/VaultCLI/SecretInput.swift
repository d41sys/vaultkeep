import ArgumentParser
import Darwin

/// A secret coming in: never an argument, never the environment. What is read into our own memory is wiped; the
/// string it becomes lives until the program ends.
enum SecretInput {
    /// Far more than any secret, and a bound on what a wrong pipe can feed us.
    private static let capacity = 64 * 1024

    /// From standard input if the command was told so, and otherwise asked for. A terminal as standard input would show
    /// what is typed, so it is asked for then too.
    static func read(_ prompt: String, fromStandardInput: Bool) throws -> String {
        if fromStandardInput, isatty(STDIN_FILENO) == 0 { return try standardInput() }
        return try ask(prompt)
    }

    /// Asked for on the terminal, which does not show it. The system restores the terminal also when a signal ends or
    /// stops the program at the prompt.
    private static func ask(_ prompt: String) throws -> String {
        // A terminal takes at most 1024 bytes in one line.
        try withBuffer(1100) { buffer in
            guard readpassphrase(prompt, buffer.baseAddress, buffer.count, RPP_ECHO_OFF | RPP_REQUIRE_TTY) != nil
            else {
                throw ValidationError("There is no terminal to ask for the password on. Pass it with --password-stdin.")
            }
            return strlen(buffer.baseAddress!)
        }
    }

    /// All of standard input, without one trailing newline.
    private static func standardInput() throws -> String {
        try withBuffer(capacity) { buffer in
            var length = 0
            while length < buffer.count {
                let count = Darwin.read(STDIN_FILENO, buffer.baseAddress! + length, buffer.count - length)
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw AppConnection.fail("Standard input cannot be read.", code: 1)
                }
                length += count
            }
            guard length < buffer.count else { throw ValidationError("Standard input is too long for a password.") }
            if length > 0, buffer[length - 1] == UInt8(ascii: "\n") { length -= 1 }
            // Most likely a command before us in a pipe failed.
            guard length > 0 else { throw ValidationError("There is no password on standard input.") }
            return length
        }
    }

    /// The first `fill` bytes of a buffer as text, and the buffer wiped whatever happens.
    private static func withBuffer(_ size: Int, fill: (UnsafeMutableBufferPointer<CChar>) throws -> Int) throws -> String {
        let buffer = UnsafeMutableBufferPointer<CChar>.allocate(capacity: size)
        defer {
            _ = memset_s(buffer.baseAddress, size, 0, size)
            buffer.deallocate()
        }
        let length = try fill(buffer)
        let bytes = UnsafeRawBufferPointer(UnsafeBufferPointer(rebasing: buffer[..<length]))
        guard let text = String(bytes: bytes, encoding: .utf8) else {
            throw ValidationError("The password is not UTF-8 text.")
        }
        return text
    }
}
