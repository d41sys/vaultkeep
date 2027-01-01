#if os(macOS)
import Foundation
import Synchronization
import Testing
@testable import VaultPlatform

/// Answers in place of every website, and keeps what it was asked.
private final class WebsiteStub: URLProtocol {
    enum Answer: Sendable { case status(Int), redirect(String), offline, silence }

    struct State {
        var answer: @Sendable (URL) -> Answer = { _ in .status(404) }
        var requests: [URLRequest] = []
    }

    static let state = Mutex(State())
    static var requests: [URLRequest] { state.withLock(\.requests) }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let request = request, url = request.url!
        let answer = Self.state.withLock { state in
            state.requests.append(request)
            return state.answer(url)
        }
        func respond(_ status: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        }
        switch answer {
        case .status(let status):
            client?.urlProtocol(self, didReceive: respond(status), cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .redirect(let target):
            let response = respond(302, ["Location": target])
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: target)!), redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .offline: client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        case .silence: break
        }
    }
}

/// Nothing here reaches the network.
@Suite(.serialized) struct ChangePasswordPageTests {
    private static let page = "/.well-known/change-password"

    /// The page for `website`, when only the agreed address gets `answer` and all others `others`.
    private func find(_ website: String, page answer: WebsiteStub.Answer, others: WebsiteStub.Answer = .status(404)) async -> String? {
        WebsiteStub.state.withLock {
            $0 = .init()
            $0.answer = { $0.path() == Self.page ? answer : others }
        }
        return await find(website)
    }

    private func find(_ website: String) async -> String? {
        let finder = ChangePasswordPage { configuration in
            configuration.protocolClasses = [WebsiteStub.self]
            // Should the system ever pass the stub by, it finds a proxy that nobody runs.
            configuration.connectionProxyDictionary = [
                "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": 9,
                "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 9,
            ]
            configuration.timeoutIntervalForRequest = 1
            configuration.timeoutIntervalForResource = 1
        }
        return await finder.address(for: URL(string: website)!)?.absoluteString
    }

    @Test func aWebsiteWithTheAddressOpensIt() async {
        let address = "https://shop.example:8443/.well-known/change-password"
        #expect(await find("https://shop.example:8443/login", page: .status(200)) == address)
        #expect(await find("https://shop.example:8443/login", page: .redirect("https://accounts.shop.example/password")) == address)
        // Where the redirect leads is not asked.
        #expect(Set(WebsiteStub.requests.map { $0.url!.host()! }) == ["shop.example"])
        #expect(WebsiteStub.requests.count == 2)
    }

    @Test func aWebsiteWithoutItOrThatFindsEverythingIsNotBelieved() async {
        #expect(await find("https://shop.example", page: .status(404)) == nil)
        #expect(await find("https://shop.example", page: .status(200), others: .status(200)) == nil)
        #expect(await find("https://shop.example", page: .redirect("https://shop.example/"), others: .redirect("https://shop.example/")) == nil)
        #expect(await find("https://shop.example", page: .status(503)) == nil)
        // No answer to the second question leaves it open.
        #expect(await find("https://shop.example", page: .status(200), others: .offline) == nil)
        #expect(await find("https://shop.example", page: .offline, others: .offline) == nil)
        #expect(await find("https://shop.example", page: .silence, others: .silence) == nil)
    }

    /// Nearly every website sends one of the two to the other, whatever is asked for.
    @Test func wwwIsTheSameWebsite() async {
        func answers(_ hasPage: Bool) {
            WebsiteStub.state.withLock {
                $0 = .init()
                $0.answer = { url in
                    url.host() == "shop.example" ? .redirect("https://www.shop.example\(url.path())")
                        : .status(hasPage && url.path() == Self.page ? 200 : 404)
                }
            }
        }
        answers(true)
        #expect(await find("https://shop.example") == "https://shop.example/.well-known/change-password")
        answers(false)
        #expect(await find("https://shop.example") == nil)
    }

    /// Neither to another website nor without encryption.
    @Test(arguments: ["https://evil.example/.well-known/change-password", "http://www.shop.example/.well-known/change-password"])
    func noOtherRedirectIsFollowed(target: String) async {
        _ = await find("https://shop.example", page: .redirect(target))
        #expect(WebsiteStub.requests.allSatisfy { $0.url!.host() == "shop.example" && $0.url!.scheme == "https" })
    }

    @Test func onlyTheNameOfTheWebsiteIsSent() async {
        _ = await find("https://linh:made-up@shop.example/reset?token=made-up#made-up", page: .status(200))
        #expect(Set(WebsiteStub.requests.map { $0.url!.absoluteString }) == [
            "https://shop.example/.well-known/change-password",
            "https://shop.example/.well-known/resource-that-should-not-exist-whose-status-code-should-not-be-200",
        ])
        #expect(WebsiteStub.requests.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == nil && $0.httpMethod == "GET" })
        #expect(await find("http://shop.example", page: .status(200)) == nil)
        #expect(WebsiteStub.requests.isEmpty)
    }
}
#endif
