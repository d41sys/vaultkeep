import SwiftUI
import VaultCore

// MARK: - Design Tokens

enum VKTheme {
    static let cardCornerRadius: CGFloat = 12
    static let smallCornerRadius: CGFloat = 8
    static let cardPadding: CGFloat = 16
    static let hairlineOpacity: Double = 0.09

    static var cardBorder: Color { Color.primary.opacity(hairlineOpacity) }
    static var cardSurface: Color { Color.primary.opacity(0.035) }
    static var subtleSurface: Color { Color.primary.opacity(0.055) }

    /// Curated, deterministic badge palette (top, bottom) for credential monograms.
    private static let badgePalettes: [(Color, Color)] = [
        (Color(red: 0.27, green: 0.45, blue: 0.88), Color(red: 0.20, green: 0.34, blue: 0.74)), // Cobalt
        (Color(red: 0.13, green: 0.58, blue: 0.56), Color(red: 0.09, green: 0.44, blue: 0.45)), // Teal
        (Color(red: 0.47, green: 0.34, blue: 0.82), Color(red: 0.36, green: 0.24, blue: 0.68)), // Indigo
        (Color(red: 0.80, green: 0.36, blue: 0.32), Color(red: 0.66, green: 0.25, blue: 0.24)), // Coral
        (Color(red: 0.19, green: 0.60, blue: 0.39), Color(red: 0.13, green: 0.47, blue: 0.30)), // Emerald
        (Color(red: 0.82, green: 0.52, blue: 0.18), Color(red: 0.68, green: 0.40, blue: 0.12)), // Amber
        (Color(red: 0.73, green: 0.29, blue: 0.50), Color(red: 0.58, green: 0.21, blue: 0.40)), // Rose
        (Color(red: 0.17, green: 0.53, blue: 0.76), Color(red: 0.12, green: 0.41, blue: 0.63)), // Sky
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

// MARK: - Card Surface

struct VKCardModifier: ViewModifier {
    var padding: CGFloat = VKTheme.cardPadding
    var cornerRadius: CGFloat = VKTheme.cardCornerRadius
    var elevated: Bool = false

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(elevated ? AnyShapeStyle(.regularMaterial) : AnyShapeStyle(VKTheme.cardSurface))
            }
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(VKTheme.cardBorder, lineWidth: 1)
            }
    }
}

extension View {
    func vkCard(padding: CGFloat = VKTheme.cardPadding,
                cornerRadius: CGFloat = VKTheme.cardCornerRadius,
                elevated: Bool = false) -> some View {
        modifier(VKCardModifier(padding: padding, cornerRadius: cornerRadius, elevated: elevated))
    }
}

// MARK: - Monogram Avatar

struct MonogramAvatar: View {
    enum Size {
        case small   // 26pt (menu bar)
        case medium  // 34pt (list rows)
        case large   // 52pt (detail header)

        var dimension: CGFloat {
            switch self {
            case .small: 26
            case .medium: 34
            case .large: 52
            }
        }

        var cornerRadius: CGFloat {
            switch self {
            case .small: 7
            case .medium: 9
            case .large: 13
            }
        }

        var fontSize: CGFloat {
            switch self {
            case .small: 12
            case .medium: 15
            case .large: 23
            }
        }
    }

    let title: String
    var seed: String?
    var size: Size = .medium

    private var initial: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "?" }
        return String(first).uppercased()
    }

    var body: some View {
        Text(initial)
            .font(.system(size: size.fontSize, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size.dimension, height: size.dimension)
            .background(
                VKTheme.badgeGradient(for: seed ?? title),
                in: RoundedRectangle(cornerRadius: size.cornerRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: size.cornerRadius, style: .continuous)
                    .strokeBorder(.white.opacity(0.16), lineWidth: 0.75)
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Shield Emblem

struct VaultShieldEmblem: View {
    var symbol: String = "lock.shield.fill"
    var size: CGFloat = 68

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.accentColor.opacity(0.12))
                .frame(width: size + 24, height: size + 24)
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color.accentColor, Color.accentColor.opacity(0.78)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: size, height: size)
                .overlay {
                    RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                        .strokeBorder(.white.opacity(0.22), lineWidth: 1)
                }
                .shadow(color: Color.accentColor.opacity(0.28), radius: 12, y: 5)
            Image(systemName: symbol)
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(.white)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Section Header

struct VKSectionHeader: View {
    let title: String
    var systemImage: String?

    var body: some View {
        HStack(spacing: 6) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .textCase(nil)
    }
}

// MARK: - Tag Pill

struct TagPill: View {
    let text: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "tag.fill")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(VKTheme.subtleSurface, in: Capsule())
        .overlay {
            Capsule().strokeBorder(VKTheme.cardBorder, lineWidth: 0.75)
        }
    }
}

// MARK: - Copy Button with Inline Feedback

/// Icon copy button that flashes a green checkmark briefly after copying.
struct CopyFeedbackButton: View {
    let label: String
    let action: () -> Void
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            action()
            copied = true
            resetTask?.cancel()
            resetTask = Task {
                try? await Task.sleep(for: .seconds(1.5))
                if !Task.isCancelled { copied = false }
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(copied ? Color.green : Color.secondary)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(copied ? "Copied \(label)" : "Copy \(label)")
        .accessibilityLabel("Copy \(label)")
    }
}

/// Labeled pill button with inline "Copied" confirmation for quick-action bars.
struct CopyActionPill: View {
    let title: String
    let systemImage: String
    let action: () -> Void
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            action()
            copied = true
            resetTask?.cancel()
            resetTask = Task {
                try? await Task.sleep(for: .seconds(1.5))
                if !Task.isCancelled { copied = false }
            }
        } label: {
            Label(copied ? "Copied" : title, systemImage: copied ? "checkmark" : systemImage)
                .font(.callout.weight(.medium))
                .foregroundStyle(copied ? Color.green : Color.primary)
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel(title)
    }
}

// MARK: - Credential Helpers

extension Credential {
    /// Primary display host for subtle secondary subtitle or domain pill.
    var primaryHost: String? {
        urls.value.lazy.compactMap { URLMatcher.site($0)?.host }.first
    }

    var avatarSeed: String {
        primaryHost ?? displayTitle
    }
}
