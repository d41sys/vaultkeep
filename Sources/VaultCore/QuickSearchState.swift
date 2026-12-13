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

            if authority.contains(":") {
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

        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host,
              !host.isEmpty
        else {
            return nil
        }

        if let port = components.port, !(1...65535).contains(port) {
            return nil
        }

        return components.url
    }
}
