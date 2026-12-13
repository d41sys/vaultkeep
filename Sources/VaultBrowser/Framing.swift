#if canImport(Darwin)
import Darwin
#endif
import Foundation

/// Chrome native-messaging framing, also used on the app socket: a 4-byte little-endian length, then that
/// many bytes of UTF-8 JSON. Chrome refuses host messages over 1 MiB, so both directions are capped there.
public enum MessageFraming {
    public static let maxMessageLength = 1 << 20

    public static func encode(_ message: Data, maxLength: Int = maxMessageLength) throws(FramingError) -> Data {
        guard let limit = wireLengthLimit(for: maxLength),
              let wireLength = UInt32(exactly: message.count),
              wireLength <= limit else {
            throw .tooLarge(message.count)
        }
        var length = wireLength.littleEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(message)
        return frame
    }

    /// Removes and returns the first complete frame in `buffer`, or nil if more bytes are needed.
    /// Throws as soon as the header announces a message over `maxLength`, before its body arrives.
    public static func decode(_ buffer: inout Data, maxLength: Int = maxMessageLength) throws(FramingError) -> Data? {
        guard buffer.count >= 4 else { return nil }
        let rawLength = headerLength(buffer.prefix(4))
        let length = try validatedPayloadLength(rawLength, maxLength: maxLength)
        guard buffer.count - 4 >= length else { return nil }
        let message = Data(buffer.dropFirst(4).prefix(length))
        buffer = Data(buffer.dropFirst(4 + length))
        return message
    }

    static func headerLength(_ header: Data) -> UInt32 {
        header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
    }

    /// Returns the maximum payload length representable on the 32-bit wire header for `maxLength`,
    /// or `nil` when `maxLength < 0` (meaning no payload length, not even 0, is permitted).
    static func wireLengthLimit(for maxLength: Int) -> UInt32? {
        guard maxLength >= 0 else { return nil }
        return maxLength > Int(UInt32.max) ? UInt32.max : UInt32(maxLength)
    }

    static func validatedPayloadLength(_ rawLength: UInt32, maxLength: Int) throws(FramingError) -> Int {
        guard let limit = wireLengthLimit(for: maxLength), rawLength <= limit else {
            throw .tooLarge(Int(clamping: rawLength))
        }
        return Int(rawLength)
    }
}

public enum FramingError: Error, Equatable, Sendable {
    /// Announced or actual message length over the limit.
    case tooLarge(Int)
    /// The stream ended inside a frame.
    case truncated
    /// A read or write failed with this errno.
    case io(Int32)
}

/// Blocking frame I/O on a file descriptor (stdin/stdout or a stream socket). Does not own the descriptor.
struct FrameChannel: Sendable {
    struct IOErrno: Error, Equatable, Sendable {
        let code: Int32
        init(_ code: Int32) { self.code = code }
    }

    typealias ReadFn = @Sendable (Int32, UnsafeMutableRawPointer, Int) -> Result<Int, IOErrno>
    typealias WriteFn = @Sendable (Int32, UnsafeRawPointer, Int) -> Result<Int, IOErrno>

    static let readChunkSize = 64 * 1024

    let fd: Int32
    var maxLength: Int
    private let readFn: ReadFn
    private let writeFn: WriteFn

    init(
        fd: Int32,
        maxLength: Int = MessageFraming.maxMessageLength,
        read: @escaping ReadFn = Self.posixRead,
        write: @escaping WriteFn = Self.posixWrite
    ) {
        self.fd = fd
        self.maxLength = maxLength
        self.readFn = read
        self.writeFn = write
    }

    /// The next message, or nil on a clean end of stream between frames.
    func readFrame() throws(FramingError) -> Data? {
        guard let header = try read(count: 4, allowEOF: true) else { return nil }
        let rawLength = MessageFraming.headerLength(header)
        let length = try MessageFraming.validatedPayloadLength(rawLength, maxLength: maxLength)
        return try read(count: length, allowEOF: false) ?? Data()
    }

    func writeFrame(_ message: Data) throws(FramingError) {
        let frame = try MessageFraming.encode(message, maxLength: maxLength)
        let result: Result<Void, FramingError> = frame.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return .success(()) }
            var offset = 0
            while offset < rawBuffer.count {
                let remaining = rawBuffer.count - offset
                switch writeFn(fd, baseAddress.advanced(by: offset), remaining) {
                case .success(let written):
                    guard written > 0 else { return .failure(.io(EPIPE)) }
                    guard written <= remaining else { return .failure(.io(EIO)) }
                    offset += written
                case .failure(let error):
                    if error.code == EINTR { continue }
                    return .failure(.io(error.code))
                }
            }
            return .success(())
        }
        try result.get()
    }

    private func read(count: Int, allowEOF: Bool) throws(FramingError) -> Data? {
        guard count > 0 else { return Data() }
        let chunkCapacity = min(count, Self.readChunkSize)
        var chunk = [UInt8](repeating: 0, count: chunkCapacity)
        var data = Data()
        var remaining = count

        while remaining > 0 {
            let toRead = min(remaining, chunkCapacity)
            let step: Result<Int, IOErrno> = chunk.withUnsafeMutableBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return .failure(IOErrno(EIO)) }
                return readFn(fd, baseAddress, toRead)
            }
            switch step {
            case .success(let received):
                if received == 0 {
                    if data.isEmpty && allowEOF { return nil }
                    throw .truncated
                }
                guard received > 0, received <= toRead else { throw .io(EIO) }
                data.append(contentsOf: chunk[..<received])
                remaining -= received
            case .failure(let error):
                if error.code == EINTR { continue }
                throw .io(error.code)
            }
        }
        return data
    }

    private static func posixRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Result<Int, IOErrno> {
        let received = Darwin.read(fd, buffer, count)
        return received < 0 ? .failure(IOErrno(errno)) : .success(received)
    }

    private static func posixWrite(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Result<Int, IOErrno> {
        let written = Darwin.write(fd, buffer, count)
        return written < 0 ? .failure(IOErrno(errno)) : .success(written)
    }
}
