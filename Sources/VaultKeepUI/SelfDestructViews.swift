import SwiftUI
import VaultCore

// MARK: - List Row Badge

/// Compact pill displayed in credential list rows when an expiration or burn-after-read policy is active.
struct SelfDestructBadge: View {
    let policy: SelfDestructPolicy

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let now = context.date
            let presentation = badgePresentation(at: now)
            HStack(spacing: VKSpace.xxs) {
                Image(systemName: presentation.symbol)
                    .font(.caption2.weight(.semibold))
                Text(presentation.text)
                    .font(.caption2.monospacedDigit().weight(.medium))
            }
            .foregroundStyle(presentation.isUrgent ? .primary : .secondary)
            .padding(.horizontal, VKSpace.xs)
            .padding(.vertical, VKSpace.xxs / 2)
            .background(presentation.isUrgent ? VKSurface.warningFill : VKSurface.subtle, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(presentation.isUrgent ? VKSurface.warningBorder : VKSurface.hairline, lineWidth: 0.75)
            }
            .help(presentation.helpText)
            .accessibilityLabel(presentation.helpText)
        }
    }

    private struct Presentation {
        let symbol: String
        let text: String
        let helpText: String
        let isUrgent: Bool
    }

    private func badgePresentation(at now: Date) -> Presentation {
        if policy.isExpired(at: now) {
            return Presentation(
                symbol: "hourglass.bottomhalf.filled",
                text: "Expired",
                helpText: "Expired login",
                isUrgent: true
            )
        }
        if let remaining = policy.remainingReveals {
            let suffix = remaining == 1 ? "1 view left before permanent wipe" : "\(remaining) views left before permanent wipe"
            return Presentation(
                symbol: "flame.fill",
                text: "\(remaining)×",
                helpText: "Burn after read: \(suffix)",
                isUrgent: true
            )
        }
        if let seconds = policy.timeRemaining(at: now) {
            let label = SelfDestructEvaluator.compactCountdown(seconds: seconds)
            let soon = policy.isExpiringSoon(at: now)
            return Presentation(
                symbol: "hourglass",
                text: label,
                helpText: "Expires in \(label)",
                isUrgent: soon
            )
        }
        return Presentation(
            symbol: "flame",
            text: "Policy",
            helpText: "Self-destruct policy active",
            isUrgent: false
        )
    }
}

// MARK: - Detail View Banner

/// Status banner shown above the credentials card in `CredentialDetailView` when a self-destruct policy exists.
struct SelfDestructDetailBanner: View {
    let policy: SelfDestructPolicy
    var onPurgeNow: (() -> Void)?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = context.date
            let expired = policy.isExpired(at: now)
            let urgent = expired || policy.isBurnAfterRead || policy.isExpiringSoon(at: now)

            VStack(alignment: .leading, spacing: VKSpace.xs) {
                HStack(alignment: .center, spacing: VKSpace.xs) {
                    Image(systemName: bannerSymbol(expired: expired))
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(bannerTitle(at: now, expired: expired))
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: VKSpace.xs)
                    if expired, let onPurgeNow {
                        Button("Purge Now", role: .destructive, action: onPurgeNow)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }

                if let remaining = policy.remainingReveals {
                    Text(
                        remaining == 1
                            ? "1 view remaining. Revealing or copying any secret will permanently delete and wipe this login across all devices."
                            : "\(remaining) views remaining. Each secret reveal or copy consumes 1 view until the login is permanently wiped."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                if let expiresAt = policy.expiresAt {
                    let formatted = expiresAt.formatted(date: .abbreviated, time: .shortened)
                    if expired {
                        Text(
                            policy.autoPurgeOnExpiry
                                ? "Expired on \(formatted). Scheduled for automatic purge."
                                : "Expired on \(formatted). Manual purge is required to remove it."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    } else if let seconds = policy.timeRemaining(at: now) {
                        let countdown = SelfDestructEvaluator.compactCountdown(seconds: seconds)
                        let behavior = policy.autoPurgeOnExpiry ? "Auto-purges on expiry." : "Notifies on expiry."
                        Text("Expires in \(countdown) (\(formatted)). \(behavior)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(VKSpace.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(urgent ? VKSurface.warningFill : VKSurface.subtle,
                        in: RoundedRectangle(cornerRadius: VKRadius.row))
            .overlay {
                RoundedRectangle(cornerRadius: VKRadius.row)
                    .strokeBorder(urgent ? VKSurface.warningBorder : VKSurface.hairline, lineWidth: 1)
            }
        }
    }

    private func bannerSymbol(expired: Bool) -> String {
        if expired { return "hourglass.bottomhalf.filled" }
        if policy.isBurnAfterRead { return "flame.fill" }
        return "hourglass"
    }

    private func bannerTitle(at now: Date, expired: Bool) -> String {
        if expired { return "Expired Login" }
        if let remaining = policy.remainingReveals {
            return remaining == 1 ? "Burn After Read — Final View" : "Burn After Read (\(remaining) Views Left)"
        }
        if let seconds = policy.timeRemaining(at: now) {
            return "Expires in \(SelfDestructEvaluator.compactCountdown(seconds: seconds))"
        }
        return "Self-Destruct Policy"
    }
}

// MARK: - Editor Section Controls (100% Cross-Platform)

/// Cross-platform editor controls for expiration and burn-after-read settings.
/// Reads and writes directly to `customFields` via `SelfDestructPolicy.read` and `SelfDestructPolicy.apply`.
struct SelfDestructEditorCard: View {
    @Binding var customFields: [CustomField]

    private enum ExpiryPreset: String, CaseIterable, Identifiable {
        case oneHour = "1h"
        case oneDay = "24h"
        case sevenDays = "7d"
        case thirtyDays = "30d"

        var id: String { rawValue }

        var interval: TimeInterval {
            switch self {
            case .oneHour: 3_600
            case .oneDay: 86_400
            case .sevenDays: 7 * 86_400
            case .thirtyDays: 30 * 86_400
            }
        }
    }

    private var policy: SelfDestructPolicy? {
        SelfDestructPolicy.read(from: customFields)
    }

    private var expiryEnabledBinding: Binding<Bool> {
        Binding(
            get: { policy?.expiresAtSeconds != nil },
            set: { enabled in
                updatePolicy { next in
                    if enabled {
                        let target = Date().addingTimeInterval(ExpiryPreset.oneDay.interval)
                        next.expiresAtSeconds = max(1, Int64(target.timeIntervalSince1970))
                    } else {
                        next.expiresAtSeconds = nil
                    }
                }
            }
        )
    }

    private var expiryDateBinding: Binding<Date> {
        Binding(
            get: { policy?.expiresAt ?? Date().addingTimeInterval(ExpiryPreset.oneDay.interval) },
            set: { date in
                updatePolicy { next in
                    next.expiresAtSeconds = max(1, Int64(date.timeIntervalSince1970))
                }
            }
        )
    }

    private var autoPurgeBinding: Binding<Bool> {
        Binding(
            get: { policy?.autoPurgeOnExpiry ?? true },
            set: { value in
                updatePolicy { next in
                    next.autoPurgeOnExpiry = value
                }
            }
        )
    }

    private var burnEnabledBinding: Binding<Bool> {
        Binding(
            get: { policy?.remainingReveals != nil },
            set: { enabled in
                updatePolicy { next in
                    next.remainingReveals = enabled ? 1 : nil
                }
            }
        )
    }

    private var revealCountBinding: Binding<Int> {
        Binding(
            get: { policy?.remainingReveals ?? 1 },
            set: { count in
                let clamped = min(max(count, 1), SelfDestructPolicy.maxRevealLimit)
                updatePolicy { next in
                    next.remainingReveals = clamped
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            Toggle("Set expiration", isOn: expiryEnabledBinding)

            if policy?.expiresAtSeconds != nil {
                VStack(alignment: .leading, spacing: VKSpace.xs) {
                    HStack(spacing: VKSpace.xs) {
                        ForEach(ExpiryPreset.allCases) { preset in
                            Button(preset.rawValue) {
                                let target = Date().addingTimeInterval(preset.interval)
                                updatePolicy { next in
                                    next.expiresAtSeconds = max(1, Int64(target.timeIntervalSince1970))
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    DatePicker(
                        "Expires at",
                        selection: expiryDateBinding,
                        displayedComponents: [.date, .hourAndMinute]
                    )

                    Toggle("Auto-purge when expired", isOn: autoPurgeBinding)

                    Text(
                        (policy?.autoPurgeOnExpiry ?? true)
                            ? "Automatically deletes and wipes this login once expired while VaultKeep is unlocked."
                            : "Flags this login as expired until you choose to purge it manually."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(.leading, VKSpace.sm)
            }

            Divider()

            Toggle("Burn after read", isOn: burnEnabledBinding)

            if let remaining = policy?.remainingReveals {
                VStack(alignment: .leading, spacing: VKSpace.xs) {
                    Stepper(
                        remaining == 1 ? "Views allowed: 1" : "Views allowed: \(remaining)",
                        value: revealCountBinding,
                        in: 1...SelfDestructPolicy.maxRevealLimit
                    )
                    Text("Secrets stay hidden until confirmed. After the final view or copy, this login is permanently wiped and synced as deleted.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, VKSpace.sm)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func updatePolicy(_ mutate: (inout SelfDestructPolicy) -> Void) {
        var next = policy ?? SelfDestructPolicy()
        mutate(&next)
        customFields = SelfDestructPolicy.apply(next.isEmpty ? nil : next, to: customFields)
    }
}

// MARK: - Expired Manual-Purge Banner

/// Banner shown in the vault list when manual-expiry logins await user purge.
struct ExpiredItemsBanner: View {
    let count: Int
    let onPurge: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: VKSpace.sm) {
            Image(systemName: "hourglass.bottomhalf.filled")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.primary)

            VStack(alignment: .leading, spacing: VKSpace.xxs / 2) {
                Text("\(count) expired \(count == 1 ? "login" : "logins")")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                Text("Review or permanently purge expired items.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: VKSpace.xs)

            Button("Purge Expired", role: .destructive, action: onPurge)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(VKSpace.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.row))
        .overlay {
            RoundedRectangle(cornerRadius: VKRadius.row)
                .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
        }
    }
}

// MARK: - Foreground Auto-Purge Toast

/// Dismissible notification strip shown after expired auto-purge credentials are deleted.
struct AutoPurgeToastBanner: View {
    let count: Int
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: VKSpace.xs) {
            Image(systemName: "flame")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text("\(count) expired \(count == 1 ? "login" : "logins") automatically purged.")
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Dismiss notification", systemImage: "xmark") {
                onDismiss()
            }
            .labelStyle(.iconOnly)
            .font(.caption)
            .foregroundStyle(.secondary)
            .buttonStyle(.borderless)
            .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
            .contentShape(Rectangle())
            .vkHoverFill(cornerRadius: VKRadius.xs)
            .help("Dismiss notification")
        }
        .padding(.horizontal, VKSpace.sm)
        .padding(.vertical, VKSpace.xs)
        .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.row))
        .overlay {
            RoundedRectangle(cornerRadius: VKRadius.row)
                .strokeBorder(VKSurface.hairline, lineWidth: 1)
        }
    }
}

// MARK: - Final Burned Secret Banner

/// Held in the parent split view so the final revealed secret remains readable even after
/// burning permanently deletes the credential and unmounts `CredentialDetailView`.
struct BurnedSecretBanner: View {
    let title: String
    let secret: String
    let onCopy: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.md) {
            HStack(alignment: .center, spacing: VKSpace.sm) {
                Image(systemName: "flame.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                VStack(alignment: .leading, spacing: VKSpace.xxs / 2) {
                    Text("Final View — Login Burned")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text(title)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Text("This login has been permanently deleted and wiped from your vault and synced devices. This secret will be cleared as soon as you dismiss this banner, select another login, or lock the vault.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Text(secret)
                .font(.body.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(VKSpace.sm)
                .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                .overlay {
                    RoundedRectangle(cornerRadius: VKRadius.sm)
                        .strokeBorder(VKSurface.hairline, lineWidth: 1)
                }

            HStack(spacing: VKSpace.sm) {
                CopyActionPill(title: "Copy Secret", systemImage: "document.on.document", action: onCopy)
                Spacer(minLength: VKSpace.xs)
                Button("Dismiss & Clear", role: .destructive, action: onDismiss)
                    .buttonStyle(.bordered)
            }
        }
        .padding(VKSpace.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.md))
        .overlay {
            RoundedRectangle(cornerRadius: VKRadius.md)
                .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
        }
    }
}
