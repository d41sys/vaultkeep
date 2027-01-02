#if os(macOS)
import SwiftUI
import VaultCore

/// A value that items do not all have alike, as they have it, in their order.
struct ComparedValue: Identifiable {
    let id: Int
    let label: String
    let isSecret: Bool
    let values: [String]
    fileprivate let part: Part

    fileprivate enum Part {
        /// Gives the second item the value of the first.
        case value((CredentialDraft, inout CredentialDraft) -> Void)
        case field(FieldPlace)
    }

    /// The custom field of this name that has `index` others of the name before it.
    fileprivate struct FieldPlace {
        let name: String
        let index: Int

        func position(in item: CredentialDraft) -> Int? {
            item.customFields.indices.filter { item.customFields[$0].name == name }.dropFirst(index).first
        }
    }

    /// The values in which `items` differ. Two fields of an item with one name are compared in their order.
    static func differences(between items: [CredentialDraft]) -> [ComparedValue] {
        var rows: [ComparedValue] = []
        func add(_ label: String, isSecret: Bool = false, _ value: (CredentialDraft) -> String, part: Part) {
            let values = items.map(value)
            if !values.dropFirst().allSatisfy({ $0.hasSameBytes(as: values[0]) }) {
                rows.append(ComparedValue(id: rows.count, label: label, isSecret: isSecret, values: values, part: part))
            }
        }
        func add(_ label: String, isSecret: Bool = false, _ value: (CredentialDraft) -> String,
                 copy: @escaping (CredentialDraft, inout CredentialDraft) -> Void) {
            add(label, isSecret: isSecret, value, part: .value(copy))
        }
        func add(_ label: String, isSecret: Bool = false, _ path: WritableKeyPath<CredentialDraft, String>) {
            add(label, isSecret: isSecret) { $0[keyPath: path] } copy: { $1[keyPath: path] = $0[keyPath: path] }
        }
        func yes(_ value: Bool) -> String { value ? "Yes" : "No" }
        add("Title", \.title)
        add("Username", \.username)
        add("Password", isSecret: true, \.password)
        add("Websites") { $0.urls.joined(separator: "\n") } copy: { $1.urls = $0.urls }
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
                let place = FieldPlace(name: name, index: index)
                func field(_ item: CredentialDraft) -> CustomField? { place.position(in: item).map { item.customFields[$0] } }
                add(name.isEmpty ? "Field" : name, isSecret: items.contains { field($0)?.isSecret == true },
                    { field($0)?.value ?? "" }, part: .field(place))
            }
        }
        add("Tags") { $0.tags.joined(separator: ", ") } copy: { $1.tags = $0.tags }
        add("Favorite") { yes($0.favorite) } copy: { $1.favorite = $0.favorite }
        add("In the archive") { yes($0.archived) } copy: { $1.archived = $0.archived }
        return rows
    }

    /// `item` with the values that `source` has in `rows`.
    static func copy(_ rows: [ComparedValue], from source: CredentialDraft, to item: CredentialDraft) -> CredentialDraft {
        var result = item, gone: [Int] = [], new: [Int] = []
        for row in rows {
            switch row.part {
            case .value(let copy): copy(source, &result)
            case .field(let place):
                // Before any field is added or removed: that moves those after it, and changes which one of a name is first.
                switch (place.position(in: source), place.position(in: item)) {
                case (let from?, let to?): result.customFields[to] = source.customFields[from]
                case (let from?, nil): new.append(from)
                case (nil, let to?): gone.append(to)
                case (nil, nil): break
                }
            }
        }
        for index in gone.sorted(by: >) { result.customFields.remove(at: index) }
        for index in new.sorted() {
            result.customFields.insert(source.customFields[index], at: min(index, result.customFields.count))
        }
        return result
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
