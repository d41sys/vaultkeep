import ArgumentParser
import Darwin
import Foundation

/// A command whose output goes through a filter. It is a second process, unlike what `Run` becomes, in the same process
/// group: what the terminal sends with Ctrl-C and Ctrl-Z reaches both.
enum FilteredCommand {
    /// Signals meant for the command that only this process gets.
    private static let passedOn = [SIGINT, SIGQUIT, SIGTERM, SIGHUP, SIGUSR1, SIGUSR2, SIGWINCH]

    /// Runs `command` to its end and gives back its exit code. Ends by the same signal as the command, if one ended it.
    static func run(_ command: [String], hiding values: [String]) throws -> ExitCode {
        // The reader of our output may leave. The command then finds out by itself, as it would without us.
        var ignored = [SIGPIPE]
        let wasPipeIgnored = signal(SIGPIPE, SIG_IGN).map(isIgnored) ?? false
        if wasPipeIgnored { ignored = [] }
        // What is ignored already, such as SIGHUP under nohup, is ignored by the command too.
        let signals = passedOn.filter { number in
            var action = sigaction()
            return sigaction(number, nil, &action) == 0 && !isIgnored(action.__sigaction_u.__sa_handler)
        }
        for number in signals where number != SIGWINCH { signal(number, SIG_IGN) }

        let output = try Relay(to: STDOUT_FILENO, hiding: values), errors = try Relay(to: STDERR_FILENO, hiding: values)
        let child = Child()
        // No signal is looked at before there is a process to send it to.
        let problem = child.queue.sync {
            child.listen(for: signals)
            return child.start(command, output: output.input, errors: errors.input, resetting: ignored + signals)
        }
        output.start()
        errors.start()
        if problem != 0 {
            output.wait()
            errors.wait()
            throw Run.cannotStart(command[0], problem)
        }
        let status = child.wait()
        // Something it left behind may still write. Ctrl-C has to end that, and us.
        for number in signals { signal(number, SIG_DFL) }
        output.wait()
        errors.wait()

        let ending = status & 0x7f
        guard ending != 0 else { return ExitCode((status >> 8) & 0xff) }
        // So that a shell sees what it would have seen, without a second crash report.
        var none = rlimit()
        setrlimit(RLIMIT_CORE, &none)
        signal(ending, SIG_DFL)
        kill(getpid(), ending)
        return ExitCode(128 + ending)
    }

    private static func isIgnored(_ handler: sig_t?) -> Bool {
        unsafeBitCast(handler, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self)
    }
}

/// The process of the command, and the signals that are sent on to it.
private final class Child: @unchecked Sendable {
    let queue = DispatchQueue(label: "vaultkeep-run")
    // Only touched on `queue`.
    private var process: pid_t = 0
    private var sources: [DispatchSourceSignal] = []

    func listen(for signals: [Int32]) {
        sources = signals.map { number in
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { [unowned self] in
                // The keyboard of a terminal sends these to every process in front, so the command has it already.
                // Twice means "stop without cleaning up" to many programs.
                if [SIGINT, SIGQUIT, SIGWINCH].contains(number), Self.isInFront { return }
                if process > 0 { kill(process, number) }
            }
            source.activate()
            return source
        }
    }

    private static var isInFront: Bool {
        let terminal = open("/dev/tty", O_RDONLY | O_NOCTTY)
        guard terminal >= 0 else { return false }
        defer { close(terminal) }
        return tcgetpgrp(terminal) == getpgrp()
    }

    /// Gives back an error number, or 0.
    func start(_ command: [String], output: Int32, errors: Int32, resetting signals: [Int32]) -> Int32 {
        defer {
            close(output)
            close(errors)
        }
        var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, errors, STDERR_FILENO)
        var usual = sigset_t()
        sigemptyset(&usual)
        for number in signals { sigaddset(&usual, number) }
        posix_spawnattr_setsigdefault(&attributes, &usual)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF))
        var arguments = command.map { strdup($0) } + [nil]
        defer { arguments.forEach { free($0) } }
        return posix_spawnp(&process, command[0], &actions, &attributes, &arguments, environ)
    }

    /// How the process ended, as `waitpid` says it.
    func wait() -> Int32 {
        let process = queue.sync { self.process }
        // First without taking it away: its number must not go to another process while a signal is on its way.
        var info = siginfo_t()
        while waitid(P_PID, id_t(process), &info, WEXITED | WNOWAIT) != 0, errno == EINTR {}
        queue.sync {
            self.process = 0
            sources.forEach { $0.cancel() }
        }
        var status: Int32 = 0
        while waitpid(process, &status, 0) < 0, errno == EINTR {}
        return status
    }
}

/// Carries one of the streams of the command to ours, through the filter.
private final class Relay: @unchecked Sendable {
    /// The end that the command writes to.
    let input: Int32
    private let source: Int32
    private let target: Int32
    /// Only touched on the thread of `start`.
    private var filter: SecretFilter
    private let ended = DispatchSemaphore(value: 0)

    init(to target: Int32, hiding values: [String]) throws {
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { throw AppConnection.fail("The command cannot be started: \(String(cString: strerror(errno))).", code: 1) }
        // The command gets a copy of its end and nothing else.
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        (source, input) = (ends[0], ends[1])
        self.target = target
        filter = SecretFilter(values)
    }

    func start() {
        Thread { [self] in
            relay()
            close(source)
            ended.signal()
        }.start()
    }

    func wait() { ended.wait() }

    private func relay() {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(source, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            guard write(filter.pass(buffer[..<count])) else { return }
        }
        _ = write(filter.finish())
    }

    /// False if nobody reads any more.
    private func write(_ bytes: [UInt8]) -> Bool {
        var written = 0
        return bytes.withUnsafeBytes { bytes in
            while written < bytes.count {
                let count = Darwin.write(target, bytes.baseAddress! + written, bytes.count - written)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                written += count
            }
            return true
        }
    }
}
