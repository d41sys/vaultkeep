import Foundation

/// Chrome native-messaging framing, also used on the app socket: a 4-byte little-endian length, then that
/// many bytes of UTF-8 JSON. Chrome refuses host messages over 1 MiB, so both directions are capped there.
public enum MessageFraming {
    public static let maxMessageLength = 1 << 20

    public static func encode(_ message: Data, maxLength: Int = maxMessageLength) throws(FramingError) -> Data {
        guard message.count <= maxLength else { throw .tooLarge(message.count) }
        var length = UInt32(message.count).littleEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(message)
        return frame
    }

    /// Removes and returns the first complete frame in `buffer`, or nil if more bytes are needed.
    /// Throws as soon as the header announces a message over `maxLength`, before its body arrives.
    public static func decode(_ buffer: inout Data, maxLength: Int = maxMessageLength) throws(FramingError) -> Data? {
        guard buffer.count >= 4 else { return nil }
        let length = Int(headerLength(buffer.prefix(4)))
        guard length <= maxLength else { throw .tooLarge(length) }
        guard buffer.count >= 4 + length else { return nil }
        let message = Data(buffer.dropFirst(4).prefix(length))
        buffer = Data(buffer.dropFirst(4 + length))
        return message
    }

    static func headerLength(_ header: Data) -> UInt32 {
        header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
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
    let fd: Int32
    var maxLength = MessageFraming.maxMessageLength

    /// The next message, or nil on a clean end of stream between frames.
    func readFrame() throws(FramingError) -> Data? {
        guard let header = try read(count: 4, allowEOF: true) else { return nil }
        let length = Int(MessageFraming.headerLength(header))
        guard length <= maxLength else { throw .tooLarge(length) }
        return try read(count: length, allowEOF: false) ?? Data()
    }

    func writeFrame(_ message: Data) throws(FramingError) {
        let frame = try MessageFraming.encode(message, maxLength: maxLength)
        var offset = 0
        while offset < frame.count {
            let n = frame.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, $0.count - offset) }
            if n < 0 {
                if errno == EINTR { continue }
                throw .io(errno)
            }
            if n == 0 {
                throw .io(EPIPE)
            }
            offset += n
        }
    }

    private func read(count: Int, allowEOF: Bool) throws(FramingError) -> Data? {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let n = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + offset, count - offset) }
            if n < 0 {
                if errno == EINTR { continue }
                throw .io(errno)
            }
            if n == 0 {
                if offset == 0 && allowEOF { return nil }
                throw .truncated
            }
            offset += n
        }
        return data
    }
}
