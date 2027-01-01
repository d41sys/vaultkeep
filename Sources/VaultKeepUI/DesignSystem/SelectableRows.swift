#if os(macOS)
import AppKit
import SwiftUI

/// Rows that stand together, under a title or, without one, below a line.
struct VKRowSection<Item: Identifiable> {
    var title: String?
    /// At the end of the title's line, with what it does for its tooltip.
    var button: (title: String, help: String, action: () -> Void)?
    let items: [Item]
}

/// Rows with one highlight that slides to the row under the pointer, or else to the selected one. The view that owns
/// the text field moves the selection, because the field keeps the keyboard.
struct VKSelectableRows<Item: Identifiable, Row: View, Menu: View>: View {
    let sections: [VKRowSection<Item>]
    let selection: Item.ID?
    /// The rows selected together, or none while `selection` is the only one.
    var chosen: Set<Item.ID> = []
    let onSelect: (Item) -> Void
    /// Runs on a double click.
    var onOpen: ((Item) -> Void)?
    /// Receives the item and whether it is highlighted.
    @ViewBuilder let row: (Item, Bool) -> Row
    @ViewBuilder let menu: (Item) -> Menu

    @State private var hovered: Item.ID?
    /// Where the pointer rested when the keyboard moved the selection. Rows that scroll under it are not hovered.
    @State private var restingPointer: NSPoint?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var highlighted: Item.ID? { hovered ?? (chosen.isEmpty ? selection : nil) }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(sections.enumerated()), id: \.offset) { index, section in
                if let title = section.title {
                    HStack(spacing: VKSpace.xs) {
                        Text(title)
                            .lineLimit(1)
                            .accessibilityAddTraits(.isHeader)
                        if let button = section.button {
                            Spacer(minLength: 0)
                            Button(button.title, action: button.action)
                                .buttonStyle(VKTextButtonStyle())
                                .help(button.help)
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, VKSpace.inset)
                    .padding(.top, index == 0 ? 0 : VKSpace.xs)
                    .frame(height: VKLayout.sectionTitleHeight + (index == 0 ? 0 : VKSpace.xs))
                } else if index > 0 {
                    Divider().padding(VKSpace.inset)
                }
                ForEach(Array(section.items.enumerated()), id: \.element.id) { index, item in
                    button(item)
                        .background { if chosen.contains(item.id) { chosenFill(at: index, in: section.items) } }
                }
            }
        }
        .backgroundPreferenceValue(HighlightBounds.self) { anchor in
            GeometryReader { proxy in
                if let anchor {
                    let frame = proxy[anchor]
                    RoundedRectangle(cornerRadius: VKRadius.md)
                        .fill(VKSurface.hover)
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                        .animation(VKMotion.hover(reduceMotion: reduceMotion), value: highlighted)
                }
            }
        }
        .onChange(of: selection) {
            hovered = nil
            restingPointer = NSEvent.mouseLocation
        }
    }

    /// Chosen rows that touch share one shape.
    private func chosenFill(at index: Int, in items: [Item]) -> some View {
        let top = index > 0 && chosen.contains(items[index - 1].id) ? 0 : VKRadius.md
        let bottom = index + 1 < items.count && chosen.contains(items[index + 1].id) ? 0 : VKRadius.md
        return UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom, bottomTrailingRadius: bottom,
                                      topTrailingRadius: top)
            .fill(VKSurface.hover)
    }

    private func button(_ item: Item) -> some View {
        let isSelected = chosen.isEmpty ? item.id == selection : chosen.contains(item.id), isHighlighted = item.id == highlighted
        return Button { onSelect(item) } label: {
            row(item, isHighlighted)
                .fontWeight(isSelected ? .semibold : nil)
                .padding(.horizontal, VKSpace.inset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: VKLayout.rowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainRowStyle())
        .simultaneousGesture(TapGesture(count: 2).onEnded { onOpen?(item) }, isEnabled: onOpen != nil)
        .onHover { isOver in
            if !isOver {
                if hovered == item.id { hovered = nil }
            } else if NSEvent.mouseLocation != restingPointer {
                hovered = item.id
            }
        }
        .contextMenu { menu(item) }
        .anchorPreference(key: HighlightBounds.self, value: .bounds) { isHighlighted ? $0 : nil }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .id(item.id)
    }
}

/// No press effect: rows of a list do not zoom or dim.
private struct PlainRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

private struct HighlightBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

/// `VKSelectableRows` that scroll to keep the selected row in view.
struct VKSelectableList<Item: Identifiable, Row: View, Menu: View>: View {
    let rows: VKSelectableRows<Item, Row, Menu>
    /// How the rows are sorted. Another order brings the selected row into view even if it stays in its place.
    var order: AnyHashable?
    /// Whether it is a page of its own, as wide as the other pages.
    var isPage = false

    var body: some View {
        ScrollViewReader { proxy in
            Group {
                if isPage {
                    VKPageScroll { rows.padding(.horizontal, VKSpace.inset).vkPageWidth().id(Edge.top) }
                } else {
                    ScrollView { rows.id(Edge.top) }
                        .contentMargins(.horizontal, VKSpace.inset, for: .scrollContent)
                }
            }
            // Margins, not padding: a row scrolled into view keeps its distance from the edges too.
            .contentMargins(.vertical, VKSpace.inset, for: .scrollContent)
            .onChange(of: rows.selection) { showSelection(proxy) }
            // Once the rows are laid out in the new order. A row that a save or a sync moves does not scroll the list:
            // the user may be reading elsewhere in it.
            .onChange(of: order) { Task { showSelection(proxy) } }
            // A list opens at its top. Scrolling there before it is laid out hides the first rows on macOS 26.
            .onAppear { if !isFirstSelected { showSelection(proxy) } }
        }
    }

    private var isFirstSelected: Bool { rows.selection == rows.sections.first?.items.first?.id }

    private func showSelection(_ proxy: ScrollViewProxy) {
        if isFirstSelected {
            proxy.scrollTo(Edge.top, anchor: .top)
        } else if let selection = rows.selection {
            proxy.scrollTo(selection)
        }
    }
}

extension Array where Element: Hashable {
    /// What to select once `id` is gone: the one after it, or else the one before it.
    func neighbor(of id: Element) -> Element? {
        guard let index = firstIndex(of: id) else { return nil }
        return index + 1 < count ? self[index + 1] : index > 0 ? self[index - 1] : nil
    }
}

extension View {
    /// Moves a selection with the arrow keys while a text field has the keyboard. With Shift they call `extend`.
    func vkMovesSelection<ID: Hashable>(from current: ID?, in ids: [ID], extend: ((ID) -> Void)? = nil,
                                        select: @escaping (ID) -> Void) -> some View {
        onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
            guard press.modifiers.isDisjoint(with: [.command, .option, .control]) else { return .ignored }
            guard let select = press.modifiers.contains(.shift) ? extend : select else { return .ignored }
            // From something that is not in the list, either arrow goes to its start.
            let index = current.flatMap(ids.firstIndex)
            let next = index.map { press.key == .downArrow ? $0 + 1 : $0 - 1 } ?? 0
            if ids.indices.contains(next) { select(ids[next]) }
            return .handled
        }
    }
}
#endif
