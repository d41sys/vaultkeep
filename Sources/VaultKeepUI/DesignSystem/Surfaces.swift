import SwiftUI

/// Adaptive 4-state neutral surfaces (Light, Dark, High-Contrast Light, High-Contrast Dark).
/// Neutral surfaces stay slightly translucent so they pick up desktop/window tint naturally.
enum VKSurface {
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

    static let successFill: Color = .vkDynamic(
        light: (0.14, 0.65, 0.34, 0.12),
        dark: (0.24, 0.78, 0.44, 0.16),
        highContrastLight: (0.10, 0.58, 0.28, 0.20),
        highContrastDark: (0.28, 0.84, 0.48, 0.24)
    )
}
