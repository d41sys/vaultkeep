import Foundation
import Testing
@testable import VaultCore

@Suite struct ZipArchiveTests {
    private static let text = Data(String(repeating: "made up data ", count: 40).utf8)

    private func read(_ archive: Data, limit: Int = 1 << 20) throws(ZipArchive.Problem) -> Data {
        try ZipArchive.file("export.data", in: archive, limit: limit)
    }

    private func entry(deflated: Bool = true, _ change: (inout Zip.Entry) -> Void = { _ in }) -> Zip.Entry {
        var entry = Zip.Entry("export.data", Self.text, deflated: deflated)
        change(&entry)
        return entry
    }

    private func expect(_ problem: ZipArchive.Problem, _ archive: Data, limit: Int = 1 << 20,
                        sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(throws: problem, sourceLocation: sourceLocation) { try read(archive, limit: limit) }
    }

    @Test(arguments: [true, false])
    func storedAndDeflatedFilesAreRead(deflated: Bool) throws {
        let others = [Zip.Entry("a/export.data", Data("no".utf8)), Zip.Entry("../../etc/passwd", Data("no".utf8))]

        #expect(try read(Zip.archive(others + [entry(deflated: deflated)])) == Self.text)
    }

    @Test func zip64RecordsWithinTheLimitsAreRead() throws {
        let archive = Zip.archive([entry { $0.zip64 = true }], zip64End: true)

        #expect(try read(archive) == Self.text)
    }

    @Test func aDataDescriptorLeavesTheLocalSizesEmpty() throws {
        var archive = Zip.archive([entry { $0.flags = 8 }])
        archive.replaceSubrange(14..<26, with: Data(count: 12))

        #expect(try read(archive) == Self.text)
    }

    @Test func encryptedFilesAreRefused() {
        expect(.encrypted, Zip.archive([entry { $0.flags = 1 }]))
        expect(.encrypted, Zip.archive([entry { $0.method = 99 }]))
    }

    @Test func otherArchivesAreNotTakenForThisOne() {
        expect(.missing, Zip.archive([Zip.Entry("other", Self.text)]))
        expect(.damaged, Zip.archive([entry(), entry()]))
        expect(.damaged, Zip.archive([entry { $0.method = 12 }]))
        expect(.damaged, Data())
        expect(.damaged, Data("PK\u{3}\u{4} nothing more".utf8))
    }

    @Test func sizesThatLieAreRefused() {
        let count = Self.text.count
        for deflated in [true, false] {
            expect(.damaged, Zip.archive([entry(deflated: deflated) { $0.size = count - 1 }]))
            expect(.damaged, Zip.archive([entry(deflated: deflated) { $0.size = count + 1 }]))
            expect(.damaged, Zip.archive([entry(deflated: deflated) { $0.crc = 1 }]))
            expect(.damaged, Zip.archive([entry(deflated: deflated) { $0.packedSize = count * 2 }]))
        }
        expect(.damaged, Zip.archive([entry { $0.packedSize = 3 }]))
        // The local header says something else than the directory.
        var archive = Zip.archive([entry()])
        archive[18] ^= 1
        expect(.damaged, archive)
    }

    @Test func filesThatShareTheirBytesAreRefused() {
        var archive = Zip.archive([Zip.Entry("first", Self.text), entry(deflated: false)])
        // The directory says both start at the beginning of the archive.
        let second = archive.range(of: Data("export.data".utf8), options: .backwards)!.lowerBound
        archive.replaceSubrange(second - 4..<second, with: Data(count: 4))

        expect(.damaged, archive)
    }

    /// The limit holds against what the archive says, and while unpacking when it lies about that.
    @Test func unpackingStopsAtTheLimit() {
        let large = Data(count: 8 << 20)
        expect(.tooLarge, Zip.archive([Zip.Entry("export.data", large, deflated: true)]))
        var lying = Zip.Entry("export.data", large, deflated: true)
        lying.size = 1000
        expect(.damaged, Zip.archive([lying]))
    }

    /// Every cut and every flipped bit of a small export: an error or the right data, and no crash or hang.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func damagedArchivesNeverCrash(zip64: Bool) {
        let archive = Zip.archive([Zip.Entry("export.attributes", Data("{}".utf8)), entry { $0.zip64 = zip64 }],
                                  zip64End: zip64)
        for length in 0..<archive.count {
            #expect(throws: ZipArchive.Problem.self) { try read(archive.prefix(length)) }
        }
        for bit in 0..<archive.count * 8 {
            var flipped = archive
            flipped[bit / 8] ^= 1 << (bit % 8)
            if let data = try? read(flipped) { #expect(data == Self.text, "bit \(bit)") }
        }
    }
}
