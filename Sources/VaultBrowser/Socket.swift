import Foundation
import LocalTransport

/// The browser socket: the local transport with Chrome's size limit and the extension's error format.
extension LocalSocketServer {
    public static func browser(path: String, handler: @escaping @Sendable (Data) async -> Data) -> LocalSocketServer {
        LocalSocketServer(path: path, maxMessageLength: BrowserConfiguration.maxMessageLength,
                          tooLargeReply: BrowserResponse.failure(.messageTooLarge).encoded()) { message, _ in await handler(message) }
    }
}

extension LocalSocketClient {
    public static func browser(path: String) -> LocalSocketClient {
        LocalSocketClient(path: path, maxMessageLength: BrowserConfiguration.maxMessageLength)
    }
}

/// The native host's loop: frames from Chrome on `input` go to the app unchanged and the app's replies go back on
/// `output`. When the app cannot be reached the reply is `{"error":"app-not-running"}`.
public enum NativeMessagingRelay {
    /// Returns the process exit status: 0 when Chrome closes the pipe, 1 on a protocol violation.
    public static func run(input: Int32 = STDIN_FILENO, output: Int32 = STDOUT_FILENO,
                           socketPath: String = BrowserConfiguration.socketPath()) -> Int32 {
        let limit = BrowserConfiguration.maxMessageLength
        let chrome = FrameChannel(fd: input, maxLength: limit), reply = FrameChannel(fd: output, maxLength: limit)
        let client = LocalSocketClient.browser(path: socketPath)
        while true {
            let message: Data
            do {
                guard let m = try chrome.readFrame() else { return 0 }
                message = m
            } catch FramingError.tooLarge {
                // The rest of the oversized frame is still in the pipe, so the stream cannot continue.
                try? reply.writeFrame(BrowserResponse.failure(.messageTooLarge).encoded())
                return 1
            } catch {
                return 1
            }
            let response: Data
            do {
                // Chrome closes `input` when the extension gives up; the app then stops asking the user.
                response = try client.exchange(message, givingUpWith: input)
            } catch FramingError.tooLarge {
                response = BrowserResponse.failure(.messageTooLarge).encoded()
            } catch LocalSocketError.folderRefused {
                response = BrowserResponse.failure(.folderUnreachable).encoded()
            } catch {
                response = BrowserResponse.failure(.appNotRunning).encoded()
            }
            do { try reply.writeFrame(response) } catch { return 1 }
        }
    }
}
