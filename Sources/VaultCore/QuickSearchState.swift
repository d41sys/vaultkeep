import Foundation

/// Pure countdown math for clipboard auto-clear UI and scheduling.
public enum ClipboardCountdown {
    /// Returns the expiration timestamp after `duration` from `now`, or `nil` when auto-clear is disabled
    /// (`duration <= .zero`) or the resulting timestamp would be non-finite.
    public static func expirationDate(after duration: Duration, from now: Date = Date()) -> Date? {
        let components = duration.components
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        guard seconds.isFinite, seconds > 0 else { return nil }
        let expiry = now.addingTimeInterval(seconds)
        guard expiry.timeIntervalSinceReferenceDate.isFinite, expiry > now else { return nil }
        return expiry
    }

    /// Whole seconds remaining until `expiry` rounded up, or `nil` when absent or already elapsed.
    public static func remainingSeconds(until expiry: Date?, at now: Date = Date()) -> Int? {
        guard let expiry else { return nil }
        let remaining = expiry.timeIntervalSince(now)
        guard remaining.isFinite, remaining > 0 else { return nil }
        let ceiled = ceil(remaining)
        guard ceiled.isFinite else { return nil }
        if ceiled >= Double(Int.max) { return Int.max }
        return Int(ceiled)
    }
}

/// Pure selection and URL-validation helpers for the menu bar quick-search list.
public enum QuickSearchNavigation {
    /// Keeps `current` if it still exists in `orderedIDs`; otherwise selects the first item (or `nil` if empty).
    public static func reconcileSelection(current: UUID?, in orderedIDs: [UUID]) -> UUID? {
        guard !orderedIDs.isEmpty else { return nil }
        if let current, orderedIDs.contains(current) {
            return current
        }
        return orderedIDs.first
    }

    /// Moves selection by `delta` with clean wraparound across `orderedIDs`.
    public static func move(current: UUID?, in orderedIDs: [UUID], delta: Int) -> UUID? {
        guard !orderedIDs.isEmpty else { return nil }
        guard let current, let index = orderedIDs.firstIndex(of: current) else {
            return delta < 0 ? orderedIDs.last : orderedIDs.first
        }
        let count = orderedIDs.count
        let offset = delta % count
        let next = (index + offset + count) % count
        return orderedIDs[next]
    }

    /// Returns the first safe `http` or `https` URL in `urls`, rejecting non-HTTP schemes,
    /// scheme-relative URLs, embedded userinfo, empty hosts, and control or whitespace characters.
    public static func primaryOpenableURL(in urls: [String]) -> URL? {
        for raw in urls {
            if let url = openableURL(raw) {
                return url
            }
        }
        return nil
    }

    private static func openableURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("//") else { return nil }

        for scalar in trimmed.unicodeScalars {
            if scalar.value <= 0x20
                || scalar.value == 0x7F
                || CharacterSet.controlCharacters.contains(scalar)
                || CharacterSet.whitespacesAndNewlines.contains(scalar)
            {
                return nil
            }
        }

        let lowercased = trimmed.lowercased()
        let candidate: String
        if lowercased.hasPrefix("https://") || lowercased.hasPrefix("http://") {
            candidate = trimmed
        } else if trimmed.contains("://") {
            return nil
        } else {
            let delimiterIndex = trimmed.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? trimmed.endIndex
            let authority = trimmed[..<delimiterIndex]
            guard !authority.isEmpty else { return nil }

            if authority.hasPrefix("[") {
                // Validated as a bracketed IPv6 literal below.
            } else if authority.contains(":") {
                let parts = authority.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count == 2 else { return nil }
                let hostPart = parts[0]
                let portPart = parts[1]
                let validHostPrefix = hostPart.contains(".") || hostPart.caseInsensitiveCompare("localhost") == .orderedSame
                guard validHostPrefix,
                      !portPart.isEmpty,
                      portPart.allSatisfy({ $0.isASCII && $0.isNumber }),
                      let port = Int(portPart),
                      (1...65535).contains(port)
                else {
                    return nil
                }
            }
            candidate = "https://\(trimmed)"
        }

        // Validate raw authority before URLComponents parsing to block percent-encoded authority/host smuggling
        // (e.g. %40, %2f, %5c, %00, %20, %3a, %23, %3f) while preserving Unicode/Punycode IDN hosts and
        // percent-encoded paths/queries/fragments.
        guard let schemeSeparator = candidate.range(of: "://") else { return nil }
        let afterScheme = candidate[schemeSeparator.upperBound...]
        let authorityEnd = afterScheme.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? afterScheme.endIndex
        let rawAuthority = afterScheme[..<authorityEnd]
        guard !rawAuthority.isEmpty,
              !rawAuthority.contains(where: { $0 == "%" || $0 == "@" || $0 == "\\" })
        else {
            return nil
        }

        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.user == nil,
              components.password == nil,
              components.percentEncodedUser == nil,
              components.percentEncodedPassword == nil,
              let host = components.host,
              isValidHost(host, rawAuthority: rawAuthority)
        else {
            return nil
        }

        if let port = components.port, !(1...65535).contains(port) {
            return nil
        }

        return components.url
    }

    private static func isValidHost(_ host: String, rawAuthority: Substring) -> Bool {
        guard !host.isEmpty else { return false }

        for scalar in host.unicodeScalars {
            if scalar.value <= 0x20
                || scalar.value == 0x7F
                || CharacterSet.controlCharacters.contains(scalar)
                || CharacterSet.whitespacesAndNewlines.contains(scalar)
            {
                return false
            }
            switch scalar {
            case "%", "@", "/", "\\", "?", "#":
                return false
            default:
                break
            }
        }

        if rawAuthority.hasPrefix("[") {
            guard let closeBracket = rawAuthority.firstIndex(of: "]") else { return false }
            let ipv6Body = rawAuthority[rawAuthority.index(after: rawAuthority.startIndex)..<closeBracket]
            guard isValidIPv6Body(ipv6Body) else { return false }

            let afterBracket = rawAuthority[rawAuthority.index(after: closeBracket)...]
            if !afterBracket.isEmpty {
                guard afterBracket.first == ":" else { return false }
                let portPart = afterBracket.dropFirst()
                guard !portPart.isEmpty,
                      portPart.allSatisfy({ $0.isASCII && $0.isNumber }),
                      let port = Int(portPart),
                      (1...65535).contains(port)
                else {
                    return false
                }
            }

            let decodedBody: Substring
            if host.hasPrefix("[") && host.hasSuffix("]") {
                decodedBody = host.dropFirst().dropLast()
            } else {
                decodedBody = host[...]
            }
            return isValidIPv6Body(decodedBody)
        } else {
            return !host.contains(where: { $0 == ":" || $0 == "[" || $0 == "]" })
        }
    }

    private static func isValidIPv6Body(_ body: Substring) -> Bool {
        guard !body.isEmpty, body.contains(":") else { return false }
        return body.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x30...0x39, // 0-9
                 0x41...0x46, // A-F
                 0x61...0x66, // a-f
                 0x3A,        // :
                 0x2E:        // .
                true
            default:
                false
            }
        }
    }
}
