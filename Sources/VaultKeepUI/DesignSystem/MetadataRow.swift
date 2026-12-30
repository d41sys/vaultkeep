import SwiftUI

/// A line of details: a label, its value, and what can be done with the value at the trailing edge. On the Mac all
/// values of a page start at the same edge, however many buttons follow them. A label with a `detail` is a heading of
/// its own instead: it takes the room it needs, and what belongs to it stands at the other end.
struct VKMetadataRow<Value: View, Accessory: View>: View {
    let label: String
    var detail: String?
    @ViewBuilder let value: Value
    @ViewBuilder let accessory: Accessory

    #if os(macOS)
    private var isInColumns: Bool { detail == nil }
    #else
    /// A phone is too narrow for a column of labels.
    private let isInColumns = false
    #endif

    var body: some View {
        HStack(alignment: isInColumns ? .firstTextBaseline : .center, spacing: VKSpace.md) {
            VStack(alignment: .leading, spacing: VKSpace.hair) {
                Text(label)
                    .foregroundStyle(detail == nil ? .secondary : .primary)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            // Cut in the middle, if at all: the end of a website is what tells it apart. A column is narrow, and the
            // name of a custom field can be long.
            .lineLimit(isInColumns ? 4 : 2)
            .truncationMode(.middle)
            .frame(width: isInColumns ? VKLayout.labelWidth : nil, alignment: .leading)
            HStack(alignment: isInColumns ? .firstTextBaseline : .center, spacing: VKSpace.xxs) {
                value
                    .multilineTextAlignment(isInColumns ? .leading : .trailing)
                    .frame(maxWidth: .infinity, alignment: isInColumns ? .leading : .trailing)
                accessory
                    // Centered on the first line of the value.
                    .alignmentGuide(.firstTextBaseline) { $0.height / 2 + VKLayout.bodyBaseline }
            }
        }
        .padding(.leading, VKSpace.sm)
        .padding(.trailing, Accessory.self == EmptyView.self ? VKSpace.sm : VKSpace.inset)
        .padding(.vertical, VKSpace.inset)
        .frame(minHeight: VKLayout.metadataRowHeight)
        .vkHoverFill(cornerRadius: VKRadius.md)
    }
}

extension VKMetadataRow where Accessory == EmptyView {
    init(label: String, detail: String? = nil, @ViewBuilder value: () -> Value) {
        self.init(label: label, detail: detail, value: value, accessory: EmptyView.init)
    }
}

extension View {
    /// Keeps the lines of a page short enough that a value is still read with its label in a wide window.
    func vkPageWidth() -> some View {
        frame(maxWidth: VKLayout.pageMaxWidth).frame(maxWidth: .infinity)
    }
}

/// A page that scrolls. Its content is laid out over the whole width also when the system keeps a strip free for the
/// scroll bar, so that it stays centered and in line with what stands still above and below it.
struct VKPageScroll<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var width: CGFloat?

    var body: some View {
        ScrollView {
            content
                .frame(width: width)
                // The scroll view is told its own width: with content that is wider it never finishes its layout.
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
    }
}

/// The thin line between groups of rows, starting and ending where their text does.
struct VKRowDivider: View {
    var body: some View {
        Divider()
            .padding(.horizontal, VKSpace.sm)
            .padding(.vertical, VKSpace.inset)
    }
}
