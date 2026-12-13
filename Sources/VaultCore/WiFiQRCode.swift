import Foundation

/// Generates standard Wi-Fi QR code payloads (`WIFI:T:...;S:...;P:...;H:...;;`).
public enum WiFiQRCode {
    /// Escapes special characters per the Wi-Fi QR payload specification.
    /// Backslash (`\`) is escaped first so subsequent escape backslashes are never double-escaped.
    public static func escape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: ";", with: "\\;")
            .replacingOccurrences(of: ",", with: "\\,")
            .replacingOccurrences(of: ":", with: "\\:")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Formats a Wi-Fi configuration string ready to encode in a QR code.
    public static func payload(
        ssid: String,
        password: String,
        security: WiFiDetails.Security,
        hidden: Bool = false
    ) -> String {
        let typeToken: String
        switch security {
        case .wpa: typeToken = "WPA"
        case .wep: typeToken = "WEP"
        case .nopass: typeToken = "nopass"
        }
        let escapedSSID = escape(ssid)
        let effectivePassword = security == .nopass ? "" : escape(password)
        let hiddenToken = hidden ? "true" : "false"
        return "WIFI:T:\(typeToken);S:\(escapedSSID);P:\(effectivePassword);H:\(hiddenToken);;"
    }

    /// Convenience overload formatting a `WiFiDetails` value together with its passphrase.
    public static func payload(for details: WiFiDetails, password: String) -> String {
        payload(
            ssid: details.ssid,
            password: password,
            security: details.security,
            hidden: details.hidden
        )
    }
}
