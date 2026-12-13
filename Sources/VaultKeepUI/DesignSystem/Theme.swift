#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import Observation
import SwiftUI

// MARK: - 4-State Adaptive Color

extension Color {
    /// Creates a color with distinct values for Light, Dark, and Increase Contrast modes (HIG Color).
    static func vkDynamic(
        light: (Double, Double, Double, Double),
        dark: (Double, Double, Double, Double),
        highContrastLight: (Double, Double, Double, Double)? = nil,
        highContrastDark: (Double, Double, Double, Double)? = nil
    ) -> Color {
        let hcLight = highContrastLight ?? light
        let hcDark = highContrastDark ?? dark
        #if os(macOS)
        return Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua, .vibrantDark, .vibrantLight])
                .map { $0 == .darkAqua || $0 == .vibrantDark } ?? false
            let isHighContrast = appearance.bestMatch(from: [
                .accessibilityHighContrastAqua,
                .accessibilityHighContrastDarkAqua,
                .accessibilityHighContrastVibrantLight,
                .accessibilityHighContrastVibrantDark,
                .aqua,
                .darkAqua,
            ]).map {
                $0 == .accessibilityHighContrastAqua
                    || $0 == .accessibilityHighContrastDarkAqua
                    || $0 == .accessibilityHighContrastVibrantLight
                    || $0 == .accessibilityHighContrastVibrantDark
            } ?? false
            let rgba = isDark ? (isHighContrast ? hcDark : dark) : (isHighContrast ? hcLight : light)
            return NSColor(srgbRed: rgba.0, green: rgba.1, blue: rgba.2, alpha: rgba.3)
        })
        #elseif canImport(UIKit)
        return Color(uiColor: UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let isHighContrast = traits.accessibilityContrast == .high
            let rgba = isDark ? (isHighContrast ? hcDark : dark) : (isHighContrast ? hcLight : light)
            return UIColor(red: rgba.0, green: rgba.1, blue: rgba.2, alpha: rgba.3)
        })
        #else
        return Color(red: light.0, green: light.1, blue: light.2, opacity: light.3)
        #endif
    }
}

// MARK: - Accent Themes

public struct VKAccent: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    /// Nil for `.system` (follows the user's macOS/iOS System Accent Color per Apple HIG).
    let baseRGBA: (Double, Double, Double)?
    let lightTextRGBA: (Double, Double, Double)?
    let deepTextRGBA: (Double, Double, Double)?
    let darkOnAccent: Bool

    public static func == (lhs: VKAccent, rhs: VKAccent) -> Bool { lhs.id == rhs.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }

    public var swatchColor: Color {
        guard let b = baseRGBA else { return .accentColor }
        return Color(red: b.0, green: b.1, blue: b.2)
    }

    public var tintColor: Color? {
        guard let b = baseRGBA else { return nil }
        return Color(red: b.0, green: b.1, blue: b.2)
    }

    public var accentTextColor: Color {
        guard let l = lightTextRGBA, let d = deepTextRGBA else { return .accentColor }
        return .vkDynamic(
            light: (d.0, d.1, d.2, 1),
            dark: (l.0, l.1, l.2, 1),
            highContrastLight: (max(0, d.0 - 0.08), max(0, d.1 - 0.08), max(0, d.2 - 0.08), 1),
            highContrastDark: (min(1, l.0 + 0.08), min(1, l.1 + 0.08), min(1, l.2 + 0.08), 1)
        )
    }

    public var onAccentColor: Color {
        darkOnAccent ? Color.black.opacity(0.88) : .white
    }

    public static let system = VKAccent(
        id: "system",
        name: "System",
        baseRGBA: nil,
        lightTextRGBA: nil,
        deepTextRGBA: nil,
        darkOnAccent: false
    )

    public static let all: [VKAccent] = [
        .system,
        VKAccent(id: "cobalt", name: "Cobalt",
                 baseRGBA: (0.20, 0.45, 0.94),
                 lightTextRGBA: (0.45, 0.67, 1.00),
                 deepTextRGBA: (0.12, 0.34, 0.78),
                 darkOnAccent: false),
        VKAccent(id: "teal", name: "Teal",
                 baseRGBA: (0.11, 0.59, 0.56),
                 lightTextRGBA: (0.31, 0.80, 0.76),
                 deepTextRGBA: (0.06, 0.45, 0.43),
                 darkOnAccent: false),
        VKAccent(id: "indigo", name: "Indigo",
                 baseRGBA: (0.39, 0.36, 0.89),
                 lightTextRGBA: (0.61, 0.58, 1.00),
                 deepTextRGBA: (0.29, 0.25, 0.74),
                 darkOnAccent: false),
        VKAccent(id: "emerald", name: "Emerald",
                 baseRGBA: (0.16, 0.62, 0.40),
                 lightTextRGBA: (0.34, 0.82, 0.58),
                 deepTextRGBA: (0.09, 0.48, 0.30),
                 darkOnAccent: false),
        VKAccent(id: "amber", name: "Amber",
                 baseRGBA: (0.86, 0.55, 0.14),
                 lightTextRGBA: (0.98, 0.74, 0.34),
                 deepTextRGBA: (0.64, 0.38, 0.05),
                 darkOnAccent: true),
        VKAccent(id: "rose", name: "Rose",
                 baseRGBA: (0.82, 0.28, 0.48),
                 lightTextRGBA: (0.98, 0.50, 0.66),
                 deepTextRGBA: (0.66, 0.18, 0.36),
                 darkOnAccent: false),
        VKAccent(id: "graphite", name: "Graphite",
                 baseRGBA: (0.45, 0.49, 0.55),
                 lightTextRGBA: (0.72, 0.76, 0.82),
                 deepTextRGBA: (0.30, 0.34, 0.40),
                 darkOnAccent: false),
    ]

    public static func matching(_ id: String?) -> VKAccent {
        all.first { $0.id == id } ?? .system
    }
}

// MARK: - Theme Store

@MainActor
@Observable
public final class VKThemeStore {
    private static let defaultsKey = "VaultKeepAccentThemeID"

    public var accentID: String {
        didSet {
            UserDefaults.standard.set(accentID, forKey: Self.defaultsKey)
        }
    }

    public var accent: VKAccent {
        VKAccent.matching(accentID)
    }

    public init() {
        self.accentID = UserDefaults.standard.string(forKey: Self.defaultsKey) ?? VKAccent.system.id
    }
}

// MARK: - Palette

enum VKPalette {
    /// 4-state semantic status colors (Light, Dark, High-Contrast Light, High-Contrast Dark).
    static let danger: Color = .vkDynamic(
        light: (0.78, 0.14, 0.16, 1.0),
        dark: (1.00, 0.42, 0.40, 1.0),
        highContrastLight: (0.64, 0.08, 0.10, 1.0),
        highContrastDark: (1.00, 0.56, 0.54, 1.0)
    )

    static let warning: Color = .vkDynamic(
        light: (0.76, 0.36, 0.02, 1.0),
        dark: (1.00, 0.64, 0.22, 1.0),
        highContrastLight: (0.62, 0.28, 0.00, 1.0),
        highContrastDark: (1.00, 0.74, 0.36, 1.0)
    )

    /// Deep amber/ochre in Light & High-Contrast Light so caution badges and meters stay legible.
    static let caution: Color = .vkDynamic(
        light: (0.64, 0.45, 0.02, 1.0),
        dark: (0.96, 0.78, 0.24, 1.0),
        highContrastLight: (0.50, 0.34, 0.00, 1.0),
        highContrastDark: (1.00, 0.86, 0.38, 1.0)
    )

    static let success: Color = .vkDynamic(
        light: (0.10, 0.54, 0.24, 1.0),
        dark: (0.30, 0.82, 0.46, 1.0),
        highContrastLight: (0.06, 0.44, 0.18, 1.0),
        highContrastDark: (0.44, 0.90, 0.58, 1.0)
    )

    /// Adaptive warm gold for favorite star icons and swipe actions.
    static let favorite: Color = .vkDynamic(
        light: (0.78, 0.54, 0.04, 1.0),
        dark: (0.98, 0.80, 0.22, 1.0),
        highContrastLight: (0.62, 0.40, 0.00, 1.0),
        highContrastDark: (1.00, 0.86, 0.36, 1.0)
    )

    /// Distinct swipe-action tints for leading credential actions on iOS.
    static let actionPrimary: Color = .vkDynamic(
        light: (0.16, 0.42, 0.88, 1.0),
        dark: (0.36, 0.60, 0.98, 1.0),
        highContrastLight: (0.10, 0.32, 0.76, 1.0),
        highContrastDark: (0.50, 0.72, 1.00, 1.0)
    )

    static let actionSecondary: Color = .vkDynamic(
        light: (0.36, 0.32, 0.82, 1.0),
        dark: (0.56, 0.52, 0.96, 1.0),
        highContrastLight: (0.26, 0.22, 0.70, 1.0),
        highContrastDark: (0.68, 0.64, 1.00, 1.0)
    )

    /// High-contrast quiet zone for pairing QR codes so cameras scan reliably in Dark Mode.
    static let qrBackground: Color = .white
    static let qrShadow: Color = Color.black.opacity(0.08)

    /// Multicolor ring representing the `.system` accent swatch in Settings.
    static let systemAccentWheel = AngularGradient(
        colors: [.blue, .purple, .pink, .orange, .green, .blue],
        center: .center
    )

    /// Curated, deterministic badge palette (top, bottom) for credential monograms.
    private static let badgePalettes: [(Color, Color)] = [
        (Color(red: 0.25, green: 0.45, blue: 0.88), Color(red: 0.18, green: 0.34, blue: 0.74)), // Cobalt
        (Color(red: 0.12, green: 0.58, blue: 0.56), Color(red: 0.08, green: 0.44, blue: 0.44)), // Teal
        (Color(red: 0.46, green: 0.34, blue: 0.82), Color(red: 0.35, green: 0.24, blue: 0.68)), // Indigo
        (Color(red: 0.80, green: 0.36, blue: 0.32), Color(red: 0.66, green: 0.25, blue: 0.24)), // Coral
        (Color(red: 0.18, green: 0.60, blue: 0.39), Color(red: 0.12, green: 0.47, blue: 0.30)), // Emerald
        (Color(red: 0.82, green: 0.52, blue: 0.18), Color(red: 0.68, green: 0.40, blue: 0.12)), // Amber
        (Color(red: 0.73, green: 0.29, blue: 0.50), Color(red: 0.58, green: 0.21, blue: 0.40)), // Rose
        (Color(red: 0.16, green: 0.53, blue: 0.76), Color(red: 0.11, green: 0.41, blue: 0.63)), // Sky
        (Color(red: 0.38, green: 0.45, blue: 0.54), Color(red: 0.28, green: 0.34, blue: 0.43)), // Slate
        (Color(red: 0.56, green: 0.33, blue: 0.68), Color(red: 0.44, green: 0.24, blue: 0.55)), // Plum
    ]

    /// Stable FNV-1a hash so monogram colors stay identical across launches.
    static func badgeGradient(for seed: String) -> LinearGradient {
        let normalized = seed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var hash: UInt64 = 14695981039346656037
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        let pair = badgePalettes[Int(hash % UInt64(badgePalettes.count))]
        return LinearGradient(colors: [pair.0, pair.1], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

// MARK: - Scene Theming Modifier

private struct VKAccentEnvironmentKey: EnvironmentKey {
    static let defaultValue: VKAccent = .system
}

extension EnvironmentValues {
    var vkAccent: VKAccent {
        get { self[VKAccentEnvironmentKey.self] }
        set { self[VKAccentEnvironmentKey.self] = newValue }
    }
}

extension View {
    /// Applies the user's chosen accent color (or follows macOS System Accent when `.system` is active).
    public func vkThemed(_ store: VKThemeStore) -> some View {
        self
            .environment(\.vkAccent, store.accent)
            .tint(store.accent.tintColor)
    }
}
