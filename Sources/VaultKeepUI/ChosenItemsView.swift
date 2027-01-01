#if os(macOS)
import SwiftUI
import VaultCore

/// The detail side while several items are selected: how many, and what can be done with all of them.
struct ChosenItemsView: View {
    let items: [Credential]
    let actions: [VKAction]
    let isTagFocused: FocusState<Bool>.Binding
    let onActivity: () -> Void
    let onAddTag: (String) -> Void
    let onRemoveTag: (String) -> Void
    let onLeave: () -> Void
    @State private var newTag = ""

    /// "3 logins, 1 card"
    static func kinds(of items: [Credential]) -> String {
        ItemKind.allCases.compactMap { kind in
            let count = items.count { $0.kind == kind }
            return count == 0 ? nil : "\(count) \(kind.name)\(count == 1 ? "" : "s")"
        }.joined(separator: ", ")
    }

    /// Every tag that any of them has.
    static func tags(of items: [Credential]) -> [String] {
        Set(items.flatMap(\.tags.value)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var body: some View {
        let size = MonogramAvatar.Size.large.dimension
        VKPageScroll {
            VStack(alignment: .leading, spacing: 0) {
                VKTitleRow(pictureSize: size) {
                    Image(systemName: "square.stack")
                        .font(.title2)
                        .foregroundStyle(.tint)
                        .frame(width: size, height: size)
                        .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.md))
                        .accessibilityHidden(true)
                } words: {
                    Text("\(items.count) items selected")
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(Self.kinds(of: items))
                        .foregroundStyle(.secondary)
                } buttons: {}
                    .padding(VKSpace.sm)
                VKButtonRow { fillsWidth in
                    ForEach(actions) { action in
                        Button(action.title, systemImage: action.systemImage,
                               role: action.isDestructive ? .destructive : nil, action: action.perform)
                            .buttonStyle(.vk(isPrimary: false, fillsWidth: fillsWidth))
                            .help(action.shortcut.map { "\(action.title) (\($0.keyNames.joined()))" } ?? action.title)
                    }
                }
                .padding(.horizontal, VKSpace.sm)
                .padding(.bottom, VKSpace.sm)
                VKRowDivider()
                VKMetadataRow(label: "Tags") {
                    VStack(alignment: .leading, spacing: VKSpace.xs) {
                        TagEditor(tags: Self.tags(of: items), newTag: $newTag, onAdd: onAddTag, onRemove: onRemoveTag)
                            .focused(isTagFocused)
                            .onKeyPress(.escape) {
                                newTag = ""
                                onLeave()
                                return .handled
                            }
                    }
                }
            }
            .padding(VKSpace.inset)
            .vkPageWidth()
        }
        .onChange(of: newTag, onActivity)
    }
}
#endif
