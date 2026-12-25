import SwiftUI
import VaultCore

// MARK: - Card Surface

struct VKCardModifier: ViewModifier {
    var padding: CGFloat = VKSpace.md
    var cornerRadius: CGFloat = VKRadius.md
    var elevated: Bool = false

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(elevated ? AnyShapeStyle(.regularMaterial) : AnyShapeStyle(VKSurface.card))
            }
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(VKSurface.hairline, lineWidth: 1)
            }
    }
}

extension View {
    func vkCard(padding: CGFloat = VKSpace.md,
                cornerRadius: CGFloat = VKRadius.md,
                elevated: Bool = false) -> some View {
        modifier(VKCardModifier(padding: padding, cornerRadius: cornerRadius, elevated: elevated))
    }
}

// MARK: - Warning Surface and Notice

extension View {
    /// The amber surface for something the user should act on.
    func vkWarningSurface() -> some View {
        padding(VKSpace.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.row))
            .overlay {
                RoundedRectangle(cornerRadius: VKRadius.row)
                    .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
            }
    }
}

/// A warning that stays until its cause is gone or the user acts on it.
struct VKNotice: View {
    let title: String
    let message: String
    let actionTitle: String
    /// Puts the action below the text, for narrow places.
    var isCompact = false
    let action: () -> Void

    var body: some View {
        let layout = isCompact ? AnyLayout(VStackLayout(alignment: .leading, spacing: VKSpace.sm))
                               : AnyLayout(HStackLayout(spacing: VKSpace.sm))
        HStack(alignment: .firstTextBaseline, spacing: VKSpace.xs) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            layout {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text(title)
                        .font(.headline)
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
                    .fixedSize()
            }
        }
        .vkWarningSurface()
        .transition(.opacity)
        .onAppear { AccessibilityNotification.Announcement(title).post() }
    }
}

// MARK: - Hover Surface

struct VKHoverFillModifier: ViewModifier {
    var cornerRadius: CGFloat = VKRadius.sm
    var isInteractive: Bool = true
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .background {
                if isInteractive && isHovered {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(VKSurface.hover)
                }
            }
            .animation(VKMotion.hover(reduceMotion: reduceMotion), value: isHovered)
            .onHover { hovering in
                isHovered = hovering
            }
    }
}

extension View {
    func vkHoverFill(cornerRadius: CGFloat = VKRadius.sm, isInteractive: Bool = true) -> some View {
        modifier(VKHoverFillModifier(cornerRadius: cornerRadius, isInteractive: isInteractive))
    }
}

// MARK: - Monogram Avatar

struct MonogramAvatar: View {
    enum Size {
        case small   // 26 pt (menu bar)
        case medium  // 34 pt (list rows)
        case large   // 50 pt (detail header)

        var dimension: CGFloat {
            switch self {
            case .small: 26
            case .medium: 34
            case .large: 50
            }
        }

        var cornerRadius: CGFloat {
            switch self {
            case .small: VKRadius.xs
            case .medium: VKRadius.sm
            case .large: VKRadius.md
            }
        }

        var fontSize: CGFloat {
            switch self {
            case .small: 12
            case .medium: 15
            case .large: 22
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
                VKPalette.badgeGradient(for: seed ?? title),
                in: RoundedRectangle(cornerRadius: size.cornerRadius)
            )
            .overlay {
                RoundedRectangle(cornerRadius: size.cornerRadius)
                    .strokeBorder(.white.opacity(0.18), lineWidth: 0.75)
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Shield Emblem

struct VaultShieldEmblem: View {
    var symbol: String = "lock.shield.fill"
    var size: CGFloat = 64
    @Environment(\.vkAccent) private var accent
    #if os(macOS)
    @Environment(\.appearsActive) private var appearsActive
    #endif

    private var isWindowActive: Bool {
        #if os(macOS)
        appearsActive
        #else
        true
        #endif
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(accent.swatchColor.opacity(isWindowActive ? 0.13 : 0.06))
                .frame(width: size + VKSpace.xl, height: size + VKSpace.xl)
            RoundedRectangle(cornerRadius: size * 0.28)
                .fill(
                    LinearGradient(
                        colors: [
                            accent.swatchColor.opacity(isWindowActive ? 1.0 : 0.55),
                            accent.swatchColor.opacity(isWindowActive ? 0.78 : 0.45),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: size, height: size)
                .overlay {
                    RoundedRectangle(cornerRadius: size * 0.28)
                        .strokeBorder(.white.opacity(0.22), lineWidth: 1)
                }
                .shadow(color: accent.swatchColor.opacity(isWindowActive ? 0.26 : 0.08), radius: 12, y: 5)
            Image(systemName: symbol)
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(accent.onAccentColor)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Section Header

struct VKSectionHeader: View {
    let title: String
    var systemImage: String?

    var body: some View {
        Group {
            if let systemImage {
                Label(title, systemImage: systemImage)
            } else {
                Text(title)
            }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.secondary)
        .textCase(nil)
    }
}

// MARK: - Tag Pill

struct TagPill: View {
    let text: String
    var systemImage = "tag.fill"

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, VKSpace.sm - 2)
            .padding(.vertical, VKSpace.xxs)
            .background(VKSurface.subtle, in: Capsule())
            .overlay {
                Capsule().strokeBorder(VKSurface.hairline, lineWidth: 0.75)
            }
    }
}

// MARK: - Experimental Label

/// Marks a surface that this release does not test end to end or promise to work.
struct ExperimentalPill: View {
    var body: some View {
        Text("Experimental")
            .font(.caption.weight(.medium))
            .foregroundStyle(.primary)
            .textCase(nil)
            .padding(.horizontal, VKSpace.xs)
            .padding(.vertical, VKSpace.xxs)
            .background(VKSurface.warningFill, in: Capsule())
            .overlay {
                Capsule().strokeBorder(VKSurface.warningBorder, lineWidth: 0.75)
            }
            .help("VaultKeep does not test this end to end yet, so it may not work.")
    }
}

// MARK: - Copy Controls with Inline Feedback

/// Icon copy button with 28x28 pt Mac hit area, hover fill, and brief green checkmark feedback.
struct CopyFeedbackButton: View {
    let label: String
    /// Copies, and says whether that worked.
    let action: () -> Bool
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            performCopy()
        } label: {
            Label(copied ? "Copied \(label)" : "Copy \(label)",
                  systemImage: copied ? "checkmark" : "document.on.document")
                .labelStyle(.iconOnly)
                .font(.callout)
                .foregroundStyle(copied ? Color.green : Color.secondary)
                .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .vkHoverFill(cornerRadius: VKRadius.xs)
        .help(copied ? "Copied \(label)" : "Copy \(label)")
        .accessibilityLabel("Copy \(label)")
    }

    private func performCopy() {
        guard action() else {
            // The clipboard was emptied for the new value, so an earlier "Copied" is no longer true either.
            resetTask?.cancel()
            copied = false
            return
        }
        withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
            copied = true
        }
        resetTask?.cancel()
        resetTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled {
                withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                    copied = false
                }
            }
        }
    }
}

/// Labeled quick-action button with inline "Copied" confirmation.
struct CopyActionPill: View {
    let title: String
    let systemImage: String
    let action: () -> Bool
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            performCopy()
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

    private func performCopy() {
        guard action() else {
            // The clipboard was emptied for the new value, so an earlier "Copied" is no longer true either.
            resetTask?.cancel()
            copied = false
            return
        }
        withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
            copied = true
        }
        resetTask?.cancel()
        resetTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled {
                withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                    copied = false
                }
            }
        }
    }
}

// MARK: - Credential Helpers

extension Credential {
    /// Primary display host for subtle secondary subtitle or domain link.
    var primaryHost: String? {
        urls.value.lazy.compactMap { URLMatcher.site($0)?.host }.first
    }

    var avatarSeed: String {
        primaryHost ?? displayTitle
    }
}
