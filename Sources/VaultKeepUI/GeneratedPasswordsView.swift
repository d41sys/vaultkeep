#if os(macOS)
import SwiftUI
import VaultCore

/// The passwords generated in the browser or copied from the generator, newest first, so that one whose login was never
/// saved can still be found.
struct GeneratedPasswordsView: View {
    let model: AppModel
    let onBack: () -> Void
    /// Opens the editor with this draft.
    let onSave: (CredentialDraft) -> Void
    @Environment(\.openWindow) private var openWindow

    private var passwords: [GeneratedPassword] {
        _ = model.session.revision
        return model.session.vault?.generatedPasswords ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            VKPageHeader(title: VaultTool.generated.title, onBack: onBack) {
                VKIconButton(title: "Password Generator…", systemImage: "plus") {
                    openWindow(id: MacWindowID.passwordGenerator)
                }
            }
            Group {
                if passwords.isEmpty {
                    VKMessage(title: "No generated passwords",
                              message: "Passwords you generate in Chrome or copy from the password generator are kept here, also when no login is saved.",
                              systemImage: VaultTool.generated.systemImage)
                } else {
                    GeneratedPasswordsList(passwords: passwords, reveal: { model.session.noteActivity() },
                                           copy: { model.copy($0.password) }, save: { onSave($0.draft) })
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .vkBelowHeader()
            VKActionBar(actions: []) {
                VKBarTitle(title: "The newest \(GeneratedPassword.limit) are kept on this Mac only, also after you save one",
                           systemImage: VaultTool.generated.systemImage)
            }
        }
    }
}

/// The list itself, apart from the model, so that it only shows what it is given. Saving a password as a login does not
/// remove it.
struct GeneratedPasswordsList: View {
    let passwords: [GeneratedPassword]
    let reveal: () -> Void
    let copy: (GeneratedPassword) -> Bool
    let save: (GeneratedPassword) -> Void

    var body: some View {
        VKPageScroll {
            LazyVStack(spacing: 0) {
                ForEach(passwords) { entry in
                    GeneratedPasswordRow(entry: entry, reveal: reveal, copy: { copy(entry) }, save: { save(entry) })
                }
            }
            .padding(VKSpace.inset)
            .vkPageWidth()
        }
    }
}

private struct GeneratedPasswordRow: View {
    let entry: GeneratedPassword
    let reveal: () -> Void
    let copy: () -> Bool
    let save: () -> Void
    @State private var revealed = false

    var body: some View {
        VKMetadataRow(label: entry.madeInApp == true ? "Made in the app" : entry.host ?? "Unknown site",
                      detail: entry.date.formatted(date: .abbreviated, time: .shortened)) {
            SecretText(value: entry.password, revealed: revealed)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(revealed ? entry.password : "Password hidden")
        } accessory: {
            RevealButton(isRevealed: $revealed)
            CopyFeedbackButton(label: "password", action: copy)
            VKIconButton(title: "Save as login…", systemImage: "square.and.arrow.down", action: save)
        }
        .onChange(of: revealed, reveal)
    }
}

private extension GeneratedPassword {
    var host: String? { URLMatcher.site(site)?.host }

    var draft: CredentialDraft {
        CredentialDraft(title: host ?? "", urls: site.isEmpty ? [] : [site], password: password)
    }
}
#endif
