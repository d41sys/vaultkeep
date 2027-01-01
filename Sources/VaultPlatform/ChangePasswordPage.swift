#if os(macOS)
import Foundation
import VaultCore

/// Finds the page on which a website lets a person change the password. Websites can have it at one agreed address, which
/// most often leads on to the real page: https://w3c.github.io/webappsec-change-password-url/
public struct ChangePasswordPage: Sendable {
    private static let path = "/.well-known/change-password"
    /// An address no website has, from the same document. One that says "found" here says so to everything.
    private static let inventedPath = "/.well-known/resource-that-should-not-exist-whose-status-code-should-not-be-200"

    private let configure: @Sendable (URLSessionConfiguration) -> Void

    public init() { self.init { _ in } }

    /// `configure` has the last word about the connection, so that a test can cut it off from the network.
    init(configure: @escaping @Sendable (URLSessionConfiguration) -> Void) { self.configure = configure }

    /// Asks the site of `website`, and no other, whether it has the page. Nil if it has none, does not say so reliably or
    /// does not answer in time. Without a saved `https` address nothing is sent.
    public func address(for website: URL) async -> URL? {
        guard website.scheme?.lowercased() == "https", let host = website.host(percentEncoded: false), !host.isEmpty
        else { return nil }
        // Not the rest of the saved address: it can hold a name, a password or a token.
        func address(_ path: String) -> URL? {
            var parts = URLComponents()
            (parts.scheme, parts.host, parts.port, parts.path) = ("https", host, website.port, path)
            return parts.url
        }
        guard let page = address(Self.path), let invented = address(Self.inventedPath) else { return nil }

        let configuration = URLSessionConfiguration.withoutTraces()
        // A person waits for it.
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 5
        configure(configuration)
        let session = URLSession(configuration: configuration, delegate: SameAddressRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        async let isFound = Self.isFound(page, in: session)
        async let isInventedFound = Self.isFound(invented, in: session)
        return await (isFound, isInventedFound) == (true, false) ? page : nil
    }

    /// Nil without an answer.
    private static func isFound(_ url: URL, in session: URLSession) async -> Bool? {
        guard let (bytes, response) = try? await session.bytes(from: url) else { return nil }
        // Only its first line matters.
        bytes.task.cancel()
        // A redirect is how most websites answer, and where it leads is for the browser to see.
        return (response as? HTTPURLResponse).map { (200...399).contains($0.statusCode) }
    }
}

/// Follows a website that only sends "example.com" to "www.example.com" or back, as that says nothing of the page.
private final class SameAddressRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let old = response.url, let new = request.url, old.path() == new.path(),
              let from = URLMatcher.site(old.absoluteString), URLMatcher.site(new.absoluteString) == from else { return nil }
        return request
    }
}

extension URLSessionConfiguration {
    /// Keeps nothing and tells as little as it can of the person.
    static func withoutTraces() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        // Without the last one the system adds the user's languages.
        configuration.httpAdditionalHeaders = ["User-Agent": "VaultKeep", "Accept-Language": "en"]
        return configuration
    }
}
#endif
