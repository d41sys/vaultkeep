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

/// What a row, a title or a line is called in the list. To scroll to an item, use `.item`: a lazy list does not know
/// what is inside rows that it has not made yet.
enum VKRowID<ItemID: Hashable>: Hashable { case header(Int), item(ItemID) }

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

    /// What stands below one another. One `ForEach` has all of it: with one for each section, a lazy stack goes on
    /// showing a row that moved to another section as it was before, with the highlight on it.
    private struct Entry: Identifiable {
        enum Content { case title(String, of: VKRowSection<Item>, isFirst: Bool), line, item(Item, index: Int, of: [Item]) }
        let id: VKRowID<Item.ID>
        let content: Content
    }

    private var entries: [Entry] {
        sections.enumerated().flatMap { number, section in
            let header: [Entry] = if let title = section.title {
                [Entry(id: .header(number), content: .title(title, of: section, isFirst: number == 0))]
            } else if number > 0 {
                [Entry(id: .header(number), content: .line)]
            } else {
                []
            }
            return header + section.items.enumerated().map { index, item in
                Entry(id: .item(item.id), content: .item(item, index: index, of: section.items))
            }
        }
    }

    private var highlighted: Item.ID? { hovered ?? (chosen.isEmpty ? selection : nil) }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(entries) { entry in
                // One view for each, whatever it is: the stack then finds a row far down without making those above it.
                VStack(alignment: .leading, spacing: 0) { view(of: entry) }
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

    @ViewBuilder private func view(of entry: Entry) -> some View {
        switch entry.content {
        case .title(let title, let section, let isFirst):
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
            .padding(.top, isFirst ? 0 : VKSpace.xs)
            .frame(height: VKLayout.sectionTitleHeight + (isFirst ? 0 : VKSpace.xs))
        case .line:
            Divider().padding(VKSpace.inset)
        case .item(let item, let index, let items):
            button(item)
                .background { if chosen.contains(item.id) { chosenFill(at: index, in: items) } }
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
            .onChange(of: rows.selection) { proxy.show(rows.selection, in: rows.sections) }
            // Once the rows are laid out in the new order. A row that a save or a sync moves does not scroll the list:
            // the user may be reading elsewhere in it.
            .onChange(of: order) { Task { proxy.show(rows.selection, in: rows.sections) } }
            // A list opens at its top. Scrolling there before it is laid out hides the first rows on macOS 26.
            .onAppear { if !rows.sections.startsWith(rows.selection) { proxy.show(rows.selection, in: rows.sections) } }
        }
    }
}

extension ScrollViewProxy {
    /// Brings the selected row of `VKSelectableRows` into view. With the first one, all that stands above it comes too:
    /// the view that scrolls calls that `Edge.top`.
    func show<Item>(_ selection: Item.ID?, in sections: [VKRowSection<Item>]) {
        if sections.startsWith(selection) {
            scrollTo(Edge.top, anchor: .top)
        } else if let selection {
            scrollTo(VKRowID.item(selection))
        }
    }
}

private extension Array {
    func startsWith<Item>(_ selection: Item.ID?) -> Bool where Element == VKRowSection<Item> {
        selection == first?.items.first?.id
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
