import Foundation
import Testing
import VaultCore

@Suite struct ClipboardCountdownTests {
    @Test func computesExpirationForPositiveDurations() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(ClipboardCountdown.expirationDate(after: .seconds(90), from: now) == now.addingTimeInterval(90))
        #expect(ClipboardCountdown.expirationDate(after: .milliseconds(1500), from: now) == now.addingTimeInterval(1.5))
        #expect(ClipboardCountdown.expirationDate(after: .milliseconds(1), from: now) == now.addingTimeInterval(0.001))
    }

    @Test func returnsNilForZeroOrNegativeDurations() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(ClipboardCountdown.expirationDate(after: .zero, from: now) == nil)
        #expect(ClipboardCountdown.expirationDate(after: .seconds(-1), from: now) == nil)
        #expect(ClipboardCountdown.expirationDate(after: .seconds(-90), from: now) == nil)
        let negativeSubsecond = Duration(secondsComponent: -1, attosecondsComponent: 500_000_000_000_000_000)
        #expect(ClipboardCountdown.expirationDate(after: negativeSubsecond, from: now) == nil)
    }

    @Test func handlesHugeAndOverflowingDurationsWithoutCrashing() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let huge = Duration.seconds(Int64.max)
        if let expiry = ClipboardCountdown.expirationDate(after: huge, from: now) {
            #expect(expiry.timeIntervalSinceReferenceDate.isFinite)
            let remaining = ClipboardCountdown.remainingSeconds(until: expiry, at: now)
            #expect(remaining == Int.max)
        }

        let nearOverflow = Date(timeIntervalSinceReferenceDate: Double.greatestFiniteMagnitude)
        #expect(ClipboardCountdown.expirationDate(after: huge, from: nearOverflow) == nil)
        #expect(ClipboardCountdown.remainingSeconds(until: Date(timeIntervalSinceReferenceDate: .infinity), at: now) == nil)
        #expect(ClipboardCountdown.remainingSeconds(until: .distantFuture, at: now) != nil)
    }

    @Test func remainingSecondsRoundsUpAndExpiresAtZero() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(ClipboardCountdown.remainingSeconds(until: nil, at: now) == nil)
        #expect(ClipboardCountdown.remainingSeconds(until: now, at: now) == nil)
        #expect(ClipboardCountdown.remainingSeconds(until: now.addingTimeInterval(-0.01), at: now) == nil)

        #expect(ClipboardCountdown.remainingSeconds(until: now.addingTimeInterval(0.001), at: now) == 1)
        #expect(ClipboardCountdown.remainingSeconds(until: now.addingTimeInterval(0.5), at: now) == 1)
        #expect(ClipboardCountdown.remainingSeconds(until: now.addingTimeInterval(1.0), at: now) == 1)
        #expect(ClipboardCountdown.remainingSeconds(until: now.addingTimeInterval(1.001), at: now) == 2)
        #expect(ClipboardCountdown.remainingSeconds(until: now.addingTimeInterval(89.2), at: now) == 90)
        #expect(ClipboardCountdown.remainingSeconds(until: now.addingTimeInterval(90.0), at: now) == 90)
    }
}

@Suite struct QuickSearchNavigationTests {
    @Test func reconcilesSelectionAcrossFilterChanges() {
        let a = UUID()
        let b = UUID()
        let c = UUID()
        let missing = UUID()

        #expect(QuickSearchNavigation.reconcileSelection(current: nil, in: []) == nil)
        #expect(QuickSearchNavigation.reconcileSelection(current: a, in: []) == nil)
        #expect(QuickSearchNavigation.reconcileSelection(current: nil, in: [a, b, c]) == a)
        #expect(QuickSearchNavigation.reconcileSelection(current: b, in: [a, b, c]) == b)
        #expect(QuickSearchNavigation.reconcileSelection(current: c, in: [a, b, c]) == c)
        #expect(QuickSearchNavigation.reconcileSelection(current: missing, in: [a, b, c]) == a)
    }

    @Test func movesSelectionWithWraparoundAndLargeDeltas() {
        let a = UUID()
        let b = UUID()
        let c = UUID()
        let ids = [a, b, c]

        #expect(QuickSearchNavigation.move(current: nil, in: [], delta: 1) == nil)
        #expect(QuickSearchNavigation.move(current: a, in: [], delta: -1) == nil)

        #expect(QuickSearchNavigation.move(current: a, in: [a], delta: 1) == a)
        #expect(QuickSearchNavigation.move(current: a, in: [a], delta: -1) == a)

        #expect(QuickSearchNavigation.move(current: nil, in: ids, delta: 1) == a)
        #expect(QuickSearchNavigation.move(current: nil, in: ids, delta: -1) == c)
        #expect(QuickSearchNavigation.move(current: UUID(), in: ids, delta: 1) == a)
        #expect(QuickSearchNavigation.move(current: UUID(), in: ids, delta: -1) == c)

        #expect(QuickSearchNavigation.move(current: a, in: ids, delta: 1) == b)
        #expect(QuickSearchNavigation.move(current: b, in: ids, delta: 1) == c)
        #expect(QuickSearchNavigation.move(current: c, in: ids, delta: 1) == a)

        #expect(QuickSearchNavigation.move(current: a, in: ids, delta: -1) == c)
        #expect(QuickSearchNavigation.move(current: c, in: ids, delta: -1) == b)
        #expect(QuickSearchNavigation.move(current: b, in: ids, delta: -1) == a)

        #expect(QuickSearchNavigation.move(current: a, in: ids, delta: 0) == a)
        #expect(QuickSearchNavigation.move(current: a, in: ids, delta: 4) == b)
        #expect(QuickSearchNavigation.move(current: a, in: ids, delta: -4) == c)

        // Ensure extreme deltas never overflow.
        let extremeForward = QuickSearchNavigation.move(current: b, in: ids, delta: Int.max)
        let extremeBackward = QuickSearchNavigation.move(current: b, in: ids, delta: Int.min)
        #expect(extremeForward != nil && ids.contains(extremeForward!))
        #expect(extremeBackward != nil && ids.contains(extremeBackward!))
    }

    @Test func acceptsCleanHTTPAndSchemelessHostPortURLs() {
        #expect(QuickSearchNavigation.primaryOpenableURL(in: ["https://example.com"])?.absoluteString == "https://example.com")
        #expect(QuickSearchNavigation.primaryOpenableURL(in: ["http://example.com/login?next=/home#top"])?.absoluteString == "http://example.com/login?next=/home#top")
        #expect(QuickSearchNavigation.primaryOpenableURL(in: ["  HTTPS://EXAMPLE.COM/Login \n"])?.absoluteString == "HTTPS://EXAMPLE.COM/Login")
        #expect(QuickSearchNavigation.primaryOpenableURL(in: ["example.com"])?.absoluteString == "https://example.com")
        #expect(QuickSearchNavigation.primaryOpenableURL(in: ["example.com:8080/login"])?.absoluteString == "https://example.com:8080/login")
        #expect(QuickSearchNavigation.primaryOpenableURL(in: ["localhost:3000/app"])?.absoluteString == "https://localhost:3000/app")
        #expect(QuickSearchNavigation.primaryOpenableURL(in: ["localhost/admin"])?.absoluteString == "https://localhost/admin")
    }

    @Test func skipsInvalidEntriesAndReturnsFirstSafeURL() {
        let urls = [
            "",
            "javascript:alert(1)",
            "//evil.example/phish",
            "https://user:pass@example.com",
            "example.com:8080/login",
            "https://fallback.example.com",
        ]
        #expect(QuickSearchNavigation.primaryOpenableURL(in: urls)?.absoluteString == "https://example.com:8080/login")
    }

    @Test(arguments: [
        "",
        "   ",
        "\t\n",
        "//evil.example/path",
        "///etc/passwd",
        "javascript:alert(1)",
        "JAVASCRIPT:void(0)",
        "javascript:1234",
        "tel:12345",
        "tel:+15551234",
        "file:///etc/passwd",
        "file:/etc/passwd",
        "data:text/html,<script>alert(1)</script>",
        "mailto:user@example.com",
        "ftp://example.com/file",
        "ssh://example.com",
        "custom://open",
        "https://user:pass@example.com",
        "https://user@example.com",
        "https://:pass@example.com",
        "https://@example.com",
        "user:pass@example.com",
        "user@example.com",
        "https://example.com/a b",
        "https://example.com/\tfoo",
        "https://example.com/\nfoo",
        "https://example.com/\u{0000}",
        "https://example.com/\u{001F}",
        "https://example.com/\u{007F}",
        "https://",
        "https:///path",
        "/relative/path",
        "?query=only",
        "#fragment",
        "example.com:0/login",
        "example.com:70000/login",
        "example.com:abc/login",
        "example.com:+80/login",
        "https://example.com:0/login",
        "notahost:8080/login",
    ])
    func rejectsUnsafeOrMalformedURLs(raw: String) {
        #expect(QuickSearchNavigation.primaryOpenableURL(in: [raw]) == nil)
    }
}
