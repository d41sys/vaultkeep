import Foundation

/// The names of the copies that one device keeps of one vault in a folder the user picked, one per day:
///
///     VaultKeep-<yyyy-MM-dd>-<vault>-<device>.vaultkeep
///
/// Other devices and other vaults can use the same folder.
public struct BackupFolderNames: Sendable {
    public static let keptCopies = 30
    private static let prefix = "VaultKeep-"
    private let suffix: String
    private let deviceEnd: String

    public init(vaultID: UUID, deviceID: UUID) {
        deviceEnd = "-\(deviceID.uuidString.prefix(8)).vaultkeep"
        suffix = "-\(vaultID.uuidString.prefix(8))\(deviceEnd)"
    }

    public func name(on date: Date, in timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        return Self.prefix + String(format: "%04d-%02d-%02d", day.year!, day.month!, day.day!) + suffix
    }

    /// Whether `name` is exactly one that this device gives this vault's copies.
    public func isOwn(_ name: String) -> Bool { isDated(name, endingIn: suffix) }

    /// Whether `name` is one that this device gives the copies of some vault.
    func isOfThisDevice(_ name: String) -> Bool { isDated(name, endingIn: deviceEnd) }

    /// The day a copy of this name was made on; midnight GMT stands for it.
    public static func day(of name: String) -> Date? {
        try? Date(String(name.dropFirst(prefix.count).prefix(10)), strategy: .iso8601.year().month().day())
    }

    private func isDated(_ name: String, endingIn end: String) -> Bool {
        guard name.hasPrefix(Self.prefix), name.hasSuffix(end),
              name.utf8.count == Self.prefix.utf8.count + 10 + suffix.utf8.count else { return false }
        return name.dropFirst(Self.prefix.count).prefix(10).utf8.enumerated().allSatisfy { i, c in
            i == 4 || i == 7 ? c == UInt8(ascii: "-") : (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(c)
        }
    }

    /// Whether `name` is one that `BackupFolder.write` gives a copy while it is being written.
    func isOwnTemporary(_ name: String) -> Bool {
        guard name.hasPrefix("."), name.count > 38 else { return false }
        let target = name.dropFirst().dropLast(37), end = name.suffix(37)
        return end.hasPrefix(".") && UUID(uuidString: String(end.dropFirst()))?.uuidString == String(end.dropFirst())
            && isOwn(String(target))
    }

    func temporaryName(for name: String) -> String { ".\(name).\(UUID().uuidString)" }

    /// Which of `own`, names for which `isOwn` is true, go once `new` is written: all but the newest `keptCopies`.
    /// `new` stays. Those dated after it were made while the clock was ahead, and go first.
    public func surplus(of own: [String], keeping new: String) -> [String] {
        let others = own.filter { $0 != new }.sorted(by: >)
        let ordered = others.filter { $0 < new } + others.filter { $0 > new }
        return Array(ordered.dropFirst(Self.keptCopies - 1))
    }
}

public enum BackupFolderError: Error, Equatable {
    /// The folder is not there, e.g. its disk is not connected.
    case folderMissing
    /// A file that is not this vault's copy has the name the copy needs.
    case nameTaken
    /// The file that was written does not hold what was written.
    case readBackDiffers
    /// Whoever asked for the copy no longer wants it.
    case abandoned
}

/// The copies in a folder the user picked. The folder is not trusted: it can hold anything, and a file is this
/// device's copy of this vault only if its name and its contents both say so. Nothing else is changed or removed,
/// but for what an interrupted write of such a copy left under its temporary name.
///
/// Every call reads or writes the folder, which can take any time: never on the main thread, nor with the vault's lock.
public struct BackupFolder: Sendable {
    public let url: URL
    public let vaultID: UUID
    public let names: BackupFolderNames

    public init(url: URL, vaultID: UUID, deviceID: UUID) {
        self.url = url
        self.vaultID = vaultID
        names = BackupFolderNames(vaultID: vaultID, deviceID: deviceID)
    }

    /// Writes `data`, the vault file, as the copy of the day of `date`, replacing an earlier one of that day in one
    /// step, and reads it back. Returns its name. The caller has opened `data` with the vault. `isWanted` is asked
    /// before anything is changed and again last before the replacement, after `willReplace`; `written` runs between
    /// the replacement and the reading.
    public func write(_ data: Data, on date: Date, isWanted: () -> Bool = { true },
                      willReplace: () -> Void = {}, written: () -> Void = {}) throws -> String {
        guard try UnlockedVault.vaultID(in: data) == vaultID else { throw VaultError.otherVault }
        let name = names.name(on: date)
        // The disk may not tell upper from lower case.
        for other in try entries() where other.caseInsensitiveCompare(name) == .orderedSame {
            guard other == name, isCopy(name) else { throw BackupFolderError.nameTaken }
        }
        guard isWanted() else { throw BackupFolderError.abandoned }
        try removeUnfinished()
        let temporaryName = names.temporaryName(for: name)
        let file = url.appending(path: name), temporary = url.appending(path: temporaryName)
        Self.inUse.insert(temporaryName)
        defer {
            try? FileManager.default.removeItem(at: temporary)
            Self.inUse.remove(temporaryName)
        }
        let descriptor = open(temporary.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Self.posixError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        willReplace()
        // Given up between this and the rename, the copy still takes its place: no lock is held over a disk call.
        guard isWanted() else { throw BackupFolderError.abandoned }
        guard rename(temporary.path(percentEncoded: false), file.path(percentEncoded: false)) == 0 else {
            throw Self.posixError()
        }
        written()
        guard try Data(contentsOf: file, options: .uncached) == data else { throw BackupFolderError.readBackDiffers }
        return name
    }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    /// The temporary names that writes in this process have yet to rename or remove.
    private final class InUse: @unchecked Sendable {
        private let lock = NSLock()
        private var names: Set<String> = []
        func insert(_ name: String) { lock.withLock { _ = names.insert(name) } }
        func remove(_ name: String) { lock.withLock { _ = names.remove(name) } }
        func contains(_ name: String) -> Bool { lock.withLock { names.contains(name) } }
    }

    private static let inUse = InUse()

    /// Removes what an interrupted `write` of this device left: a copy of the vault that nothing else lists. It can
    /// be incomplete, so only its name tells whose it is.
    private func removeUnfinished() throws {
        for name in try entries() where names.isOwnTemporary(name) && !Self.inUse.contains(name) && isRegular(name) {
            try? FileManager.default.removeItem(at: url.appending(path: name))
        }
    }

    /// What the copy `name` holds; nil if the folder has no such file that can be read.
    public func contents(of name: String) throws -> Data? {
        _ = try entries()
        return try? Data(contentsOf: url.appending(path: name), options: .uncached)
    }

    /// Removes the oldest copies beyond `BackupFolderNames.keptCopies`.
    public func prune(keeping new: String) throws {
        try remove(names.surplus(of: copies(), keeping: new))
    }

    /// The copies that do not hold the wrapping of the vault key that `current`, the vault file, holds: an earlier
    /// master password may open them. One that cannot be read, e.g. a newer version's, is not among them.
    public func copiesUnderOtherPasswords(than current: Data) throws -> [String] {
        let wrapping = try UnlockedVault.passwordKey(in: current).value
        return try copies().filter {
            guard let data = try? Data(contentsOf: url.appending(path: $0)),
                  let other = try? UnlockedVault.passwordKey(in: data).value else { return false }
            return other != wrapping
        }
    }

    /// Removes what `copiesUnderOtherPasswords` lists, once the copy `proof` is seen to hold the wrapping of
    /// `current`; otherwise throws `passwordChanged` and removes nothing. Returns how many were removed.
    public func removeCopiesUnderOtherPasswords(than current: Data, provenBy proof: String) throws -> Int {
        try removeUnfinished()
        let old = try copiesUnderOtherPasswords(than: current)
        guard let data = try contents(of: proof),
              try UnlockedVault.passwordKey(in: data).value == UnlockedVault.passwordKey(in: current).value else {
            throw VaultError.passwordChanged
        }
        try remove(old)
        return old.count
    }

    private func entries() throws -> [String] {
        // The bookmark follows a folder into the Trash, and what is there goes when the Trash is emptied.
        guard !url.pathComponents.contains(where: { $0 == ".Trash" || $0 == ".Trashes" }) else {
            throw BackupFolderError.folderMissing
        }
        do {
            return try FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false))
        } catch CocoaError.fileReadNoSuchFile {
            throw BackupFolderError.folderMissing
        }
    }

    private func copies() throws -> [String] { try entries().filter { names.isOwn($0) && isCopy($0) } }

    /// The files to check: those with a name this device gives copies, whatever they hold, so that a damaged one is
    /// not left out. `ofAnyVault` where the vault file no longer says which vault is meant.
    public func namedCopies(ofAnyVault: Bool) throws -> [String] {
        try entries().filter { (ofAnyVault ? names.isOfThisDevice($0) : names.isOwn($0)) && isRegular($0) }
    }

    /// Whether the file says it is of this vault. A link or a folder of that name is not a copy.
    private func isCopy(_ name: String) -> Bool {
        isRegular(name) && VaultStore.isVaultFile(url.appending(path: name), of: vaultID)
    }

    private func isRegular(_ name: String) -> Bool {
        let path = url.appending(path: name).path(percentEncoded: false)
        return (try? FileManager.default.attributesOfItem(atPath: path)[.type]) as? FileAttributeType == .typeRegular
    }

    private func remove(_ copies: [String]) throws {
        for name in copies { try FileManager.default.removeItem(at: url.appending(path: name)) }
    }
}
