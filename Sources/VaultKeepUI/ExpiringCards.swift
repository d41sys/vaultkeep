import SwiftUI
import VaultCore
import VaultPlatform

extension CardExpiry {
    /// "Ran out in August 2026", for a card that did or soon does.
    func words(on date: Date = .now, locale: Locale = .current) -> String {
        let months = months(from: date)
        switch months {
        case 0: return "Runs out this month"
        case 1: return "Runs out next month"
        default:
            let calendar = Calendar(identifier: .gregorian)
            let day = calendar.date(from: DateComponents(year: year, month: month, day: 1)) ?? date
            var style = Date.FormatStyle(locale: locale, calendar: calendar).month(.wide).year()
            style.timeZone = calendar.timeZone
            return "\(months < 0 ? "Ran" : "Runs") out in \(day.formatted(style))"
        }
    }
}

/// Beside the title of a card in a list.
struct ExpiryMark: View {
    let item: Credential

    var body: some View {
        if let expiry = item.expiryToWarnOf() {
            let words = expiry.words()
            Image(systemName: "calendar.badge.exclamationmark")
                .foregroundStyle(.orange)
                .help(words)
                .accessibilityLabel(words)
        }
    }
}

/// Above the list of cards: how many ran out or soon do, until the user puts it away. A new date brings it back.
struct ExpiringCardsLine: View {
    let model: AppModel
    let status: VKStatus
    /// Shows only these cards.
    let onShow: () -> Void
    /// The defaults are not observed.
    @State private var changes = 0

    var body: some View {
        let _ = changes
        let cards = model.items.filter { $0.expiryToWarnOf() != nil && !model.defaults.isPutAway($0) }
        if !cards.isEmpty {
            HStack(spacing: VKSpace.xxs) {
                Button(action: onShow) {
                    HStack(spacing: VKSpace.xs) {
                        Image(systemName: "calendar.badge.exclamationmark")
                            .foregroundStyle(.orange)
                            .frame(width: VKLayout.rowIcon, height: VKLayout.rowIcon)
                            .accessibilityHidden(true)
                        Text(Self.title(for: cards))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, VKSpace.inset)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Show only these cards")
                VKIconButton(title: "Hide until the date changes", systemImage: "xmark") { putAway(cards) }
                    .padding(.trailing, VKSpace.xxs)
            }
            .frame(minHeight: VKLayout.rowHeight)
            .fixedSize(horizontal: false, vertical: true)
            .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.md))
        }
    }

    private func putAway(_ cards: [Credential]) {
        model.session.noteActivity()
        model.defaults.putAway(cards, of: model.items)
        changes += 1
        status.show("Hidden until the date changes") {
            model.defaults.takeBack(cards)
            changes += 1
        }
    }

    static func title(for cards: [Credential], on date: Date = .now) -> String {
        let warnings = cards.compactMap { $0.expiryToWarnOf(on: date)?.warning(on: date) }
        let out = warnings.count { $0 == .ranOut }, soon = warnings.count - out
        func counted(_ count: Int) -> String { count == 1 ? "1 card" : "\(count) cards" }
        let runs = soon == 1 ? "runs out soon" : "run out soon"
        if out == 0 { return "\(counted(soon)) \(runs)" }
        return soon == 0 ? "\(counted(out)) ran out" : "\(counted(out)) ran out, \(soon) \(runs)"
    }
}
