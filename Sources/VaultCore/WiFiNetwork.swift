import Foundation

/// A wireless network to join, as phones read it from a QR code.
public struct WiFiNetwork: Equatable, Sendable {
    public enum Security: Equatable, Sendable {
        /// WPA, WPA2 or WPA3: the code has one word for them all.
        case wpa
        /// The old one that WPA replaced.
        case wep
        /// No password. Everyone can join and listen in.
        case open
    }

    public var name: String
    public var password: String
    public var security: Security

    public init(name: String, password: String, security: Security = .wpa) {
        self.name = name; self.password = password; self.security = security
    }

    /// The name and password in a login or note that is for a network by one of its fields, its title or a tag. The name
    /// is empty if only the title says so and there is no username. Nil for other items, and without a password.
    public init?(of item: Credential) {
        guard item.kind != .card else { return nil }
        let fields = item.customFields.value
        func value(_ names: Set<String>) -> String? {
            fields.first { names.contains(Self.key($0.name)) && !$0.value.isEmpty }?.value
        }
        let name = value(Self.nameFields), ownPassword = value(Self.passwordFields)
        guard name != nil || ownPassword != nil || ([item.title.value] + item.tags.value).contains(where: Self.isAboutWiFi) else { return nil }
        // A router has a password of its own, for its settings. That is the one of the login then.
        let password = ownPassword ?? item.password.value
        guard !password.isEmpty else { return nil }
        let security = value(Self.securityFields).map(Self.key) ?? ""
        self.init(name: name ?? item.username.value, password: password,
                  security: ["none", "open", "nosecurity"].contains(security) ? .open : security.hasPrefix("wep") ? .wep : .wpa)
    }

    /// What the QR code says. The signs that end or divide its parts have a backslash before them.
    public var text: String {
        func escaped(_ text: String) -> String {
            text.reduce(into: "") { if "\\;,\":".contains($1) { $0.append("\\") }; $0.append($1) }
        }
        return switch security {
        case .wep: "WIFI:T:WEP;S:\(escaped(name));P:\(escaped(password));;"
        case .wpa: "WIFI:T:WPA;S:\(escaped(name));P:\(escaped(password));;"
        case .open: "WIFI:T:nopass;S:\(escaped(name));;"
        }
    }

    /// Whether a name can be that of a network: 32 bytes at most.
    public static func isName(_ name: String) -> Bool { !name.isEmpty && name.utf8.count <= 32 }

    /// Whether the password can be one: for WPA 8 to 63 letters, digits and signs, or 64 hexadecimal digits, and for WEP 5
    /// or 13 of them, or 10 or 26 hexadecimal digits.
    public var hasPossiblePassword: Bool {
        if security == .open { return true }
        let count = password.utf8.count
        let isPlain = password.utf8.allSatisfy { (0x20...0x7E).contains($0) }
        let isHexadecimal = password.allSatisfy { $0.isASCII && $0.isHexDigit }
        return security == .wep ? isPlain && [5, 13].contains(count) || isHexadecimal && [10, 26].contains(count)
            : isPlain && (8...63).contains(count) || isHexadecimal && count == 64
    }

    fileprivate static let nameFields: Set<String> = ["network", "networkname", "ssid", "wifi", "wifiname", "wlan", "wlanname"]
    private static let passwordFields: Set<String> = [
        "wifipassword", "wirelesspassword", "wirelessnetworkpassword", "networkpassword", "wlanpassword", "wifikey", "networkkey", "wpakey",
    ]
    private static let securityFields: Set<String> = ["security", "wirelesssecurity", "wifisecurity", "networksecurity"]

    /// Without spaces, hyphens and capitals: "Wi-Fi password" is "wifipassword".
    fileprivate static func key(_ text: String) -> String { String(text.lowercased().filter(\.isLetter)) }

    private static func isAboutWiFi(_ text: String) -> Bool {
        let text = key(text)
        return ["wifi", "wlan", "ssid", "wirelessnetwork"].contains(where: text.contains)
    }
}

extension CredentialDraft {
    /// Saves the name of the network in the field that has it, or in a new one.
    public mutating func setNetworkName(_ name: String) {
        if let index = customFields.firstIndex(where: { WiFiNetwork.nameFields.contains(WiFiNetwork.key($0.name)) }) {
            customFields[index].value = name
        } else {
            customFields.append(CustomField(name: "Network", value: name))
        }
    }
}
