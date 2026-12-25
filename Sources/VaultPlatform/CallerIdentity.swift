#if os(macOS)
import Darwin
import Foundation
import LocalTransport

/// Who sent a request, as the operating system reports it. The caller says nothing about itself.
public struct CallerIdentity: Equatable, Sendable {
    /// A POSIX session, told apart from a later one with the same number by when its leader started.
    public struct Session: Hashable, Sendable {
        public var leader: pid_t
        public var startSeconds: Int
        public var startMicroseconds: Int32

        public init(leader: pid_t, startSeconds: Int, startMicroseconds: Int32) {
            self.leader = leader
            self.startSeconds = startSeconds
            self.startMicroseconds = startMicroseconds
        }

        /// The session of everything opened from the Dock or Finder: it must never get a lasting approval.
        public var isLaunchd: Bool { leader == 1 }
    }

    public var session: Session
    /// The path of the program that connected, or of its parent if that is VaultKeep's own command.
    public var program: String
    /// The nearest parent that is an app, as the path of its bundle.
    public var app: String?

    public init(session: Session, program: String, app: String?) {
        self.session = session
        self.program = program
        self.app = app
    }

    /// Where `vaultkeep` is, next to this app: inside its bundle, or in the same build folder.
    public static var ownCommandPaths: [String] {
        [Bundle.main.bundleURL.appending(path: "Contents/Helpers/vaultkeep"),
         Bundle.main.executableURL?.deletingLastPathComponent().appending(path: "vaultkeep")]
            .compactMap { $0?.path(percentEncoded: false) }
    }

    /// Nil if any of it cannot be read, for example because the session's leader or the caller has exited.
    public static func lookUp(_ peer: LocalPeer, ownCommandPaths: [String]) -> CallerIdentity? {
        let sessionID = getsid(peer.pid)
        guard sessionID > 0, let leader = process(sessionID), Int32(leader.kp_proc.p_stat) != SZOMB,
              let caller = process(peer.pid), var program = path(of: peer.auditToken) else { return nil }
        let parent = caller.kp_eproc.e_ppid

        if ownCommandPaths.contains(where: { resolved($0) == resolved(program) }) {
            guard let parentPath = path(of: parent) else { return nil }
            program = parentPath
        }

        var app: String?
        var next = parent
        // Bounded, should process IDs be reused into a circle while they are followed.
        for _ in 0..<64 where next > 1 && app == nil {
            guard let ancestor = process(next) else { return nil }
            // A parent whose file was replaced while it ran has no path; it is passed over.
            app = path(of: next).flatMap(appBundle)
            next = ancestor.kp_eproc.e_ppid
        }

        // Asked again last: the caller is still the process that sent the request, with the same parent and in the
        // same session, so nothing above was read from a successor of an ID.
        guard path(of: peer.auditToken) != nil, process(peer.pid)?.kp_eproc.e_ppid == parent,
              getsid(peer.pid) == sessionID else { return nil }

        let started = leader.kp_proc.p_un.__p_starttime
        return CallerIdentity(
            session: Session(leader: sessionID, startSeconds: started.tv_sec, startMicroseconds: started.tv_usec),
            program: program, app: app)
    }

    private static func process(_ pid: pid_t) -> kinfo_proc? {
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        // For a process that is gone, the call succeeds and returns nothing.
        guard sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid
        else { return nil }
        return info
    }

    private static func path(of pid: pid_t) -> String? {
        readPath { proc_pidpath(pid, $0, $1) }
    }

    /// Fails once that very process has exited, also if its ID is in use again.
    private static func path(of token: audit_token_t) -> String? {
        var token = token
        return readPath { proc_pidpath_audittoken(&token, $0, $1) }
    }

    private static func readPath(_ read: (UnsafeMutableRawPointer?, UInt32) -> Int32) -> String? {
        // PROC_PIDPATHINFO_MAXSIZE, which Swift does not import.
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = buffer.withUnsafeMutableBytes { read($0.baseAddress, UInt32($0.count)) }
        return length > 0 ? String(decoding: buffer.prefix(Int(length)), as: UTF8.self) : nil
    }

    private static func resolved(_ path: String) -> String {
        URL(filePath: path).resolvingSymlinksInPath().path(percentEncoded: false)
    }

    private static func appBundle(_ executable: String) -> String? {
        guard let end = executable.range(of: ".app/Contents/MacOS/", options: .backwards) else { return nil }
        return String(executable[..<end.lowerBound]) + ".app"
    }
}
#endif
