#if os(macOS)
import SwiftUI
import VaultCore

/// The passwords generated in the browser, newest first, so that one whose login was never saved can still be found.
struct GeneratedPasswordsView: View {
    let model: AppModel
    @State private var saving: GeneratedPassword?

    private var passwords: [GeneratedPassword] {
        _ = model.session.revision
        return model.session.vault?.generatedPasswords ?? []
    }

    var body: some View {
        Group {
            if passwords.isEmpty {
                ContentUnavailableView("No generated passwords", systemImage: "wand.and.stars",
                                       description: Text("Passwords you generate in Chrome are kept here, "
                                                         + "also when the login is never saved."))
            } else {
                GeneratedPasswordsList(passwords: passwords, reveal: { model.session.noteActivity() },
                                       copy: { model.copy($0.password) }, save: { saving = $0 })
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Generated Passwords")
        .sheet(item: $saving) { entry in
            CredentialEditorView(model: model, existing: nil, prefill: entry.draft) { _ in }
                .privacyCover()
        }
    }
}

/// The list itself, apart from the model, so that it only shows what it is given.
struct GeneratedPasswordsList: View {
    let passwords: [GeneratedPassword]
    let reveal: () -> Void
    let copy: (GeneratedPassword) -> Bool
    let save: (GeneratedPassword) -> Void

    var body: some View {
        Form {
            Section {
                ForEach(passwords) { entry in
                    GeneratedPasswordRow(entry: entry, reveal: reveal, copy: { copy(entry) }, save: { save(entry) })
                }
            } footer: {
                Text("The newest \(GeneratedPassword.limit) are kept, on this Mac only. Saving one as a login "
                     + "does not remove it from this list.")
            }
        }
        .formStyle(.grouped)
    }
}

private struct GeneratedPasswordRow: View {
    let entry: GeneratedPassword
    let reveal: () -> Void
    let copy: () -> Bool
    let save: () -> Void
    @State private var revealed = false

    var body: some View {
        HStack(spacing: VKSpace.xs) {
            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text(entry.host ?? "Unknown site")
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(entry.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SecretText(value: entry.password, revealed: revealed)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(revealed ? entry.password : "Password hidden")
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                revealed.toggle()
                reveal()
            } label: {
                Label(revealed ? "Hide password" : "Show password", systemImage: revealed ? "eye.slash" : "eye")
                    .labelStyle(.iconOnly)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .vkHoverFill(cornerRadius: VKRadius.xs)
            .help(revealed ? "Hide password" : "Show password")
            CopyFeedbackButton(label: "password", action: copy)
            Button("Save as Login…", action: save)
                .fixedSize()
        }
    }
}

private extension GeneratedPassword {
    var host: String? { URLMatcher.site(site)?.host }

    var draft: CredentialDraft {
        CredentialDraft(title: host ?? "", urls: site.isEmpty ? [] : [site], password: password)
    }
}
#endif
