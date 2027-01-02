import Compression
import Foundation
import zlib

/// Takes files out of a ZIP archive, one at a time and in memory. Names inside the archive are only compared, never used as paths.
/// Everything the archive says about itself is checked before it is relied on.
enum ZipArchive {
    enum Problem: Error {
        case damaged
        case encrypted
        /// The file unpacks to more than the limit, or the archive lists more files than any export has.
        case tooLarge
        /// The archive has no file of that name.
        case missing
    }

    private static let entryLimit = 200_000
    private static let zip64Marker = 0xFFFF_FFFF

    /// The contents of the file called `name`. Unpacking never produces more than `limit` bytes.
    static func file(_ name: String, in archive: Data, limit: Int) throws(Problem) -> Data {
        try open(archive) { bytes throws(Problem) in try read(Array(name.utf8), bytes, limit: limit) }
    }

    /// The names of all files, as they stand there. More than `limit` bytes of them are refused.
    static func names(in archive: Data, limit: Int) throws(Problem) -> [String] {
        try open(archive) { bytes throws(Problem) in
            var names: [String] = [], size = 0
            _ = try forEachEntry(bytes) { name, _ throws(Problem) in
                size += name.count
                guard size <= limit else { throw .tooLarge }
                names.append(String(decoding: name, as: UTF8.self))
            }
            return names
        }
    }

    private static func open<Result>(_ archive: Data, _ body: (Bytes) throws(Problem) -> Result) throws(Problem) -> Result {
        do {
            return try archive.withUnsafeBytes { try body(Bytes(all: $0)) }
        } catch let problem as Problem {
            throw problem
        } catch {
            throw .damaged
        }
    }

    /// Whether the archive has a file called `name`, whatever its state.
    static func hasFile(_ name: String, in archive: Data) -> Bool {
        do {
            _ = try file(name, in: archive, limit: 0)
            return true
        } catch {
            if case .missing = error { return false }
            return true
        }
    }

    /// Little-endian numbers from anywhere in the archive; an offset outside it is damage.
    private struct Bytes {
        let all: UnsafeRawBufferPointer

        var count: Int { all.count }

        subscript(_ start: Int, _ length: Int) -> UnsafeRawBufferPointer {
            get throws(Problem) {
                guard start >= 0, length >= 0, start <= all.count, length <= all.count - start else { throw .damaged }
                return UnsafeRawBufferPointer(rebasing: all[start..<start + length])
            }
        }

        private func number(_ start: Int, _ length: Int) throws(Problem) -> UInt64 {
            try self[start, length].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }

        func u16(_ start: Int) throws(Problem) -> Int { Int(try number(start, 2)) }
        func u32(_ start: Int) throws(Problem) -> Int { Int(try number(start, 4)) }

        func u64(_ start: Int) throws(Problem) -> Int {
            guard let value = Int(exactly: try number(start, 8)) else { throw .damaged }
            return value
        }
    }

    private struct Entry {
        var flags, method, crc, packed, size, offset: Int
    }

    /// Where the central directory is, and how many files it lists.
    private static func directory(_ bytes: Bytes) throws(Problem) -> (start: Int, end: Int, entries: Int) {
        // The end record is last, before a comment of up to 65,535 bytes.
        var end = bytes.count - 22
        let first = max(0, end - 0xFFFF)
        while true {
            guard end >= first else { throw .damaged }
            if try bytes.u32(end) == 0x0605_4b50, end + 22 + (try bytes.u16(end + 20)) == bytes.count { break }
            end -= 1
        }
        var entries = try bytes.u16(end + 10)
        var size = try bytes.u32(end + 12)
        var start = try bytes.u32(end + 16)
        var directoryEnd = end
        if entries == 0xFFFF || size == zip64Marker || start == zip64Marker {
            guard try bytes.u32(end - 20) == 0x0706_4b50 else { throw .damaged }
            let record = try bytes.u64(end - 12)
            guard try bytes.u32(record) == 0x0606_4b50, try bytes.u64(record + 4) == end - 20 - record - 12 else {
                throw .damaged
            }
            entries = try bytes.u64(record + 32)
            size = try bytes.u64(record + 40)
            start = try bytes.u64(record + 48)
            directoryEnd = record
        }
        guard start <= directoryEnd, size == directoryEnd - start, entries <= size / 46 else { throw .damaged }
        guard entries <= entryLimit else { throw .tooLarge }
        return (start, directoryEnd, entries)
    }

    /// Goes through the central directory, and returns where it starts.
    private static func forEachEntry(_ bytes: Bytes, _ body: (UnsafeRawBufferPointer, Entry) throws(Problem) -> Void)
        throws(Problem) -> Int {
        let directory = try directory(bytes)
        var position = directory.start
        for _ in 0..<directory.entries {
            guard try bytes.u32(position) == 0x0201_4b50 else { throw .damaged }
            let nameLength = try bytes.u16(position + 28), extraLength = try bytes.u16(position + 30)
            var entry = Entry(flags: try bytes.u16(position + 8), method: try bytes.u16(position + 10),
                              crc: try bytes.u32(position + 16), packed: try bytes.u32(position + 20),
                              size: try bytes.u32(position + 24), offset: try bytes.u32(position + 42))
            try widen(&entry, bytes, extra: position + 46 + nameLength, length: extraLength)
            // No file can be larger than the archive or start after the directory.
            guard entry.offset < directory.start, entry.packed <= directory.start - entry.offset,
                  30 + nameLength <= directory.start - entry.offset - entry.packed
            else { throw .damaged }
            try body(try bytes[position + 46, nameLength], entry)
            position += 46 + nameLength + extraLength + (try bytes.u16(position + 32))
        }
        guard position == directory.end else { throw .damaged }
        return directory.start
    }

    private static func read(_ name: [UInt8], _ bytes: Bytes, limit: Int) throws(Problem) -> Data {
        var wanted: Entry?
        // What each file takes up at least, so that no two can share their bytes.
        var spans: [(start: Int, end: Int)] = []
        let directoryStart = try forEachEntry(bytes) { entryName, entry throws(Problem) in
            spans.append((entry.offset, entry.offset + 30 + entryName.count + entry.packed))
            if entryName.elementsEqual(name) {
                guard wanted == nil else { throw .damaged }
                wanted = entry
            }
        }
        spans.sort { $0.start < $1.start }
        guard zip(spans, spans.dropFirst()).allSatisfy({ $0.end <= $1.start }) else { throw .damaged }
        guard let entry = wanted else { throw .missing }

        // Bit 0 and 6 are the two ways of encryption, and 99 is AES.
        guard entry.flags & 0x41 == 0, entry.method != 99 else { throw .encrypted }
        guard entry.method == 0 || entry.method == 8 else { throw .damaged }
        guard entry.size <= limit else { throw .tooLarge }
        guard entry.method == 8 || entry.packed == entry.size else { throw .damaged }

        let start = try dataStart(entry, name: name, bytes)
        let next = spans.first { $0.start > entry.offset }?.start ?? directoryStart
        guard start <= next, entry.packed <= next - start else { throw .damaged }
        let packed = try bytes[start, entry.packed]
        let data = entry.method == 0 ? Data(packed) : try inflate(packed, size: entry.size)
        guard checksum(data) == entry.crc else { throw .damaged }
        return data
    }

    /// Takes the values that do not fit 32 bits from the ZIP64 extra field.
    private static func widen(_ entry: inout Entry, _ bytes: Bytes, extra: Int, length: Int) throws(Problem) {
        guard entry.size == zip64Marker || entry.packed == zip64Marker || entry.offset == zip64Marker else { return }
        var position = extra
        while position + 4 <= extra + length {
            let id = try bytes.u16(position), size = try bytes.u16(position + 2)
            if id == 1 {
                var value = position + 4
                func take(_ field: inout Int) throws(Problem) {
                    guard field == zip64Marker else { return }
                    guard value + 8 <= position + 4 + size else { throw .damaged }
                    field = try bytes.u64(value)
                    value += 8
                }
                try take(&entry.size)
                try take(&entry.packed)
                try take(&entry.offset)
                return
            }
            position += 4 + size
        }
        throw .damaged
    }

    /// Where the packed bytes of `entry` start, if its own header agrees with the directory.
    private static func dataStart(_ entry: Entry, name: [UInt8], _ bytes: Bytes) throws(Problem) -> Int {
        let header = entry.offset
        let flags = try bytes.u16(header + 6)
        let nameLength = try bytes.u16(header + 26), extraLength = try bytes.u16(header + 28)
        guard try bytes.u32(header) == 0x0403_4b50, try bytes.u16(header + 8) == entry.method,
              try bytes[header + 30, nameLength].elementsEqual(name)
        else { throw .damaged }
        guard flags & 0x41 == 0 else { throw .encrypted }
        // With bit 3 the sizes follow the data, and the header holds zeros.
        if flags & 8 == 0 {
            var local = Entry(flags: flags, method: entry.method, crc: try bytes.u32(header + 14),
                              packed: try bytes.u32(header + 18), size: try bytes.u32(header + 22), offset: 0)
            try widen(&local, bytes, extra: header + 30 + nameLength, length: extraLength)
            guard local.crc == entry.crc, local.packed == entry.packed, local.size == entry.size else { throw .damaged }
        }
        return header + 30 + nameLength + extraLength
    }

    /// Unpacks raw deflate data, and stops as soon as there is more than `size`.
    private static func inflate(_ packed: UnsafeRawBufferPointer, size: Int) throws(Problem) -> Data {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard let source = packed.bindMemory(to: UInt8.self).baseAddress,
              compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
        else { throw .damaged }
        defer { compression_stream_destroy(stream) }
        let capacity = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        stream.pointee.src_ptr = source
        stream.pointee.src_size = packed.count
        var data = Data()
        while true {
            stream.pointee.dst_ptr = buffer
            stream.pointee.dst_size = capacity
            let left = stream.pointee.src_size
            let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
            let produced = capacity - stream.pointee.dst_size
            guard produced <= size - data.count else { throw .damaged }
            data.append(buffer, count: produced)
            if status == COMPRESSION_STATUS_END { break }
            // A step that neither reads nor writes would be repeated for ever.
            guard status == COMPRESSION_STATUS_OK, produced > 0 || stream.pointee.src_size < left else { throw .damaged }
        }
        guard data.count == size else { throw .damaged }
        return data
    }

    static func checksum(_ data: Data) -> Int {
        data.withUnsafeBytes { Int(crc32_z(0, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)) }
    }
}
