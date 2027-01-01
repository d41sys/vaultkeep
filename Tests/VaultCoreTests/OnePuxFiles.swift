import Compression
import Foundation
@testable import VaultCore

/// Writes `.1pux` files for tests. All data is made up, and written by hand from
/// https://support.1password.com/1pux-format/.
enum OnePuxFile {
    /// `export.data` of one account, with one vault for each list of items.
    static func data(_ vaults: [(name: String, items: [String])]) -> Data {
        let vaults = vaults.map {
            #"{"attrs":{"name":"\#($0.name)"},"items":[\#($0.items.joined(separator: ","))]}"#
        }
        return Data(#"{"accounts":[{"attrs":{"name":"Test"},"vaults":[\#(vaults.joined(separator: ","))]}]}"#.utf8)
    }

    static func archive(items: [String]) -> Data { archive(data([("Personal", items)])) }

    static func archive(_ exportData: Data, deflated: Bool = true) -> Data {
        Zip.archive([.init("export.attributes", Data(#"{"version":3}"#.utf8)),
                     .init("export.data", exportData, deflated: deflated),
                     .init("files/abc___note.txt", Data("made up".utf8))])
    }

    /// One item. `overview` and `details` are JSON without the braces.
    static func item(category: String = "001", title: String = "Example", url: String = "https://example.com",
                     favorite: Int = 0, state: String = "active", overview: String = "", details: String = "",
                     extra: String = "") -> String {
        """
        {"uuid":"made-up","favIndex":\(favorite),"createdAt":1614298956,"updatedAt":1635346445,"state":"\(state)",
        "categoryUuid":"\(category)",\(extra.isEmpty ? "" : extra + ",")
        "overview":{"title":"\(title)","url":"\(url)"\(overview.isEmpty ? "" : "," + overview)},
        "details":{\(details)}}
        """
    }

    static func login(username: String, password: String) -> String {
        """
        "loginFields":[
        {"value":"\(username)","id":"","name":"username","fieldType":"T","designation":"username"},
        {"value":"\(password)","id":"","name":"password","fieldType":"P","designation":"password"}]
        """
    }

    /// One section. `value` is the JSON of the value, such as `{"concealed":"1234"}`.
    static func section(_ title: String, _ fields: [(title: String, value: String)]) -> String {
        let fields = fields.map { #"{"title":"\#($0.title)","id":"x","value":\#($0.value)}"# }
        return #"{"title":"\#(title)","name":"s","fields":[\#(fields.joined(separator: ","))]}"#
    }
}

/// A ZIP writer for tests, which can also lie.
enum Zip {
    struct Entry {
        var name: String
        var data: Data
        var deflated: Bool
        var flags = 0
        /// What the headers say instead of the truth.
        var method: Int?, crc: Int?, packedSize: Int?, size: Int?
        /// Sizes and offset only in a ZIP64 field.
        var zip64 = false

        init(_ name: String, _ data: Data, deflated: Bool = false) {
            (self.name, self.data, self.deflated) = (name, data, deflated)
        }
    }

    static func deflate(_ data: Data) -> Data {
        var packed = Data(count: data.count + data.count / 8 + 1024)
        let count = packed.withUnsafeMutableBytes { target in
            data.withUnsafeBytes { source in
                compression_encode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, target.count,
                                          source.bindMemory(to: UInt8.self).baseAddress!, source.count, nil,
                                          COMPRESSION_ZLIB)
            }
        }
        return packed.prefix(count)
    }

    static func archive(_ entries: [Entry], zip64End: Bool = false) -> Data {
        var archive = Data(), directory = Data()
        func put(_ value: Int, _ bytes: Int, into data: inout Data) {
            for byte in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (8 * byte))) }
        }
        for entry in entries {
            let packed = entry.deflated ? deflate(entry.data) : entry.data
            let method = entry.method ?? (entry.deflated ? 8 : 0)
            let crc = entry.crc ?? ZipArchive.checksum(entry.data)
            let packedSize = entry.packedSize ?? packed.count, size = entry.size ?? entry.data.count
            let offset = archive.count, name = Data(entry.name.utf8)
            func extra(_ values: [Int]) -> Data {
                var extra = Data()
                guard entry.zip64 else { return extra }
                put(1, 2, into: &extra)
                put(values.count * 8, 2, into: &extra)
                for value in values { put(value, 8, into: &extra) }
                return extra
            }
            let max = 0xFFFF_FFFF
            let localExtra = extra([size, packedSize]), centralExtra = extra([size, packedSize, offset])

            put(0x0403_4b50, 4, into: &archive)
            for (value, bytes) in [(45, 2), (entry.flags, 2), (method, 2), (0, 4), (crc, 4),
                                   (entry.zip64 ? max : packedSize, 4), (entry.zip64 ? max : size, 4),
                                   (name.count, 2), (localExtra.count, 2)] {
                put(value, bytes, into: &archive)
            }
            archive += name + localExtra + packed

            put(0x0201_4b50, 4, into: &directory)
            for (value, bytes) in [(45, 2), (45, 2), (entry.flags, 2), (method, 2), (0, 4), (crc, 4),
                                   (entry.zip64 ? max : packedSize, 4), (entry.zip64 ? max : size, 4),
                                   (name.count, 2), (centralExtra.count, 2), (0, 2), (0, 2), (0, 2), (0, 4),
                                   (entry.zip64 ? max : offset, 4)] {
                put(value, bytes, into: &directory)
            }
            directory += name + centralExtra
        }
        let start = archive.count
        archive += directory
        if zip64End {
            let record = archive.count
            put(0x0606_4b50, 4, into: &archive)
            for (value, bytes) in [(44, 8), (45, 2), (45, 2), (0, 4), (0, 4), (entries.count, 8), (entries.count, 8),
                                   (directory.count, 8), (start, 8)] {
                put(value, bytes, into: &archive)
            }
            put(0x0706_4b50, 4, into: &archive)
            for (value, bytes) in [(0, 4), (record, 8), (1, 4)] { put(value, bytes, into: &archive) }
        }
        put(0x0605_4b50, 4, into: &archive)
        let count = zip64End ? 0xFFFF : entries.count
        for (value, bytes) in [(0, 2), (0, 2), (count, 2), (count, 2), (zip64End ? 0xFFFF_FFFF : directory.count, 4),
                               (zip64End ? 0xFFFF_FFFF : start, 4), (0, 2)] {
            put(value, bytes, into: &archive)
        }
        return archive
    }
}
