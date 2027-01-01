#if os(macOS)
import SwiftUI
import VaultCore

/// A value that items do not all have alike, as they have it, in their order.
struct ComparedValue: Identifiable, Equatable {
    let id: Int
    let label: String
    let isSecret: Bool
    let values: [String]

    /// The values in which `items` differ. Two fields of an item with one name are compared in their order.
    static func differences(between items: [CredentialDraft]) -> [ComparedValue] {
        var rows: [ComparedValue] = []
        func add(_ label: String, isSecret: Bool = false, _ value: (CredentialDraft) -> String) {
            let values = items.map(value)
            if !values.dropFirst().allSatisfy({ $0.hasSameBytes(as: values[0]) }) {
                rows.append(ComparedValue(id: rows.count, label: label, isSecret: isSecret, values: values))
            }
        }
        func yes(_ value: Bool) -> String { value ? "Yes" : "No" }
        add("Title", \.title)
        add("Username", \.username)
        add("Password", isSecret: true, \.password)
        add("Websites") { $0.urls.joined(separator: "\n") }
        add("Name on card", \.card.holder)
        add("Card number", isSecret: true, \.card.number)
        add("Expiry date", \.card.expiry)
        add("Security code", isSecret: true, \.card.code)
        add("PIN", isSecret: true, \.card.pin)
        add("One-time code secret", isSecret: true, \.totpSecret)
        // The text of a note can be a recovery phrase.
        add(items.first?.kind == .note ? "Text" : "Notes", isSecret: true, \.notes)
        for (name, count) in fields(of: items) {
            for index in 0..<count {
                func field(_ item: CredentialDraft) -> CustomField? {
                    item.customFields.filter { $0.name == name }.dropFirst(index).first
                }
                add(name.isEmpty ? "Field" : name, isSecret: items.contains { field($0)?.isSecret == true }) { field($0)?.value ?? "" }
            }
        }
        add("Tags") { $0.tags.joined(separator: ", ") }
        add("Favorite") { yes($0.favorite) }
        add("In the archive") { yes($0.archived) }
        return rows
    }

    /// The names of the custom fields in the order they come, and how many of one item have each.
    private static func fields(of items: [CredentialDraft]) -> [(String, Int)] {
        var names: [String] = [], counts: [String: Int] = [:]
        for item in items {
            for (name, fields) in Dictionary(grouping: item.customFields, by: \.name) {
                counts[name] = max(counts[name] ?? 0, fields.count)
            }
            for field in item.customFields where !names.contains(field.name) { names.append(field.name) }
        }
        return names.map { ($0, counts[$0] ?? 0) }
    }
}

/// Items side by side: a column for each, and a row for each value in which they differ.
struct ComparisonTable<Header: View, RowAccessory: View>: View {
    let columnCount: Int
    let rows: [ComparedValue]
    let areSecretsShown: Bool
    /// The column that stands out.
    var selection: Int?
    @ViewBuilder let header: (Int) -> Header
    /// At the start of a row.
    @ViewBuilder let accessory: (ComparedValue) -> RowAccessory

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: VKSpace.sm, verticalSpacing: 0) {
            GridRow {
                Color.clear
                    .gridCellUnsizedAxes([.horizontal, .vertical])
                    .frame(width: VKLayout.labelWidth)
                ForEach(0..<columnCount, id: \.self) { index in
                    header(index)
                        .frame(minWidth: VKLayout.comparisonColumn, maxWidth: .infinity, alignment: .leading)
                }
            }
            ForEach(rows) { row in
                Divider()
                GridRow {
                    HStack(alignment: .firstTextBaseline, spacing: VKSpace.xs) {
                        accessory(row)
                        Text(row.label)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                    .frame(width: VKLayout.labelWidth, alignment: .leading)
                    .padding(.vertical, VKSpace.sm)
                    ForEach(Array(row.values.enumerated()), id: \.offset) { index, value in
                        text(value, isSecret: row.isSecret)
                            .fontWeight(index == selection ? .semibold : nil)
                            .frame(minWidth: VKLayout.comparisonColumn, maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, VKSpace.sm)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    @ViewBuilder
    private func text(_ value: String, isSecret: Bool) -> some View {
        if value.isEmpty {
            Text("None")
                .foregroundStyle(.secondary)
        } else if isSecret {
            SecretText(value: value, revealed: areSecretsShown)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(areSecretsShown ? value : "Hidden")
        } else {
            Text(value)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
#endif
