#if os(macOS)
import CryptoKit
import Foundation

/// Asks the range service of Have I Been Pwned how often passwords were seen in breaches. It gets the first 5
/// characters of a password's SHA-1 and answers with the rest of every hash it has under them, so what it learns of a
/// password fits very many others too. One of these is for one check.
final class PwnedPasswords: Sendable {
    /// Why there is no answer. Says nothing about what was asked.
    enum Failure: Error {
        case offline, unreachable, tooManyRequests, serverProblem
        /// Not what the service is known to send, a redirect for one. Nothing of it is used.
        case unexpectedAnswer
    }

    /// Passwords to ask about in one request, as UTF-8, by the part of their hash that is not sent.
    struct Question: Sendable {
        let prefix: String
        fileprivate(set) var passwords: [String: Data]
    }

    static let maxAnswerSize = 1 << 20
    private static let address = URL(string: "https://api.pwnedpasswords.com/range/")!

    private let session: URLSession

    /// `configure` has the last word about the connection, so that a test can cut it off from the network.
    init(configure: (URLSessionConfiguration) -> Void) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        // Without the last one the system adds the user's languages.
        configuration.httpAdditionalHeaders = ["Add-Padding": "true", "User-Agent": "VaultKeep", "Accept-Language": "en"]
        // Without a byte, and for the whole answer.
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 60
        configure(configuration)
        session = URLSession(configuration: configuration, delegate: RefusedRedirects(), delegateQueue: nil)
    }

    /// Ends what is running and lets go of the connection. Call it once the check is over.
    func close() { session.invalidateAndCancel() }

    /// One question for each different prefix. In a cancelled task not all of them.
    static func questions(for passwords: [Data]) -> [Question] {
        var questions: [String: Question] = [:]
        for password in passwords {
            if Task.isCancelled { break }
            let hash = Insecure.SHA1.hash(data: password).map { String(format: "%02X", $0) }.joined()
            let prefix = String(hash.prefix(5))
            questions[prefix, default: Question(prefix: prefix, passwords: [:])].passwords[String(hash.dropFirst(5))] = password
        }
        return Array(questions.values)
    }

    /// How often each password of the question was seen; 0 for never.
    func counts(for question: Question) async throws(Failure) -> [Data: Int] {
        let answer = try await answer(for: question.prefix)
        guard let found = Self.parse(answer, lookingFor: question.passwords) else { throw .unexpectedAnswer }
        return found
    }

    private func answer(for prefix: String) async throws(Failure) -> Data {
        do {
            let (bytes, response) = try await session.bytes(from: Self.address.appending(path: prefix))
            // Also when it is not read to its end.
            defer { bytes.task.cancel() }
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200: break
            case 429: throw Failure.tooManyRequests
            case .some(500...599): throw Failure.serverProblem
            default: throw Failure.unexpectedAnswer
            }
            var data = Data()
            for try await byte in bytes {
                guard data.count < Self.maxAnswerSize else { throw Failure.unexpectedAnswer }
                data.append(byte)
            }
            return data
        } catch let failure as Failure {
            throw failure
        } catch {
            let isOffline = [.notConnectedToInternet, .dataNotAllowed].contains((error as? URLError)?.code)
            throw isOffline ? .offline : .unreachable
        }
    }

    /// Lines of the 35 other characters of a hash, a colon and how often it was seen. Nil if any is something else, or
    /// if there are none: the service has hashes under every prefix. Lines with a count of 0 are only there so that the
    /// size of the answer does not tell which prefix was asked for.
    private static func parse(_ answer: Data, lookingFor passwords: [String: Data]) -> [Data: Int]? {
        var lines = answer.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }
        guard !lines.isEmpty else { return nil }
        var counts = Dictionary(uniqueKeysWithValues: passwords.values.map { ($0, 0) })
        for var line in lines {
            if line.last == UInt8(ascii: "\r") { line.removeLast() }
            let hash = line.prefix(35), rest = line.dropFirst(35), digits = rest.dropFirst()
            guard hash.count == 35, hash.allSatisfy({ (0x30...0x39).contains($0) || (0x41...0x46).contains($0) }),
                  rest.first == UInt8(ascii: ":"), digits.allSatisfy({ (0x30...0x39).contains($0) }),
                  let count = Int(String(decoding: digits, as: UTF8.self))
            else { return nil }
            if count > 0, let password = passwords[String(decoding: hash, as: UTF8.self)] { counts[password] = count }
        }
        return counts
    }
}

/// The service does not redirect. Whoever does is not to see the next request.
private final class RefusedRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}
#endif
