import SwiftUI
import VaultCore

extension FieldTemplate {
    var systemImage: String {
        switch id {
        case Self.bankAccount.id: "building.columns"
        case Self.passport.id: "globe"
        case Self.drivingLicence.id: "car"
        case Self.identityCard.id: "person.text.rectangle"
        case Self.softwareLicence.id: "app.badge.checkmark"
        case Self.membership.id: "person.2"
        case Self.server.id: "server.rack"
        case Self.database.id: "cylinder.split.1x2"
        default: "list.bullet.rectangle"
        }
    }
}

extension UserDefaults {
    /// The user's own templates. One that cannot be read, or has nothing to offer, is left out, and the others stay.
    var fieldTemplates: [FieldTemplate] {
        get {
            let saved = data(forKey: "VaultKeepFieldTemplates").flatMap { try? JSONDecoder().decode([Readable].self, from: $0) }
            var seen = Set<String>()
            return (saved ?? []).compactMap(\.template).filter {
                !$0.name.allSatisfy(\.isWhitespace) && !$0.fields.isEmpty && seen.insert($0.id).inserted
            }
        }
        set { set(try? JSONEncoder().encode(newValue), forKey: "VaultKeepFieldTemplates") }
    }

    /// Reads one element of the list and never fails, which would end the reading of the whole list.
    private struct Readable: Decodable {
        let template: FieldTemplate?

        init(from decoder: any Decoder) { template = try? FieldTemplate(from: decoder) }
    }
}

/// The built-in templates and the user's own, for a menu.
private struct FieldTemplateButtons: View {
    let own: [FieldTemplate]
    let choose: (FieldTemplate) -> Void

    var body: some View {
        Section { buttons(FieldTemplate.builtIn) }
        if !own.isEmpty {
            Section("Your Templates") { buttons(own) }
        }
    }

    private func buttons(_ templates: [FieldTemplate]) -> some View {
        ForEach(templates) { template in
            Button(template.name, systemImage: template.systemImage) { choose(template) }
        }
    }
}

/// Starts a new item with the fields of a template. Stands in a menu below the kinds of item.
struct NewWithFieldsMenu: View {
    let model: AppModel
    let choose: (FieldTemplate) -> Void

    var body: some View {
        Menu("New with Fields for", systemImage: "list.bullet.rectangle") {
            FieldTemplateButtons(own: model.fieldTemplates, choose: choose)
        }
    }
}

/// Adds the fields of a template to the item in the editor, and keeps its fields as a template.
struct AddFieldsMenu: View {
    @Binding var draft: CredentialDraft
    let model: AppModel
    let status: VKStatus
    /// Receives the place of the first field that was added.
    let onAdd: (Int) -> Void

    @State private var isNaming = false
    @State private var name = ""
    /// Takes the place of an own template with the same name if the user agrees.
    @State private var replacement: FieldTemplate?
    @State private var isEditing = false

    var body: some View {
        Menu {
            FieldTemplateButtons(own: model.fieldTemplates, choose: add)
            Section {
                Button("Keep These Fields as a Template…", systemImage: "square.and.arrow.down", action: askForName)
                    .disabled(template(named: "Template") == nil)
                if !model.fieldTemplates.isEmpty {
                    Button("Edit Templates…", systemImage: "pencil") { isEditing = true }
                }
            }
        } label: {
            #if os(macOS)
            HStack(spacing: VKSpace.xxs) {
                Text("Add Fields for…")
                Image(systemName: "chevron.down").font(.caption2.weight(.bold))
            }
            #else
            Label("Add Fields for…", systemImage: "list.bullet.rectangle")
            #endif
        }
        #if os(macOS)
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.vkSecondary)
        .fixedSize()
        #endif
        .accessibilityLabel("Add fields for")
        .onChange(of: name) { model.session.noteActivity() }
        .alert("Keep These Fields as a Template", isPresented: $isNaming) {
            TextField("Name", text: $name)
            Button("Keep", action: keep)
                .disabled(name.allSatisfy(\.isWhitespace))
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The names of the fields and which are secret stay in the settings of this device. No value is kept.")
        }
        .confirmationDialog("Replace the template “\(replacement?.name ?? "")”?",
                            isPresented: Binding(get: { replacement != nil }, set: { if !$0 { replacement = nil } }),
                            titleVisibility: .visible, presenting: replacement) { template in
            Button("Replace") { keep(template) }
        } message: { _ in
            Text("You have a template with this name already. It gets the fields of this item instead of its own.")
        }
        .sheet(isPresented: $isEditing) {
            FieldTemplatesView(model: model)
                .privacyCover()
        }
    }

    private func add(_ template: FieldTemplate) {
        let first = draft.customFields.count
        let count = draft.addFields(of: template)
        guard count > 0 else { return status.show("These fields are there already") }
        status.show(count == 1 ? "Added 1 field" : "Added \(count) fields")
        onAdd(first)
    }

    private func askForName() {
        // Not the title of the item, which is a value too.
        name = ""
        isNaming = true
    }

    private func template(named name: String) -> FieldTemplate? {
        FieldTemplate(name: name, keeping: draft.customFields, kind: draft.kind)
    }

    private func keep() {
        guard let template = template(named: name) else { return }
        if model.fieldTemplates.named(template.name) == nil {
            keep(template)
        } else {
            // Once the first question is closed.
            Task { replacement = template }
        }
    }

    private func keep(_ template: FieldTemplate) {
        model.fieldTemplates.keep(template)
        status.show("Kept as a template")
    }
}

/// The user's own templates, to rename and remove them. Nothing changes before Save.
struct FieldTemplatesView: View {
    let model: AppModel

    @Environment(\.dismiss) private var dismiss
    @State private var templates: [FieldTemplate]

    /// Few enough to be as high as they need. More of them scroll.
    private var isShort: Bool { model.fieldTemplates.count <= 3 }

    init(model: AppModel) {
        self.model = model
        _templates = State(initialValue: model.fieldTemplates)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(Array(templates.enumerated()), id: \.element.id) { index, template in
                        FieldTemplateRow(template: $templates.element(index, default: template)) {
                            templates.removeAll { $0.id == template.id }
                        }
                    }
                    if templates.isEmpty {
                        Text("No templates left. Choose Save to remove them.")
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    Group {
                        if !templates.haveOwnNames {
                            Label("Give each template a name of its own.", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(VKTextColor.warning)
                        }
                        Text("Items that you made with a template stay as they are.")
                    }
                    .vkFooter()
                }
            }
            .formStyle(.grouped)
            #if os(macOS)
            .fixedSize(horizontal: false, vertical: isShort)
            #endif
            .navigationTitle("Templates")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(!templates.haveOwnNames)
                }
            }
            .onChange(of: templates) { model.session.noteActivity() }
        }
        #if os(macOS)
        .frame(width: VKLayout.tagsWidth, height: isShort ? nil : VKLayout.tagsHeight)
        #endif
    }

    private func save() {
        model.fieldTemplates = templates.map { template in
            var template = template
            template.name = template.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return template
        }
        dismiss()
    }
}

private struct FieldTemplateRow: View {
    @Binding var template: FieldTemplate
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.xxs) {
            TextField("Name", text: $template.name, prompt: Text("Name"))
                .labelsHidden()
                .vkField("Name of the template") {
                    VKIconButton(title: "Remove template", systemImage: "minus.circle", action: onRemove)
                }
            Text(template.fields.map(\.name).joined(separator: ", "))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                #if os(macOS)
                // Under the words of the field.
                .padding(.leading, VKSpace.sm)
                #endif
        }
    }
}
