import Foundation
import Testing
@testable import VaultKeepUI

private typealias Run = NoteFormat.Run

private func runs(_ line: String) -> [NoteFormat.Run] {
    guard case .text(let lines)? = NoteFormat(line).blocks.first, lines.count == 1 else { return [] }
    return lines[0].runs
}

struct NoteFormatTests {
    /// What a note written before there was any format can hold.
    @Test(arguments: [
        "pass*word*1", "*Xk9!*", "_Xk9_", "#1", "#1 key", "##", "# # #", "a_b_c", "__init__", "***", "* * *", "- - -", "2 * 3 * 4",
        "-----BEGIN KEY-----\nMII*a*b\n-----END KEY-----", "```\nnever closed", "`open", "*open words", "** two **", ">no", "1.no", "2026. A year",
        "-5", "C:\\*\\_a_b", "two\n\nlines\n", "",
    ])
    func theseStayAsTyped(note: String) {
        #expect(NoteFormat(note).isPlain)
    }

    @Test func wordsBetweenSignsAreStyled() {
        #expect(runs("a **bold one** and *slanted*, `x*y*`.") == [
            Run(text: "a "), Run(text: "bold one", style: .bold), Run(text: " and "), Run(text: "slanted", style: .italic),
            Run(text: ", "), Run(text: "x*y*", style: .code), Run(text: "."),
        ])
        #expect(runs("**a *b* c**") == [
            Run(text: "a ", style: .bold), Run(text: "b", style: [.bold, .italic]), Run(text: " c", style: .bold),
        ])
    }

    @Test func linesBecomeBlocksAndKeepTheirBreaks() {
        let format = NoteFormat("""
            one
              two

            three

            # Top

            - a
              - [x] b
            12) c
            > q
            >
            > r
            ```sh
            a  *b*

            ```
            end

            """)
        #expect(format.blocks == [
            .text([.init(runs: [Run(text: "one")]), .init(runs: [Run(text: "  two")]), .init(), .init(runs: [Run(text: "three")])]),
            .heading(level: 1, [Run(text: "Top")]),
            .text([.init(marker: .init(kind: .bullet, level: 0), runs: [Run(text: "a")]),
                   .init(marker: .init(kind: .tick(true), level: 1), runs: [Run(text: "b")]),
                   .init(marker: .init(kind: .number("12)"), level: 0), runs: [Run(text: "c")])]),
            .quote([.init(runs: [Run(text: "q")]), .init(), .init(runs: [Run(text: "r")])]),
            .code("a  *b*\n"),
            .text([.init(runs: [Run(text: "end")])]),
        ])
    }

    @Test func aLinkWhoseWordsSaySomethingElseShowsItsAddress() throws {
        let evil = try #require(URL(string: "https://evil.test/login"))
        #expect(runs("[https://bank.test](https://evil.test/login)!") == [
            Run(text: "https://bank.test", link: evil), Run(text: " (https://evil.test/login)"), Run(text: "!"),
        ])
        #expect(runs("(see https://evil.test/login).") == [
            Run(text: "(see "), Run(text: "https://evil.test/login", link: evil), Run(text: ")."),
        ])
        // Letters that look like others: the address says what they are.
        #expect(runs("https://b\u{430}nk.test").last?.text.contains("xn--") == true)
    }

    @Test(arguments: [
        "[a](javascript:alert(1))", "[a](file:///etc/passwd)", "[a](vaultkeep://x)", "[a](/etc)", "[a](https://bank.test@evil.test)",
        "https://bank.test@evil.test", "https://", "mailto:", "[\u{202E}a](https://evil.test)", "[a] (b)", "[](https://a.test)",
    ])
    func whatIsNoSafeLinkOpensNothing(note: String) {
        let links = NoteFormat(note).blocks.flatMap { block -> [URL] in
            if case .text(let lines) = block { lines.flatMap(\.runs).compactMap(\.link) } else { [] }
        }
        // The address inside stays a link of its own where it stands bare.
        #expect(links.allSatisfy { $0.absoluteString == "https://evil.test" || $0.absoluteString == "https://a.test" })
        #expect(runs(note).first?.link == nil)
    }

    /// Each of these took time by the square of its length in some way of reading it.
    @Test(.timeLimit(.minutes(1)), arguments: [" *a", "[", "*a (*b [c\n", "```\n", "`", "(_", "[a]("])
    func aLongNoteIsReadAtOnce(part: String) {
        let note = String(repeating: part, count: 200_000 / part.utf8.count)
        #expect(ContinuousClock().measure { _ = NoteFormat(note) } < .seconds(40))
    }
}
