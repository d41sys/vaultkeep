import Foundation
import Testing
@testable import VaultCore

/// The copies in a folder the user picked: which file is written, which go, and that nothing else is touched.
@Suite final class BackupFolderTests {
    private let root = FileManager.default.temporaryDirectory
        .appending(path: "BackupFolderTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    private let vault: UnlockedVault
    private let device = UUID(), start = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        vault = try UnlockedVault.create(password: BackupTests.password, kdf: BackupTests.kdf)
        vault.add(CredentialDraft(title: "Example"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        try? FileManager.default.removeItem(at: root)
    }

    private var folder: BackupFolder { BackupFolder(url: root, vaultID: vault.vaultID, deviceID: device) }
    private func day(_ n: Int) -> Date { start.addingTimeInterval(Double(n) * 86400) }
    private func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() }
    private func put(_ data: Data, as name: String) throws { try data.write(to: root.appending(path: name)) }
    private func read(_ name: String) throws -> Data { try Data(contentsOf: root.appending(path: name)) }

    @Test func oneFilePerVaultDeviceAndDayIsReplacedAndReadBack() throws {
        let first = try folder.write(vault.serialized(), on: day(0))
        vault.add(CredentialDraft(title: "Another"))
        let later = try vault.serialized()

        let second = try folder.write(later, on: day(0).addingTimeInterval(60))

        #expect(first == second)
        #expect(try names() == [first])
        #expect(try read(first) == later)
        #expect(first.wholeMatch(of: /VaultKeep-\d{4}-\d{2}-\d{2}-[0-9A-F]{8}-[0-9A-F]{8}\.vaultkeep/) != nil)
    }

    @Test func theNewest30AreKeptAndNothingElseIsTouched() throws {
        let data = try vault.serialized()
        let other = try UnlockedVault.create(password: "other", kdf: BackupTests.kdf)
        let theirs = try BackupFolder(url: root, vaultID: vault.vaultID, deviceID: UUID()).write(data, on: day(-50))
        let otherVault = try BackupFolder(url: root, vaultID: other.vaultID, deviceID: device)
            .write(other.serialized(), on: day(-50))
        let own = folder.names.name(on: day(-60))
        let similar = [own.replacingOccurrences(of: ".vaultkeep", with: " 2.vaultkeep"),
                       own.replacingOccurrences(of: ".vaultkeep", with: ".vaultkeep.bak"),
                       "Copy of " + own, own.lowercased(), "notes.txt"]
        for name in similar { try put(data, as: name) }
        // Named like a copy of this vault and device, and not one by its contents.
        let impostors = [folder.names.name(on: day(-40)), folder.names.name(on: day(-41))]
        try put(other.serialized(), as: impostors[0])
        try put(Data("mine".utf8), as: impostors[1])
        let link = folder.names.name(on: day(-42))
        try FileManager.default.createSymbolicLink(at: root.appending(path: link),
                                                   withDestinationURL: root.appending(path: theirs))
        let foreign = Set(try names())

        var written: [String] = []
        for n in 0..<33 {
            written.append(try folder.write(data, on: day(n)))
            try folder.prune(keeping: written[n])
        }

        #expect(Set(try names()) == foreign.union(written.suffix(30)))
        #expect(foreign.isSuperset(of: similar + impostors + [link, theirs, otherVault]))
    }

    /// After the clock was set back, the copy just written is not the newest by name.
    @Test func theCopyJustWrittenStays() {
        let names = BackupFolderNames(vaultID: vault.vaultID, deviceID: device)
        let later = (1...30).map { names.name(on: day($0)) }
        let new = names.name(on: day(0))

        #expect(names.surplus(of: later + [new], keeping: new) == [later.first!])
    }

    @Test(arguments: [false, true])
    func aFileThatIsNotTheCopyKeepsTheNameItHas(otherCase: Bool) throws {
        let name = folder.names.name(on: day(0))
        let taken = otherCase ? name.lowercased() : name
        try put(Data("not a vault".utf8), as: taken)

        #expect(throws: BackupFolderError.nameTaken) { try folder.write(vault.serialized(), on: day(0)) }

        #expect(try names() == [taken])
        #expect(try read(taken) == Data("not a vault".utf8))
    }

    @Test func aDamagedVaultFileDoesNotReplaceAGoodCopy() throws {
        let good = try vault.serialized(), name = try folder.write(good, on: day(0))

        #expect(throws: (any Error).self) { try folder.write(good.dropLast(), on: day(0)) }

        #expect(try read(name) == good)
    }

    @Test func aMissingFolderIsNotMade() throws {
        let gone = BackupFolder(url: root.appending(path: "disk"), vaultID: vault.vaultID, deviceID: device)

        #expect(throws: BackupFolderError.folderMissing) { try gone.write(vault.serialized(), on: day(0)) }

        #expect(try names() == [])
    }

    @Test func aFolderThatGoesAwayDuringACopyIsAFailure() throws {
        #expect(throws: (any Error).self) {
            try folder.write(vault.serialized(), on: day(0), written: { try? FileManager.default.removeItem(at: root) })
        }
    }

    @Test func aCopyThatReadsBackDifferentlyIsAFailure() throws {
        let name = folder.names.name(on: day(0))

        #expect(throws: BackupFolderError.readBackDiffers) {
            try folder.write(vault.serialized(), on: day(0), written: { try? Data("changed".utf8).write(to: root.appending(path: name)) })
        }
    }

    @Test func onlyThisDevicesCopiesUnderAnEarlierPasswordAreRemoved() throws {
        let old = try vault.serialized()
        let oldName = try folder.write(old, on: day(0))
        let theirs = try BackupFolder(url: root, vaultID: vault.vaultID, deviceID: UUID()).write(old, on: day(0))
        let change = try UnlockedVault.passwordChange(of: vault.identity, from: BackupTests.password,
                                                      to: "battery staple", kdf: BackupTests.kdf)
        let current = try vault.serialized(adding: nil, changing: change)
        #expect(throws: VaultError.passwordChanged) {
            try folder.removeCopiesUnderOtherPasswords(than: current, provenBy: oldName)
        }
        #expect(try names() == [oldName, theirs].sorted())
        let new = try folder.write(current, on: day(1))

        #expect(try folder.copiesUnderOtherPasswords(than: current) == [oldName])
        #expect(try folder.removeCopiesUnderOtherPasswords(than: current, provenBy: new) == 1)

        #expect(try names() == [new, theirs].sorted())
    }

    /// What a process that was killed, or lost its disk, while writing leaves behind.
    private func leftover(of device: UUID, _ end: String = UUID().uuidString) -> String {
        let name = BackupFolderNames(vaultID: vault.vaultID, deviceID: device).name(on: day(-1))
        return ".\(name).\(end)"
    }

    @Test func leftoversOfThisDevicesInterruptedCopiesAreRemoved() throws {
        let kept = [leftover(of: UUID()), leftover(of: device, "notes"), leftover(of: device, UUID().uuidString.lowercased()),
                    String(leftover(of: device).dropFirst())]
        for name in kept { try put(Data("part".utf8), as: name) }
        try put(vault.serialized(), as: leftover(of: device))

        let name = try folder.write(vault.serialized(), on: day(0))

        #expect(try names() == (kept + [name]).sorted())
        try put(vault.serialized(), as: leftover(of: device))
        _ = try folder.removeCopiesUnderOtherPasswords(than: vault.serialized(), provenBy: name)
        #expect(try names() == (kept + [name]).sorted())
    }

    @Test func aCopyNoLongerWantedDoesNotTakeThePlaceOfTheOneThere() throws {
        let first = try vault.serialized(), name = try folder.write(first, on: day(0))
        vault.add(CredentialDraft(title: "Another"))

        #expect(throws: BackupFolderError.abandoned) {
            try folder.write(vault.serialized(), on: day(0), isWanted: { false })
        }

        #expect(try names() == [name])
        #expect(try read(name) == first)
    }

    @Test(arguments: [".Trash", ".Trashes/501"])
    func aFolderInTheTrashCountsAsMissing(trash: String) throws {
        let url = root.appending(path: "\(trash)/copies", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let trashed = BackupFolder(url: url, vaultID: vault.vaultID, deviceID: device)

        #expect(throws: BackupFolderError.folderMissing) { try trashed.write(vault.serialized(), on: day(0)) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.path) == [])
    }

    /// As after the same folder was chosen again while a copy to it had stalled.
    @Test func anotherCopyDoesNotRemoveTheFileOfOneStillBeingWritten() throws {
        let data = try vault.serialized()

        let name = try folder.write(data, on: day(0), willReplace: { _ = try? folder.write(data, on: day(1)) })

        #expect(try names() == [name, folder.names.name(on: day(1))])
    }

    @Test func aCopyNoLongerWantedRemovesNothing() throws {
        let unfinished = leftover(of: device)
        try put(Data("part".utf8), as: unfinished)

        #expect(throws: BackupFolderError.abandoned) {
            try folder.write(vault.serialized(), on: day(0), isWanted: { false })
        }

        #expect(try names() == [unfinished])
    }
}
