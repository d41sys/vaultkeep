import Foundation

/// A file VaultKeep writes to a place the user picked.
enum UserFile {
    /// Writes a new file that only the user can read, and moves it to `url` once it is whole. If it throws, there is no
    /// part of a file, and one that was at `url` is still there.
    static func write(_ data: Data, to url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // On the volume of `url`, and a place the sandbox lets the app write to.
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                 appropriateFor: url, create: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: url.lastPathComponent)
        let descriptor = open(file.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw posixError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        // Not `replaceItemAt`, which would give the new file the permissions of the one it replaces.
        guard rename(file.path(percentEncoded: false), url.path(percentEncoded: false)) == 0 else { throw posixError() }
    }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
