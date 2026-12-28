#if os(macOS)
import SwiftUI

/// Every action for one thing, above the action bar: type to filter, arrows to move, Return to run, Escape to close.
struct VKActionPanel: View {
    let title: String
    let actions: [VKAction]
    /// Runs when the user types or moves.
    let onActivity: () -> Void
    let onClose: () -> Void
    @State private var query = ""
    @State private var selection: VKAction.ID?
    @FocusState private var isFocused: Bool

    private var matches: [VKAction] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return actions.filter { $0.isEnabled && (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)) }
    }

    private var current: VKAction? {
        let ordered = matches.grouped.flatMap(\.self)
        return ordered.first { $0.id == selection } ?? ordered.first
    }

    var body: some View {
        let groups = matches.grouped, ordered = groups.flatMap(\.self)
        let current = current
        VStack(spacing: 0) {
            Group {
                if ordered.isEmpty {
                    Text("No matching actions")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: VKLayout.rowHeight)
                } else {
                    VKSelectableRows(sections: groups.enumerated().map {
                        VKRowSection(title: $0.offset == 0 ? title : nil, items: $0.element)
                    }, selection: current?.id, onSelect: run) { action, _ in
                        row(action)
                    } menu: { _ in }
                }
            }
            .padding(VKSpace.inset)

            Divider()

            TextField("Search for actions…", text: $query)
                .accessibilityLabel("Search for actions")
                .textFieldStyle(.plain)
                .focused($isFocused)
                .padding(.horizontal, VKSpace.sm)
                .frame(height: VKLayout.metadataRowHeight)
                // `self.current`: the field may keep this closure from before the selection moved.
                .onSubmit { if let current = self.current { run(current) } }
                .vkMovesSelection(from: current?.id, in: ordered.map(\.id)) {
                    selection = $0
                    onActivity()
                }
                .onKeyPress(.escape) {
                    onClose()
                    return .handled
                }
                .onChange(of: query) {
                    selection = nil
                    onActivity()
                }
        }
        .frame(width: VKLayout.actionPanelWidth)
        .vkFloatingPanel()
        .focusedOnAppear($isFocused)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Actions for \(title)")
        .accessibilityAddTraits(.isModal)
    }

    private func row(_ action: VKAction) -> some View {
        HStack(spacing: VKSpace.xs) {
            Image(systemName: action.systemImage)
                .frame(width: VKLayout.rowIcon)
            Text(action.title)
            Spacer(minLength: VKSpace.xs)
            if let shortcut = action.shortcut {
                KeyCaps(shortcut: shortcut)
                    // As far from the end of the row as from its top and bottom.
                    .padding(.trailing, VKLayout.rowEndPadding(for: VKLayout.keyCap))
            }
        }
        .foregroundStyle(action.isDestructive ? VKTextColor.danger : Color.primary)
    }

    private func run(_ action: VKAction) {
        onClose()
        action.perform()
    }
}

private extension View {
    func vkFloatingPanel() -> some View {
        let shape = RoundedRectangle(cornerRadius: VKRadius.lg)
        return background(.regularMaterial, in: shape)
            .background(VKSurface.window, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(VKSurface.hairline, lineWidth: 1) }
            .shadow(color: VKSurface.shadow, radius: 24, y: 10)
    }
}
#endif
