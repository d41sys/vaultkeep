import Foundation
import Testing
@testable import VaultCore

@Suite struct TOTPHardeningTests {
    private let validSecret = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ" // "12345678901234567890"
    private let sha256Secret = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZA" // 32-byte RFC 6238 seed
    private let sha512Secret = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNA" // 64-byte RFC 6238 seed

    // MARK: - Strict Algorithm Parsing

    @Test(arguments: [
        ("SHA1", TOTP.Algorithm.sha1),
        ("sha1", .sha1),
        ("SHA-1", .sha1),
        ("sha-1", .sha1),
        ("SHA256", .sha256),
        ("sha256", .sha256),
        ("SHA-256", .sha256),
        ("sha-256", .sha256),
        ("SHA512", .sha512),
        ("sha512", .sha512),
        ("SHA-512", .sha512),
        ("sha-512", .sha512),
    ])
    func acceptsCanonicalAndHyphenatedAlgorithms(raw: String, expected: TOTP.Algorithm) throws {
        let totp = try #require(TOTP("otpauth://totp/Example:user?secret=\(validSecret)&algorithm=\(raw)"))
        #expect(totp.algorithm == expected)
    }

    @Test func hyphenatedAlgorithmsMatchRFC6238Vectors() throws {
        let sha256 = try #require(TOTP("otpauth://totp/Example:user?secret=\(sha256Secret)&algorithm=SHA-256&digits=8"))
        #expect(sha256.code(at: Date(timeIntervalSince1970: 59)) == "46119246")

        let sha512 = try #require(TOTP("otpauth://totp/Example:user?secret=\(sha512Secret)&algorithm=SHA-512&digits=8"))
        #expect(sha512.code(at: Date(timeIntervalSince1970: 59)) == "90693936")
    }

    @Test(arguments: [
        "MD5",
        "SHA384",
        "SHA-384",
        "BOGUS",
        "",
        "SHA1 ",
        "SHA_256",
        "\u{017F}ha1",
    ])
    func rejectsUnsupportedOrMalformedExplicitAlgorithm(raw: String) {
        let encoded = raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? raw
        #expect(TOTP("otpauth://totp/Example:user?secret=\(validSecret)&algorithm=\(encoded)") == nil)
    }

    @Test func rejectsValuelessAlgorithmQueryKey() {
        #expect(TOTP("otpauth://totp/Example:user?secret=\(validSecret)&algorithm") == nil)
    }

    // MARK: - Duplicate Security Query Keys

    @Test(arguments: [
        "otpauth://totp/X:me?secret=GEZDGNBVGY3TQOJQ&secret=JBSWY3DPEHPK3PXP",
        "otpauth://totp/X:me?secret=GEZDGNBVGY3TQOJQ&SECRET=GEZDGNBVGY3TQOJQ",
        "otpauth://totp/X:me?secret=GEZDGNBVGY3TQOJQ&algorithm=SHA1&algorithm=SHA256",
        "otpauth://totp/X:me?secret=GEZDGNBVGY3TQOJQ&algorithm=SHA256&ALGORITHM=SHA256",
        "otpauth://totp/X:me?secret=GEZDGNBVGY3TQOJQ&digits=6&digits=8",
        "otpauth://totp/X:me?secret=GEZDGNBVGY3TQOJQ&digits=6&DIGITS=6",
        "otpauth://totp/X:me?secret=GEZDGNBVGY3TQOJQ&period=30&period=60",
        "otpauth://totp/X:me?secret=GEZDGNBVGY3TQOJQ&period=30&PERIOD=30",
        "otpauth://totp/X:me?secret=GEZDGNBVGY3TQOJQ&encoder=steam&encoder=steam",
    ])
    func rejectsDuplicateSecurityQueryKeys(uri: String) {
        #expect(TOTP(uri) == nil)
    }

    @Test func allowsDuplicateNonSecurityQueryKeys() throws {
        let totp = try #require(TOTP("otpauth://totp/X:me?secret=\(validSecret)&issuer=Example&issuer=Example"))
        #expect(totp.digits == 6)
        #expect(totp.period == 30)
    }

    // MARK: - Digits, Steam, Period, and Empty Secrets

    @Test(arguments: [6, 7, 8])
    func acceptsValidStandardDigits(digits: Int) throws {
        let totp = try #require(TOTP("otpauth://totp/X:me?secret=\(validSecret)&digits=\(digits)"))
        #expect(totp.digits == digits)
        #expect(totp.code(at: Date(timeIntervalSince1970: 59)).count == digits)
    }

    @Test(arguments: ["0", "5", "9", "10", "-6", "+6", "abc", "", "6.0"])
    func rejectsInvalidStandardDigits(rawDigits: String) {
        #expect(TOTP("otpauth://totp/X:me?secret=\(validSecret)&digits=\(rawDigits)") == nil)
    }

    @Test func preservesValidSteamURIsWithExplicitFiveDigits() throws {
        let withEncoder = try #require(TOTP("otpauth://totp/Steam:me?secret=\(validSecret)&digits=5&encoder=steam"))
        #expect(withEncoder.isSteam && withEncoder.digits == 5)
        #expect(withEncoder.code(at: Date(timeIntervalSince1970: 59)).count == 5)

        let withPath = try #require(TOTP("otpauth://totp/Steam:me?secret=\(validSecret)&digits=5"))
        #expect(withPath.isSteam && withPath.digits == 5)

        let steamScheme = try #require(TOTP("steam://\(validSecret)"))
        #expect(steamScheme.isSteam && steamScheme.digits == 5)
        #expect(steamScheme.code(at: Date(timeIntervalSince1970: 59)) == withEncoder.code(at: Date(timeIntervalSince1970: 59)))
    }

    @Test(arguments: ["abc", "", "6", "8", "-5", "+5"])
    func rejectsMalformedOrNonFiveDigitsOnSteamURI(rawDigits: String) {
        #expect(TOTP("otpauth://totp/Steam:me?secret=\(validSecret)&encoder=steam&digits=\(rawDigits)") == nil)
        #expect(TOTP("otpauth://totp/Steam:me?secret=\(validSecret)&digits=\(rawDigits)") == nil)
    }

    @Test func rejectsValuelessDigitsAndPeriodKeys() {
        #expect(TOTP("otpauth://totp/X:me?secret=\(validSecret)&digits") == nil)
        #expect(TOTP("otpauth://totp/Steam:me?secret=\(validSecret)&encoder=steam&digits") == nil)
        #expect(TOTP("otpauth://totp/X:me?secret=\(validSecret)&period") == nil)
    }

    @Test(arguments: [1, 30, 60, 86_400])
    func acceptsValidPeriodRange(period: Int) throws {
        let totp = try #require(TOTP("otpauth://totp/X:me?secret=\(validSecret)&period=\(period)"))
        #expect(totp.period == period)
    }

    @Test(arguments: ["0", "-30", "+30", "86401", "99999999999999999999999", "abc", ""])
    func rejectsMalformedOrOutOfRangePeriod(rawPeriod: String) {
        #expect(TOTP("otpauth://totp/X:me?secret=\(validSecret)&period=\(rawPeriod)") == nil)
    }

    @Test(arguments: [
        "",
        "   ",
        "steam://",
        "steam://?extra=1",
        "otpauth://totp/X:me",
        "otpauth://totp/X:me?secret=",
        "otpauth://totp/X:me?secret=   ",
        "otpauth://totp/X:me?secret========",
    ])
    func rejectsEmptyDecodedSecrets(input: String) {
        #expect(TOTP(input) == nil)
    }

    // MARK: - Strict RFC 4648 Base32 Decoding

    @Test(arguments: [
        ("", ""),
        ("MY======", "f"),
        ("MY", "f"),
        ("my", "f"),
        ("MZXQ====", "fo"),
        ("MZXQ", "fo"),
        ("MZXW6===", "foo"),
        ("MZXW6", "foo"),
        ("MZXW6YQ=", "foob"),
        ("MZXW6YQ", "foob"),
        ("MZXW6YTB", "fooba"),
        ("MZXW6YTBOI======", "foobar"),
        ("MZXW6YTBOI", "foobar"),
        ("mzxw-6ytb\toi\r\n======", "foobar"),
        (" MZXW 6YTB OI ", "foobar"),
    ])
    func decodesRFC4648VectorsAndSeparatorsBeforePadding(encoded: String, expected: String) throws {
        let decoded = try #require(Base32.decode(encoded))
        #expect(decoded == Data(expected.utf8))
    }

    @Test(arguments: [
        "\u{212A}BSWY3DP", // Kelvin sign folds to 'K' under Unicode uppercased()
        "JB\u{017F}WY3DP", // Latin small letter long s folds to 'S' under Unicode uppercased()
        "MZXW6YT\u{00E9}", // Non-ASCII letter
        "JBSWY3D0",        // '0' is not in RFC 4648 Base32
        "JBSWY3D1",        // '1' is not in RFC 4648 Base32
        "JBSWY3D8",        // '8' is not in RFC 4648 Base32
        "JBSWY3D9",        // '9' is not in RFC 4648 Base32
    ])
    func rejectsUnicodeCaseFoldAndNonAlphabetCharacters(input: String) {
        #expect(Base32.decode(input) == nil)
        #expect(TOTP(input) == nil)
    }

    @Test(arguments: [
        "=",
        "====",
        "========",
        "M=Y=====",        // mid-string padding
        "MZXW=6==",        // data after padding
        "MY====== ",       // whitespace after padding
        "MY======-",       // hyphen after padding
        "MY====",          // wrong pad count: (2 + 4) % 8 != 0
        "MZXW6==",         // wrong pad count: (5 + 2) % 8 != 0
        "MZXW6====",       // wrong pad count: (5 + 4) % 8 != 0
        "MZXW6YTB=",       // trailing pad on full quantum
        "MZXW6YTB========", // > 6 pads
    ])
    func rejectsMalformedPadding(input: String) {
        #expect(Base32.decode(input) == nil)
    }

    @Test(arguments: [
        "M",               // 1 % 8 == 1
        "MZX",             // 3 % 8 == 3
        "MZXW6Y",          // 6 % 8 == 6
        "MZXW6YTBM",       // 9 % 8 == 1
        "MZXW6YTBMZX",     // 11 % 8 == 3
        "MZXW6YTBMZXW6Y",  // 14 % 8 == 6
        "M======",         // 1 symbol + 6 pads
        "MZX=====",        // 3 symbols + 5 pads
        "MZXW6Y==",        // 6 symbols + 2 pads
    ])
    func rejectsImpossibleRFC4648Lengths(input: String) {
        #expect(Base32.decode(input) == nil)
    }

    @Test(arguments: [
        "MZ",              // rem 2: 2 trailing bits = 01 (non-zero)
        "MZ======",
        "MZXR",            // rem 4: 4 trailing bits = 0001 (non-zero)
        "MZXR====",
        "MZXW7",           // rem 5: 1 trailing bit = 1 (non-zero)
        "MZXW7===",
        "MZXW6YR",         // rem 7: 3 trailing bits = 001 (non-zero)
        "MZXW6YR=",
        "MZXW6YTBOJ",      // 10 symbols, non-zero trailing pad bits
        "MZXW6YTBOJ======",
    ])
    func rejectsNonZeroTrailingPadBits(input: String) {
        #expect(Base32.decode(input) == nil)
    }

    // MARK: - code(at:) and remaining(at:) Hardening

    @Test func remainingAndCodeHandlePreEpochDistantFutureAndNonFiniteDates() {
        let totp = TOTP(secret: Data("12345678901234567890".utf8), algorithm: .sha1, digits: 6, period: 30)
        let epochCode = totp.code(at: Date(timeIntervalSince1970: 0))

        let edgeDates: [Date] = [
            Date(timeIntervalSince1970: -1),
            Date(timeIntervalSince1970: -5),
            Date(timeIntervalSince1970: -35.7),
            Date.distantPast,
            Date(timeIntervalSince1970: .nan),
            Date(timeIntervalSince1970: .infinity),
            Date(timeIntervalSince1970: -.infinity),
        ]
        for date in edgeDates {
            let rem = totp.remaining(at: date)
            #expect((1...totp.period).contains(rem))
            #expect(totp.code(at: date) == epochCode)
        }

        for future in [Date.distantFuture, Date(timeIntervalSince1970: 1e30)] {
            let rem = totp.remaining(at: future)
            #expect((1...totp.period).contains(rem))
            let code = totp.code(at: future)
            #expect(code.count == 6 && code.allSatisfy(\.isNumber))
        }
    }

    @Test func memberwiseInvalidPeriodAndDigitsDoNotTrap() {
        let secret = Data("12345678901234567890".utf8)
        for badPeriod in [0, -1, -30, Int.min] {
            let totp = TOTP(secret: secret, algorithm: .sha1, digits: 6, period: badPeriod)
            #expect(totp.remaining(at: Date(timeIntervalSince1970: 59)) == 0)
            let code = totp.code(at: Date(timeIntervalSince1970: 59))
            #expect(code.count == 6 && code.allSatisfy(\.isNumber))
        }

        for (badDigits, expectedLength) in [(-5, 6), (0, 6), (5, 6), (9, 8), (20, 8), (100, 8)] {
            let totp = TOTP(secret: secret, algorithm: .sha1, digits: badDigits, period: 30)
            let code = totp.code(at: Date(timeIntervalSince1970: 59))
            #expect(code.count == expectedLength && code.allSatisfy(\.isNumber))
        }
    }
}
