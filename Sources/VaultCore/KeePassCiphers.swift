import CArgon2
import CommonCrypto
import CryptoKit
import Foundation
import zlib

/// What ends long work early: a lock, or Cancel. Not final, so that tests can see how often it is looked at.
public class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var isRaised = false, isDone = false

    public init() {}

    public func cancel() { lock.withLock { isRaised = true } }
    public var isCancelled: Bool { lock.withLock { isRaised } }
    public var isFinished: Bool { lock.withLock { isDone } }
    /// The work is done, and what follows from it can no longer be stopped. Throws if it was cancelled before.
    public func finish() throws {
        try lock.withLock {
            if isRaised, !isDone { throw CancellationError() }
            isDone = true
        }
    }
    func check() throws { if isCancelled { throw CancellationError() } }
}

extension [UInt8] {
    /// Overwrites the bytes before they are given back. Only where nothing else holds the array: else Swift makes a copy,
    /// and overwrites that.
    mutating func wipe() { withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
}

/// Bytes that grow, and are overwritten wherever they have been once nothing uses them, also as `Data`.
final class SecretBytes {
    private var start: UnsafeMutableRawPointer
    private var capacity: Int
    private(set) var count = 0

    init(capacity: Int) {
        self.capacity = max(capacity, 1)
        start = .allocate(byteCount: self.capacity, alignment: 1)
    }

    deinit { release() }

    func append(_ bytes: some ContiguousBytes) {
        bytes.withUnsafeBytes { bytes in
            guard let from = bytes.baseAddress else { return }
            if bytes.count > capacity - count {
                let larger = max(2 * capacity, count + bytes.count), new = UnsafeMutableRawPointer.allocate(byteCount: larger, alignment: 1)
                new.copyMemory(from: start, byteCount: count)
                release()
                (start, capacity) = (new, larger)
            }
            (start + count).copyMemory(from: from, byteCount: bytes.count)
            count += bytes.count
        }
    }

    /// Without a copy. Nothing is appended after it.
    var data: Data { Data(bytesNoCopy: start, count: count, deallocator: .custom { _, _ in withExtendedLifetime(self) {} }) }

    private func release() {
        memset_s(start, count, 0, count)
        start.deallocate()
    }
}

/// A key stream that is applied piece by piece, each piece going on where the last one ended: ChaCha20 as RFC 8439
/// describes it, and Salsa20 as https://cr.yp.to/snuffle/spec.pdf does.
struct StreamCipher {
    enum Algorithm { case chaCha20, salsa20 }

    private let algorithm: Algorithm
    private let initial: [UInt32]
    private var block = [UInt8](repeating: 0, count: 64)
    /// The bytes of the stream that are used up.
    private var position = 0

    /// `key` has 32 bytes, and `nonce` 12 for ChaCha20 and 8 for Salsa20.
    init(_ algorithm: Algorithm, key: [UInt8], nonce: [UInt8]) {
        precondition(key.count == 32 && nonce.count == (algorithm == .chaCha20 ? 12 : 8))
        func words(_ bytes: [UInt8]) -> [UInt32] {
            stride(from: 0, to: bytes.count, by: 4).map { start in
                var word: UInt32 = 0
                for byte in bytes[start..<(start + 4)].reversed() { word = word << 8 | UInt32(byte) }
                return word
            }
        }
        let constants = words(Array("expand 32-byte k".utf8)), key = words(key), nonce = words(nonce)
        self.algorithm = algorithm
        // Appended part by part: older compilers give up on one long sum.
        var start: [UInt32] = []
        switch algorithm {
        case .chaCha20:
            start += constants
            start += key
            start.append(0)
            start += nonce
        case .salsa20:
            start.append(constants[0])
            start += key[0..<4]
            start.append(constants[1])
            start += nonce
            start += [0, 0, constants[2]]
            start += key[4..<8]
            start.append(constants[3])
        }
        initial = start
    }

    /// Encrypts or decrypts, which is the same.
    mutating func apply(to bytes: inout [UInt8]) { apply(to: &bytes, in: 0..<bytes.count) }

    mutating func apply(to bytes: inout [UInt8], in range: Range<Int>) {
        bytes.withUnsafeMutableBufferPointer { bytes in
            var index = range.lowerBound
            while index < range.upperBound {
                if position % 64 == 0 { makeBlock(position / 64) }
                let count = min(64 - position % 64, range.upperBound - index)
                block.withUnsafeBufferPointer { block in
                    for offset in 0..<count { bytes[index + offset] ^= block[position % 64 + offset] }
                }
                index += count
                position += count
            }
        }
    }

    /// Goes on as if `count` bytes had been decrypted.
    mutating func skip(_ count: Int) {
        position += count
        if position % 64 != 0 { makeBlock(position / 64) }
    }

    private mutating func makeBlock(_ number: Int) {
        var start = initial
        // No file is so long that the 32 bits of ChaCha20 do not hold the number.
        start[algorithm == .chaCha20 ? 12 : 8] = UInt32(truncatingIfNeeded: number)
        if algorithm == .salsa20 { start[9] = UInt32(truncatingIfNeeded: number >> 32) }
        var words = start
        words.withUnsafeMutableBufferPointer { x in
            func rotated(_ value: UInt32, _ count: UInt32) -> UInt32 { value << count | value >> (32 - count) }
            func chaCha(_ a: Int, _ b: Int, _ c: Int, _ d: Int) {
                x[a] &+= x[b]; x[d] = rotated(x[d] ^ x[a], 16)
                x[c] &+= x[d]; x[b] = rotated(x[b] ^ x[c], 12)
                x[a] &+= x[b]; x[d] = rotated(x[d] ^ x[a], 8)
                x[c] &+= x[d]; x[b] = rotated(x[b] ^ x[c], 7)
            }
            func salsa(_ a: Int, _ b: Int, _ c: Int, _ d: Int) {
                x[b] ^= rotated(x[a] &+ x[d], 7)
                x[c] ^= rotated(x[b] &+ x[a], 9)
                x[d] ^= rotated(x[c] &+ x[b], 13)
                x[a] ^= rotated(x[d] &+ x[c], 18)
            }
            for _ in 0..<10 {
                switch algorithm {
                case .chaCha20:
                    chaCha(0, 4, 8, 12); chaCha(1, 5, 9, 13); chaCha(2, 6, 10, 14); chaCha(3, 7, 11, 15)
                    chaCha(0, 5, 10, 15); chaCha(1, 6, 11, 12); chaCha(2, 7, 8, 13); chaCha(3, 4, 9, 14)
                case .salsa20:
                    salsa(0, 4, 8, 12); salsa(5, 9, 13, 1); salsa(10, 14, 2, 6); salsa(15, 3, 7, 11)
                    salsa(0, 1, 2, 3); salsa(5, 6, 7, 4); salsa(10, 11, 8, 9); salsa(15, 12, 13, 14)
                }
            }
        }
        for index in 0..<16 {
            let word = words[index] &+ start[index]
            for byte in 0..<4 { block[4 * index + byte] = UInt8(truncatingIfNeeded: word >> (8 * UInt32(byte))) }
        }
    }
}

enum AES256CBC {
    /// What comes out still has its padding. Nil if the length is not that of encrypted data.
    static func decrypt(_ data: some ContiguousBytes, count: Int, key: [UInt8], iv: [UInt8]) -> [UInt8]? {
        guard count > 0, count % kCCBlockSizeAES128 == 0, key.count == kCCKeySizeAES256, iv.count == kCCBlockSizeAES128 else {
            return nil
        }
        var plain = [UInt8](repeating: 0, count: count), written = 0
        let status = data.withUnsafeBytes { data in
            CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0, key, key.count, iv, data.baseAddress, count,
                    &plain, count, &written)
        }
        return status == kCCSuccess && written == count ? plain : nil
    }

    /// False if there is no right padding, which CommonCrypto would not tell.
    static func removePadding(_ plain: inout [UInt8]) -> Bool {
        guard let length = plain.last.map(Int.init), (1...16).contains(length), plain.count >= length,
              plain.suffix(length).allSatisfy({ $0 == UInt8(length) })
        else { return false }
        plain.removeLast(length)
        return true
    }
}

/// How a KeePass file makes its key from the password: what its header asks for, with limits.
enum KeePassKDF: Equatable, Sendable {
    case aes(seed: [UInt8], rounds: UInt64)
    case argon2(isArgon2id: Bool, version: UInt32, salt: [UInt8], memoryKiB: UInt64, passes: UInt64, lanes: UInt32)

    /// Some 15 seconds on a Mac with Apple silicon. KeePassXC sets what takes a second, some 100 million.
    static let maxRounds: UInt64 = 2_000_000_000
    /// The most the format has room for. More would not leave other programs enough on most Macs.
    static let maxMemoryKiB: UInt64 = 2 * 1024 * 1024
    /// Memory times passes, which is what takes the time: 64 GiB, about a minute.
    static let maxWorkKiB: UInt64 = 64 * 1024 * 1024
    /// A pass costs something even with next to no memory.
    static let maxPasses: UInt64 = 100_000
    /// More than any Mac has processors, and than KeePass programs offer.
    static let maxLanes: UInt32 = 256
    static let maxSaltBytes = 1024

    var isWithinLimits: Bool {
        switch self {
        case .aes(_, let rounds): rounds <= Self.maxRounds
        case .argon2(_, _, _, let memory, let passes, let lanes):
            memory <= Self.maxMemoryKiB && passes <= Self.maxPasses && memory * passes <= Self.maxWorkKiB
                && lanes <= Self.maxLanes
        }
    }

    /// The transformed key, 32 bytes. `isWithinLimits` holds.
    func derive(from key: [UInt8], _ cancellation: CancellationFlag) throws -> [UInt8] {
        switch self {
        case .aes(let seed, let rounds):
            return try Self.aes(key, seed: seed, rounds: rounds, cancellation)
        case .argon2(let isArgon2id, let version, let salt, let memory, let passes, let lanes):
            var password = key, salt = salt, out = [UInt8](repeating: 0, count: 32)
            defer { password.wipe() }
            let passwordCount = UInt32(password.count), saltCount = UInt32(salt.count), outCount = UInt32(out.count)
            let code = password.withUnsafeMutableBufferPointer { password in
                salt.withUnsafeMutableBufferPointer { salt in
                    out.withUnsafeMutableBufferPointer { out in
                        var context = argon2_context(
                            out: out.baseAddress, outlen: outCount, pwd: password.baseAddress, pwdlen: passwordCount,
                            salt: salt.baseAddress, saltlen: saltCount, secret: nil, secretlen: 0, ad: nil, adlen: 0,
                            t_cost: UInt32(passes), m_cost: UInt32(memory), lanes: lanes, threads: lanes,
                            version: version, allocate_cbk: nil, free_cbk: nil, flags: UInt32(0))
                        return argon2_ctx_cancellable(&context, isArgon2id ? Argon2_id : Argon2_d, { flag in
                            Unmanaged<CancellationFlag>.fromOpaque(flag!).takeUnretainedValue().isCancelled
                        }, Unmanaged.passUnretained(cancellation).toOpaque())
                    }
                }
            }
            if code == ARGON2_CANCELLED { throw CancellationError() }
            // Its settings were checked, so what is left is that this Mac does not have the memory.
            guard code == ARGON2_OK.rawValue else { throw KeePassFileError.tooCostly }
            return out
        }
    }

    /// Each half of the key is encrypted `rounds` times. Encrypting zeros in CBC mode does just that, as each block is
    /// mixed with the one before it, and is many times faster than a call for each round.
    private static func aes(_ key: [UInt8], seed: [UInt8], rounds: UInt64, _ cancellation: CancellationFlag) throws -> [UInt8] {
        let lock = NSLock()
        nonisolated(unsafe) var results: [[UInt8]?] = [nil, nil]
        defer { for index in results.indices { results[index]?.wipe() } }
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            var half = Array(key[16 * index..<16 * index + 16])
            defer { half.wipe() }
            let result = repeated(half, seed: seed, rounds: rounds, cancellation)
            lock.withLock { results[index] = result }
        }
        try cancellation.check()
        var hash = SHA256()
        for result in results {
            guard let result else { throw KeePassFileError.damaged }
            hash.update(data: result)
        }
        return Array(hash.finalize())
    }

    private static func repeated(_ block: [UInt8], seed: [UInt8], rounds: UInt64, _ cancellation: CancellationFlag) -> [UInt8]? {
        var cryptor: CCCryptorRef?
        guard CCCryptorCreate(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), 0, seed, seed.count, block,
                              &cryptor) == kCCSuccess, let cryptor
        else { return nil }
        defer { CCCryptorRelease(cryptor) }
        let step = 1 << 20
        let zeros = [UInt8](repeating: 0, count: step)
        var out = zeros, last = block, left = rounds
        defer { out.wipe() }
        while left > 0 {
            if cancellation.isCancelled { return nil }
            let count = Int(min(left, UInt64(step / 16))) * 16
            var written = 0
            guard CCCryptorUpdate(cryptor, zeros, count, &out, step, &written) == kCCSuccess, written == count else { return nil }
            last.replaceSubrange(0..<16, with: out[count - 16..<count])
            left -= UInt64(count / 16)
        }
        return last
    }
}

enum GZip {
    /// Unpacks a GZip file, and stops as soon as there is more than `limit`.
    static func unpack(_ packed: [UInt8], limit: Int, _ cancellation: CancellationFlag) throws -> Data {
        var stream = z_stream()
        // 16 for the header and checksum of GZip, 15 for its largest window.
        guard inflateInit2_(&stream, 16 + 15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw KeePassFileError.damaged
        }
        defer { inflateEnd(&stream) }
        let data = SecretBytes(capacity: min(4 * packed.count, limit))
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        defer { buffer.wipe() }
        try packed.withUnsafeBufferPointer { packed in
            guard let count = UInt32(exactly: packed.count) else { throw KeePassFileError.tooLarge }
            // zlib only reads from it.
            stream.next_in = UnsafeMutablePointer(mutating: packed.baseAddress)
            stream.avail_in = count
            while true {
                try cancellation.check()
                let (status, produced) = buffer.withUnsafeMutableBufferPointer { buffer in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = UInt32(buffer.count)
                    let status = inflate(&stream, Z_NO_FLUSH)
                    return (status, buffer.count - Int(stream.avail_out))
                }
                guard produced <= limit - data.count else { throw KeePassFileError.tooLarge }
                data.append(buffer[0..<produced])
                if status == Z_STREAM_END { return }
                // Without output there is no more input either: the data is cut short.
                guard status == Z_OK, produced > 0 else { throw KeePassFileError.damaged }
            }
        }
        return data.data
    }
}
