#if os(macOS)
import SwiftUI
import VaultCore

/// Says what each column of a file of no known source holds. Any value may be a password until then, so only the
/// columns assigned to a title, website or username show theirs. Passwords and one-time codes are never shown.
struct AssignColumnsList: View {
    let table: CSVTable
    @Binding var assignment: ColumnAssignment
    /// The other columns whose first values the user asked to see.
    @State private var revealed: Set<Int> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: VKSpace.xs) {
                Text("Say what each column of the file holds. The other columns are kept as secret custom fields, unless you leave them out.")
                    .foregroundStyle(.secondary)
                if let problem = assignment.problem {
                    Label(message(for: problem), systemImage: "exclamationmark.circle")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, VKSpace.md)
            .padding(.vertical, VKSpace.sm)
            // A list makes only the rows on screen, and a file can have any number of columns.
            List(table.columns.indices, id: \.self) { column in
                row(column)
            }
        }
    }

    private func row(_ column: Int) -> some View {
        let name = table.columns[column]
        // Cancel and a lock empty the assignment while the row may still be on screen.
        let use = assignment.uses.indices.contains(column) ? assignment.uses[column] : .secretField
        return LabeledContent {
            Picker("What “\(name)” holds", selection: $assignment.uses.element(column, default: .secretField)) {
                Text("Secret custom field").tag(ColumnUse.secretField)
                Text("Leave out").tag(ColumnUse.leftOut)
                Divider()
                ForEach(ImportField.assignable, id: \.self) { Text($0.label).tag(ColumnUse.field($0)) }
            }
            .labelsHidden()
            .fixedSize()
        } label: {
            VStack(alignment: .leading, spacing: VKSpace.hair) {
                Text(name)
                HStack(spacing: VKSpace.xxs) {
                    Text(samples(of: column, as: use))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if use.samples == .onRequest {
                        RevealButton(label: "values of \(name)", isRevealed: Binding(
                            get: { revealed.contains(column) },
                            set: { if $0 { revealed.insert(column) } else { revealed.remove(column) } }))
                    }
                }
                .frame(minHeight: VKLayout.macControlHitArea)
            }
            .lineLimit(1)
            .truncationMode(.tail)
        }
    }

    private func samples(of column: Int, as use: ColumnUse) -> String {
        let shown = switch use.samples {
        case .shown: true
        case .onRequest: revealed.contains(column)
        case .hidden: false
        }
        return table.samples(of: column)
            .map { $0.isEmpty ? "empty" : shown ? $0 : "••••••" }
            .joined(separator: "  ·  ")
    }

    private func message(for problem: ColumnAssignment.Problem) -> String {
        switch problem {
        case .noPassword: return "Choose the column that holds the password."
        case .noTitleOrWebsite: return "Choose a column that holds the title or the website."
        // Asked before the columns are shown.
        case .unconfirmedNames: return "Say whether the first row names the columns."
        case .twice(let field):
            let names = zip(table.columns, assignment.uses).filter { $0.1 == .field(field) }.map { "“\($0.0)”" }
            return "\(field.label) is chosen for \(names.formatted(.list(type: .and))). Choose it for one column only."
        }
    }
}

/// Asked when VaultKeep knows too few of the names to tell column names from a first login. The row may hold a
/// password, so it is hidden until asked for.
struct FirstRowQuestion: View {
    let table: CSVTable
    /// Whether the row names the columns.
    let onAnswer: (Bool) -> Void
    @State private var isShown = false

    var body: some View {
        Form {
            Section {
                Text("Does the first row of this file name its columns? VaultKeep does not know these names.")
                Text("Without a row of column names the file cannot be imported. If the first row is a login, add a row such as “title,website,username,password” above it.")
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Section {
                if isShown {
                    ForEach(table.columns, id: \.self) { name in
                        Text(name).lineLimit(2).truncationMode(.middle)
                    }
                } else {
                    Button("Show First Row") { isShown = true }
                        .buttonStyle(.vkSecondary)
                }
            }
            Section {
                VKButtonRow { fillsWidth in
                    Button("They Are Column Names") { onAnswer(true) }
                        .buttonStyle(.vk(isPrimary: false, fillsWidth: fillsWidth))
                    Button("It Is a Login") { onAnswer(false) }
                        .buttonStyle(.vk(isPrimary: false, fillsWidth: fillsWidth))
                }
            }
        }
        .formStyle(.grouped)
    }
}

extension ImportField {
    /// The fields a column can be assigned to.
    static let assignable: [ImportField] = [.title, .url, .username, .password, .totp, .notes]

    var title: String {
        switch self {
        case .title: "title"
        case .url: "website"
        case .username: "username"
        case .password: "password"
        case .totp: "one-time code"
        case .notes: "notes"
        case .tags: "tags"
        case .favorite: "favorite mark"
        case .otherURLs: "other websites"
        case .customFields: "custom fields"
        case .kind: "kind"
        case .archived: "archive mark"
        case .cardHolder: "name on the card"
        case .cardNumber: "card number"
        case .cardExpiry: "expiry date"
        case .cardCode: "security code"
        case .cardPIN: "PIN"
        }
    }

    /// The name as it stands on its own.
    var label: String { title.prefix(1).uppercased() + title.dropFirst() }
}
#endif
