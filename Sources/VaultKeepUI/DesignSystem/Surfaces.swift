import SwiftUI

/// Adaptive 4-state neutral surfaces (Light, Dark, High-Contrast Light, High-Contrast Dark).
/// Neutral surfaces stay slightly translucent so they pick up desktop/window tint naturally.
enum VKSurface {
    /// The tint over a window's blurred backdrop. Dense enough that text keeps its contrast over any desktop.
    static let window: Color = .vkDynamic(
        light: (0.98, 0.98, 0.985, 0.82),
        dark: (0.085, 0.085, 0.095, 0.82),
        highContrastLight: (1.00, 1.00, 1.00, 1.00),
        highContrastDark: (0.05, 0.05, 0.06, 1.00)
    )

    static let card: Color = .vkDynamic(
        light: (0.00, 0.00, 0.00, 0.028),
        dark: (1.00, 1.00, 1.00, 0.045),
        highContrastLight: (0.00, 0.00, 0.00, 0.055),
        highContrastDark: (1.00, 1.00, 1.00, 0.085)
    )

    static let subtle: Color = .vkDynamic(
        light: (0.00, 0.00, 0.00, 0.050),
        dark: (1.00, 1.00, 1.00, 0.072),
        highContrastLight: (0.00, 0.00, 0.00, 0.095),
        highContrastDark: (1.00, 1.00, 1.00, 0.125)
    )

    static let hover: Color = .vkDynamic(
        light: (0.00, 0.00, 0.00, 0.070),
        dark: (1.00, 1.00, 1.00, 0.105),
        highContrastLight: (0.00, 0.00, 0.00, 0.120),
        highContrastDark: (1.00, 1.00, 1.00, 0.160)
    )

    static let hairline: Color = .vkDynamic(
        light: (0.00, 0.00, 0.00, 0.095),
        dark: (1.00, 1.00, 1.00, 0.105),
        highContrastLight: (0.00, 0.00, 0.00, 0.240),
        highContrastDark: (1.00, 1.00, 1.00, 0.280)
    )

    /// Under a floating panel.
    static let shadow: Color = .vkDynamic(
        light: (0.00, 0.00, 0.00, 0.28),
        dark: (0.00, 0.00, 0.00, 0.28),
        highContrastLight: (0.00, 0.00, 0.00, 0.28),
        highContrastDark: (0.00, 0.00, 0.00, 0.28)
    )

    static let warningFill: Color = .vkDynamic(
        light: (0.95, 0.56, 0.06, 0.11),
        dark: (1.00, 0.65, 0.14, 0.14),
        highContrastLight: (0.90, 0.48, 0.00, 0.18),
        highContrastDark: (1.00, 0.68, 0.16, 0.22)
    )

    static let warningBorder: Color = .vkDynamic(
        light: (0.85, 0.48, 0.00, 0.30),
        dark: (1.00, 0.68, 0.18, 0.36),
        highContrastLight: (0.78, 0.42, 0.00, 0.55),
        highContrastDark: (1.00, 0.72, 0.24, 0.62)
    )
}
