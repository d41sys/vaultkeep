import SwiftUI
import VaultCore
import VaultPlatform

struct CredentialDetailView: View {
    let model: AppModel
    let id: UUID

    @Environment(\.openURL) private var openURL
    @State private var revealPassword = false
    @State private var revealedFields: Set<Int> = []
    @State private var revealedHistory: Set<Stamp> = []
    @State private var isEditing = false
    @State private var errorMessage: String?

    var body: some View {
        if let credential = model.credential(id) {
            content(credential)
                .navigationTitle(credential.displayTitle)
                .toolbar {
                    ToolbarItem {
                        Button {
                            toggleFavorite(credential)
                        } label: {
                            Label(credential.favorite.value ? "Remove from favorites" : "Add to favorites",
                                  systemImage: credential.favorite.value ? "star.fill" : "star")
                        }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button("Edit") { isEditing = true }
                            .keyboardShortcut("e", modifiers: .command)
                    }
                }
                .sheet(isPresented: $isEditing) {
                    CredentialEditorView(model: model, existing: credential) { _ in }
                        .privacyCover()
                }
                .errorAlert($errorMessage)
        } else {
            ContentUnavailableView("Login deleted", systemImage: "trash")
        }
    }

    private func content(_ c: Credential) -> some View {
        Form {
            Section {
                if !c.username.value.isEmpty {
                    LabeledContent("Username") {
                        HStack {
                            Text(c.username.value).textSelection(.enabled)
                            CopyButton(label: "username") { model.copy(c.username.value) }
                        }
                    }
                }
                if !c.password.value.isEmpty {
                    LabeledContent("Password") {
                        HStack {
                            SecretText(value: c.password.value, revealed: revealPassword)
                            Button {
                                revealPassword.toggle()
                                model.session.noteActivity()
                            } label: {
                                Image(systemName: revealPassword ? "eye.slash" : "eye")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(revealPassword ? "Hide password" : "Show password")
                            CopyButton(label: "password") { model.copy(c.password.value) }
                        }
                    }
                }
            }

            if !c.totpSecret.value.isEmpty {
                Section("One-time code") {
                    if let totp = c.totp {
                        TOTPCodeView(totp: totp) { model.copy($0) }
                    } else {
                        Label("The saved secret is not a valid one-time code key. Edit the login to fix it.",
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                }
            }

            if !c.urls.value.isEmpty {
                Section("Websites") {
                    ForEach(Array(c.urls.value.enumerated()), id: \.offset) { _, url in
                        HStack {
                            if let target = openableURL(url) {
                                Button(url) {
                                    model.session.noteActivity()
                                    openURL(target)
                                }
                                .buttonStyle(.borderless)
                            } else {
                                Text(url).textSelection(.enabled)
                            }
                            Spacer()
                            CopyButton(label: "website") { model.copy(url) }
                        }
                    }
                }
            }

            if !c.customFields.value.isEmpty {
                Section("Fields") {
                    ForEach(Array(c.customFields.value.enumerated()), id: \.offset) { index, field in
                        LabeledContent(field.name.isEmpty ? "Field" : field.name) {
                            HStack {
                                if field.isSecret {
                                    SecretText(value: field.value, revealed: revealedFields.contains(index))
                                    Button {
                                        revealedFields.formSymmetricDifference([index])
                                        model.session.noteActivity()
                                    } label: {
                                        Image(systemName: revealedFields.contains(index) ? "eye.slash" : "eye")
                                    }
                                    .buttonStyle(.borderless)
                                } else {
                                    Text(field.value).textSelection(.enabled)
                                }
                                CopyButton(label: field.name) { model.copy(field.value) }
                            }
                        }
                    }
                }
            }

            if !c.tags.value.isEmpty {
                Section("Tags") {
                    Text(c.tags.value.joined(separator: ", "))
                }
            }

            if !c.notes.value.isEmpty {
                Section("Notes") {
                    Text(c.notes.value)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if !c.passwordHistory.isEmpty {
                Section {
                    DisclosureGroup("Previous passwords (\(c.passwordHistory.count))") {
                        ForEach(c.passwordHistory, id: \.stamp) { entry in
                            HStack {
                                VStack(alignment: .leading) {
                                    SecretText(value: entry.password, revealed: revealedHistory.contains(entry.stamp))
                                    Text("Set \(entry.stamp.date.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button {
                                    revealedHistory.formSymmetricDifference([entry.stamp])
                                    model.session.noteActivity()
                                } label: {
                                    Image(systemName: revealedHistory.contains(entry.stamp) ? "eye.slash" : "eye")
                                }
                                .buttonStyle(.borderless)
                                CopyButton(label: "old password") { model.copy(entry.password) }
                            }
                        }
                    }
                }
            }

            Section {
                LabeledContent("Last changed", value: c.lastModified.date.formatted(date: .abbreviated, time: .shortened))
            }
        }
        .formStyle(.grouped)
    }

    private func toggleFavorite(_ credential: Credential) {
        var draft = CredentialDraft(credential)
        draft.favorite.toggle()
        reportingErrors(to: $errorMessage) { try model.session.update(credential.id, to: draft) }
    }
}
