/// Puts a note in place of every secret in a stream of bytes, wherever the stream is cut. What could be the start of a
/// secret waits for what follows; everything else is passed on at once.
struct SecretFilter {
    static let note = "<hidden by VaultKeep>"
    /// A shorter value would be found in the middle of words.
    static let shortest = 4

    private let secrets: [[UInt8]]
    /// By byte: whether a secret starts with it.
    private let starts: [Bool]
    /// Shorter than the longest secret.
    private var held: [UInt8] = []
    /// How many of the first bytes of `held` belong to a secret that is hidden already.
    private var hidden = 0

    /// Values under `shortest` characters are not looked for.
    init(_ values: [String]) {
        secrets = Set(values.filter { $0.count >= Self.shortest }).map { Array($0.utf8) }
        var starts = [Bool](repeating: false, count: 256)
        for secret in secrets { starts[Int(secret[0])] = true }
        self.starts = starts
    }

    /// What can be shown once `bytes` have come.
    mutating func pass(_ bytes: some Collection<UInt8>) -> [UInt8] { pass(held + bytes, isLast: false) }

    /// What was waiting, at the end of the stream.
    mutating func finish() -> [UInt8] { pass(held, isLast: true) }

    private mutating func pass(_ data: [UInt8], isLast: Bool) -> [UInt8] {
        var shown: [UInt8] = []
        shown.reserveCapacity(data.count)
        // Up to here everything was dealt with. Secrets can overlap, so the search goes on inside a hidden one.
        var end = hidden, position = 0
        data.withUnsafeBufferPointer { data in
            search: while position < data.count {
                if starts[Int(data[position])] {
                    var found = 0
                    for secret in secrets {
                        let common = min(secret.count, data.count - position)
                        guard (0..<common).allSatisfy({ data[position + $0] == secret[$0] }) else { continue }
                        if common == secret.count { found = max(found, common) } else if !isLast { break search }
                    }
                    if position + found > end, found > 0 {
                        if position >= end {
                            shown += data[end..<position]
                            shown += Self.note.utf8
                        }
                        end = position + found
                    }
                }
                position += 1
            }
            if position > end { shown += data[end..<position] }
        }
        held = Array(data[position...])
        hidden = max(0, end - position)
        return shown
    }
}
