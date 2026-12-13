import Foundation

/// Parsed token inside an Auto-Type sequence template.
public enum AutoTypeToken: Equatable, Sendable {
    case literal(String)
    case username
    case password
    case totp
    case tab
    case enter
    case space
    case delay(milliseconds: Int)
}

/// Non-character special key emitted during Auto-Type playback.
public enum AutoTypeSpecialKey: Equatable, Sendable {
    case tab
    case enter
    case space
}

/// Concrete step produced by expanding an Auto-Type sequence against a credential.
public enum AutoTypeAction: Equatable, Sendable {
    case text(String)
    case key(AutoTypeSpecialKey)
    case delay(milliseconds: Int)
}

/// Validation and expansion failures for Auto-Type templates.
public enum AutoTypeError: Error, Equatable, Sendable, LocalizedError {
    case emptySequence
    case sequenceTooLong(limit: Int)
    case unknownToken(String)
    case unclosedBrace
    case invalidDelay(String)
    case tooManyDelays(limit: Int)
    case totalDelayExceeded(limitMs: Int)
    case controlCharacterNotAllowed
    case expandedTooLong(limit: Int)
    case missingTOTP

    public var errorDescription: String? {
        switch self {
        case .emptySequence:
            "Auto-Type sequence cannot be empty."
        case .sequenceTooLong(let limit):
            "Auto-Type sequence exceeds the \(limit)-character limit."
        case .unknownToken(let token):
            "Unknown Auto-Type token “{\(token)}”."
        case .unclosedBrace:
            "Auto-Type sequence has an unmatched brace. Use {{ or }} for literal braces."
        case .invalidDelay(let value):
            "Invalid delay “\(value)”. Delays must be between \(AutoTypeSequence.minDelayMs) and \(AutoTypeSequence.maxDelayMs) ms."
        case .tooManyDelays(let limit):
            "Auto-Type sequence cannot contain more than \(limit) delay tokens."
        case .totalDelayExceeded(let limitMs):
            "Total Auto-Type delay cannot exceed \(limitMs) ms."
        case .controlCharacterNotAllowed:
            "Auto-Type sequence cannot contain control characters."
        case .expandedTooLong(let limit):
            "Expanded Auto-Type output exceeds the \(limit)-character limit."
        case .missingTOTP:
            "This login does not have a valid one-time code secret for {TOTP}."
        }
    }
}

/// Bounded parser, expander, and UTF-16 chunker for Auto-Type keystroke sequences.
public enum AutoTypeSequence {
    public static let defaultSequence = "{USERNAME}{TAB}{PASSWORD}{ENTER}"
    public static let customFieldName = "Auto-Type Sequence"
    public static let maxSequenceLength = 256
    public static let maxExpandedCharacters = 1024
    public static let minDelayMs = 50
    public static let maxDelayMs = 3000
    public static let maxDelayTokens = 8
    public static let maxTotalDelayMs = 10_000

    /// Parses a bounded sequence template such as `{USERNAME}{TAB}{PASSWORD}{ENTER}`.
    /// Supports `{{` and `}}` escaping for literal braces and case-insensitive tokens.
    public static func parse(_ template: String) throws(AutoTypeError) -> [AutoTypeToken] {
        guard !template.isEmpty else { throw .emptySequence }
        guard template.count <= maxSequenceLength else { throw .sequenceTooLong(limit: maxSequenceLength) }

        for scalar in template.unicodeScalars {
            if isASCIIControl(scalar) {
                throw .controlCharacterNotAllowed
            }
        }

        var tokens: [AutoTypeToken] = []
        var literal = ""
        var delayCount = 0
        var totalDelayMs = 0

        func flushLiteral() {
            if !literal.isEmpty {
                tokens.append(.literal(literal))
                literal = ""
            }
        }

        var index = template.startIndex
        while index < template.endIndex {
            let ch = template[index]
            if ch == "{" {
                let next = template.index(after: index)
                guard next < template.endIndex else { throw .unclosedBrace }
                if template[next] == "{" {
                    literal.append("{")
                    index = template.index(after: next)
                    continue
                }
                guard let close = template[next...].firstIndex(of: "}") else {
                    throw .unclosedBrace
                }
                flushLiteral()
                let rawToken = String(template[next..<close])
                let parsed = try parseBraceToken(rawToken)
                if case .delay(let ms) = parsed {
                    delayCount += 1
                    if delayCount > maxDelayTokens {
                        throw .tooManyDelays(limit: maxDelayTokens)
                    }
                    totalDelayMs += ms
                    if totalDelayMs > maxTotalDelayMs {
                        throw .totalDelayExceeded(limitMs: maxTotalDelayMs)
                    }
                }
                tokens.append(parsed)
                index = template.index(after: close)
            } else if ch == "}" {
                let next = template.index(after: index)
                guard next < template.endIndex, template[next] == "}" else {
                    throw .unclosedBrace
                }
                literal.append("}")
                index = template.index(after: next)
            } else {
                literal.append(ch)
                index = template.index(after: index)
            }
        }

        flushLiteral()
        guard !tokens.isEmpty else { throw .emptySequence }
        return tokens
    }

    /// Expands parsed tokens into concrete keystroke and delay actions for `credential`.
    /// Control characters (`< 0x20` or `0x7F`) are stripped from expanded text fields.
    public static func expand(
        tokens: [AutoTypeToken],
        credential: Credential,
        now: Date = Date()
    ) throws(AutoTypeError) -> [AutoTypeAction] {
        var actions: [AutoTypeAction] = []
        var expandedCharacters = 0
        var delayCount = 0
        var totalDelayMs = 0

        func appendText(_ raw: String) throws(AutoTypeError) {
            let sanitized = stripASCIIControlCharacters(raw)
            guard !sanitized.isEmpty else { return }
            expandedCharacters += sanitized.count
            if expandedCharacters > maxExpandedCharacters {
                throw .expandedTooLong(limit: maxExpandedCharacters)
            }
            actions.append(.text(sanitized))
        }

        for token in tokens {
            switch token {
            case .literal(let text):
                try appendText(text)
            case .username:
                try appendText(credential.username.value)
            case .password:
                try appendText(credential.password.value)
            case .totp:
                guard let totp = TOTP(credential.totpSecret.value) else {
                    throw .missingTOTP
                }
                try appendText(totp.code(at: now))
            case .tab:
                actions.append(.key(.tab))
            case .enter:
                actions.append(.key(.enter))
            case .space:
                actions.append(.key(.space))
            case .delay(let ms):
                guard (minDelayMs...maxDelayMs).contains(ms) else {
                    throw .invalidDelay("\(ms)")
                }
                delayCount += 1
                if delayCount > maxDelayTokens {
                    throw .tooManyDelays(limit: maxDelayTokens)
                }
                totalDelayMs += ms
                if totalDelayMs > maxTotalDelayMs {
                    throw .totalDelayExceeded(limitMs: maxTotalDelayMs)
                }
                actions.append(.delay(milliseconds: ms))
            }
        }

        return actions
    }

    /// Reads the first non-empty custom field matching `customFieldName` (case-insensitive, trimmed),
    /// or returns `fallback` if none is configured on `credential`.
    public static func sequence(for credential: Credential, fallback: String = defaultSequence) -> String {
        for field in credential.customFields.value {
            let trimmedName = field.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedName.caseInsensitiveCompare(customFieldName) == .orderedSame {
                let trimmedValue = field.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedValue.isEmpty {
                    return trimmedValue
                }
            }
        }
        return fallback
    }

    /// Splits `text` into UTF-16 code-unit chunks of at most `maxCodeUnits` (clamped to at least 2),
    /// never splitting a UTF-16 surrogate pair across chunk boundaries.
    public static func utf16Chunks(of text: String, maxCodeUnits: Int = 20) -> [[UInt16]] {
        let limit = max(2, maxCodeUnits)
        let units = Array(text.utf16)
        guard !units.isEmpty else { return [] }

        var chunks: [[UInt16]] = []
        var start = 0
        while start < units.count {
            var end = min(start + limit, units.count)
            if end < units.count && end > start + 1 {
                let lastUnit = units[end - 1]
                if (0xD800...0xDBFF).contains(lastUnit) {
                    end -= 1
                }
            }
            chunks.append(Array(units[start..<end]))
            start = end
        }
        return chunks
    }

    // MARK: Private helpers

    private static func parseBraceToken(_ raw: String) throws(AutoTypeError) -> AutoTypeToken {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw .unknownToken(raw) }
        let upper = trimmed.uppercased()

        switch upper {
        case "USERNAME":
            return .username
        case "PASSWORD":
            return .password
        case "TOTP":
            return .totp
        case "TAB":
            return .tab
        case "ENTER":
            return .enter
        case "SPACE":
            return .space
        case "DELAY":
            throw .invalidDelay(raw)
        default:
            if upper.hasPrefix("DELAY ") {
                let arg = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                guard !arg.isEmpty,
                      arg.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }),
                      let ms = Int(arg),
                      (minDelayMs...maxDelayMs).contains(ms) else {
                    throw .invalidDelay(raw)
                }
                return .delay(milliseconds: ms)
            }
            throw .unknownToken(raw)
        }
    }

    private static func isASCIIControl(_ scalar: UnicodeScalar) -> Bool {
        scalar.value < 0x20 || scalar.value == 0x7F
    }

    private static func stripASCIIControlCharacters(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        result.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars where !isASCIIControl(scalar) {
            result.append(scalar)
        }
        return String(result)
    }
}
