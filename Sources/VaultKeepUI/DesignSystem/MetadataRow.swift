import SwiftUI

/// A line of details: a quiet label, the value at the other end, and what can be done with the value.
struct VKMetadataRow<Value: View, Accessory: View>: View {
    let label: String
    var detail: String?
    @ViewBuilder let value: Value
    @ViewBuilder let accessory: Accessory

    var body: some View {
        HStack(spacing: VKSpace.md) {
            VStack(alignment: .leading, spacing: VKSpace.hair) {
                Text(label)
                    .foregroundStyle(detail == nil ? .secondary : .primary)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            // Two lines before it is cut, and then in the middle: the end of a website is what tells it apart.
            .lineLimit(2)
            .truncationMode(.middle)
            HStack(spacing: VKSpace.xxs) {
                value
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                accessory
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

/// The thin line between groups of rows, starting and ending where their text does.
struct VKRowDivider: View {
    var body: some View {
        Divider()
            .padding(.horizontal, VKSpace.sm)
            .padding(.vertical, VKSpace.inset)
    }
}
