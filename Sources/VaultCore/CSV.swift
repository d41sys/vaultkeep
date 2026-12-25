import Foundation

/// The records of a CSV file, as browsers and password managers write them: fields separated by commas, quoted where
/// needed with `"` doubled inside, and records ended by LF, CRLF or the CR CR LF LastPass writes. Values are kept byte
/// for byte, so nothing is trimmed.
enum CSV {
    struct Record {
        /// The row a spreadsheet would show it in: the header is 1, and a line break inside quotes starts no new row.
        let number: Int
        let cells: [String]
    }

    /// Records in which every cell is empty hold nothing and are left out. `data` must be UTF-8 without a NUL byte.
    static func records(of data: Data, limit: Int,
                        header: ([String]) throws(ImportError) -> Void) throws(ImportError) -> [Record] {
        // A NUL byte is valid UTF-8, but no export has one: it shows UTF-16 or a file that is not text.
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else { throw .notText }
        var bytes = [UInt8](data)[...]
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        let quote = UInt8(ascii: "\""), comma = UInt8(ascii: ","), cr = UInt8(ascii: "\r"), lf = UInt8(ascii: "\n")
        var records: [Record] = [], number = 0, i = bytes.startIndex
        let end = bytes.endIndex
        var field: [UInt8] = []
        while i < end {
            number += 1
            var cells: [String] = []
            while true {
                field.removeAll(keepingCapacity: true)
                if i < end, bytes[i] == quote {
                    i += 1
                    while true {
                        guard i < end else { throw records.isEmpty ? .unknownColumns : .badQuotes(row: number) }
                        if bytes[i] == quote {
                            i += 1
                            guard i < end, bytes[i] == quote else { break }
                        }
                        field.append(bytes[i])
                        i += 1
                    }
                    // Text after the closing quote: what the value is meant to be cannot be told.
                    guard i == end || bytes[i] == comma || bytes[i] == cr || bytes[i] == lf else {
                        // In the first row it shows that these are not the column names of a comma-separated file.
                        throw records.isEmpty ? .unknownColumns : .badQuotes(row: number)
                    }
                } else {
                    let start = i
                    while i < end, bytes[i] != comma, bytes[i] != cr, bytes[i] != lf { i += 1 }
                    field.append(contentsOf: bytes[start..<i])
                }
                cells.append(String(decoding: field, as: UTF8.self))
                guard i < end, bytes[i] == comma else { break }
                i += 1
            }
            while i < end, bytes[i] == cr { i += 1 }
            if i < end, bytes[i] == lf { i += 1 }
            guard cells.contains(where: { !$0.isEmpty }) else { continue }
            guard records.count < limit else { throw .tooManyRows }
            if records.isEmpty { try header(cells) }
            records.append(Record(number: number, cells: cells))
        }
        return records
    }
}
