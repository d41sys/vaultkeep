import SwiftUI
import VaultCore

// MARK: - Card Surface

extension View {
    /// A framed group of fields. Its corners are concentric with theirs.
    func vkCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: VKRadius.xl)
        return padding(VKSpace.sm)
            .background(VKSurface.card, in: shape)
            .overlay { shape.strokeBorder(VKSurface.hairline, lineWidth: 1) }
    }
}

// MARK: - Form Footer

extension View {
    /// For whatever stands in the footer of a form section: small gray text that starts where the text of the rows does.
    /// A Mac app built with the macOS 26 SDK gets that by itself. With the next one a footer looks like the text of a
    /// row, ends at the trailing edge and starts outside the rows. In a sheet that form also puts the parts of a footer
    /// side by side, and overrules an alignment that is set outside a stack.
    func vkFooter() -> some View {
        Group(subviews: self) { parts in
            // An empty stack would still take the room of a footer.
            if !parts.isEmpty {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    parts.multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                #if os(macOS)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.leading, VKLayout.footerInset)
                #endif
            }
        }
    }
}

// MARK: - Warning Surface and Notice

private extension View {
    /// The amber surface for something the user should act on.
    func vkWarningSurface() -> some View {
        let shape = RoundedRectangle(cornerRadius: VKRadius.xl)
        return padding(VKSpace.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VKSurface.warningFill, in: shape)
            .overlay { shape.strokeBorder(VKSurface.warningBorder, lineWidth: 1) }
    }
}

/// Something the user waits for, on one line like the message that may take its place.
struct VKProgressLine: View {
    let title: String

    var body: some View {
        HStack(spacing: VKSpace.xs) {
            ProgressView().controlSize(.small)
            Text(title)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A warning that stays until its cause is gone or the user acts on it.
struct VKNotice: View {
    let title: String
    let message: String
    let actionTitle: String
    /// Puts the action below the text, for narrow places.
    var isCompact = false
    /// A second button, for an offer that can be turned down.
    var declineTitle: String?
    var decline: () -> Void = {}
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
                VKButtonRow { fillsWidth in
                    Group {
                        if let declineTitle {
                            Button(declineTitle, action: decline)
                        }
                        Button(actionTitle, action: action)
                    }
                    .buttonStyle(.vk(isPrimary: false, fillsWidth: fillsWidth))
                }
                .fixedSize(horizontal: !isCompact, vertical: true)
            }
        }
        .vkWarningSurface()
        .transition(.opacity)
        .onAppear { announce(title) }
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
        case small   // 24 pt (one-line rows)
        case medium  // 36 pt (beside a field or two lines)
        case large   // 48 pt (detail header)

        var dimension: CGFloat {
            switch self {
            case .small: VKLayout.rowIcon
            case .medium: 36
            case .large: 48
            }
        }

        var cornerRadius: CGFloat {
            switch self {
            case .small: VKRadius.xs
            case .medium: VKRadius.field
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
    /// Stands in for the first letter of the title.
    var systemImage: String?
    var size: Size = .medium

    private var initial: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "?" }
        return String(first).uppercased()
    }

    var body: some View {
        Group {
            if let systemImage { Image(systemName: systemImage) } else { Text(initial) }
        }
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

// MARK: - Title Row

/// What something is: its picture, its name and maybe a line under it, and maybe buttons at the end. The picture and the
/// buttons stay in place however many lines the name takes; only words that are lower than the picture are centered on it.
struct VKTitleRow<Picture: View, Words: View, Buttons: View>: View {
    let pictureSize: CGFloat
    @ViewBuilder let picture: Picture
    @ViewBuilder let words: Words
    @ViewBuilder let buttons: Buttons

    var body: some View {
        HStack(alignment: .top, spacing: VKSpace.sm) {
            picture
            VStack(alignment: .leading, spacing: VKSpace.hair) { words }
                .frame(maxWidth: .infinity, minHeight: pictureSize, alignment: .leading)
            buttons
                .frame(minHeight: pictureSize)
        }
    }
}

extension VKTitleRow where Buttons == EmptyView {
    init(pictureSize: CGFloat, @ViewBuilder picture: () -> Picture, @ViewBuilder words: () -> Words) {
        self.init(pictureSize: pictureSize, picture: picture, words: words) { EmptyView() }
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

// MARK: - Message

/// What a page or column says when it has nothing to show, or stands for something that opens elsewhere.
struct VKMessage: View {
    let title: String
    let message: String
    let systemImage: String

    var body: some View {
        VStack(spacing: VKSpace.sm) {
            Image(systemName: systemImage)
                .font(.title)
                .foregroundStyle(.tint)
                .frame(width: 56, height: 56)
                .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.lg))
                .accessibilityHidden(true)
            VStack(spacing: VKSpace.xxs) {
                Text(title)
                    .font(.title3.weight(.semibold))
                Text(message)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 300)
        }
        .padding(VKSpace.xl)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Tag Pill

struct TagPill: View {
    let text: String
    var systemImage = "tag.fill"

    var body: some View {
        // Not a Label: a form gives one's icon a column of its own, far from the words.
        HStack(spacing: VKSpace.xxs) {
            Image(systemName: systemImage)
                .accessibilityHidden(true)
            Text(text)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, VKSpace.sm - 2)
        .padding(.vertical, VKSpace.xxs)
        .background(VKSurface.subtle, in: Capsule())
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
        VKIconButton(title: copied ? "Copied \(label)" : "Copy \(label)",
                     systemImage: copied ? "checkmark" : "document.on.document",
                     tint: copied ? .green : .secondary, action: performCopy)
            .contentTransition(.symbolEffect(.replace))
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

// MARK: - Credential Helpers

extension CredentialDraft {
    /// The seed the saved login will have, so that its monogram has one color everywhere.
    func avatarSeed(title: String) -> String {
        urls.lazy.compactMap { URLMatcher.site($0)?.host }.first ?? title
    }
}

extension Credential {
    /// Primary display host for subtle secondary subtitle or domain link.
    var primaryHost: String? {
        urls.value.lazy.compactMap { URLMatcher.site($0)?.host }.first
    }

    var avatarSeed: String {
        primaryHost ?? displayTitle
    }
}
