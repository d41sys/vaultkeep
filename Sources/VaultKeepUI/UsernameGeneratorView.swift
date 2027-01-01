import SwiftUI
import VaultCore

/// Makes a username that no other site knows. Nothing of it leaves the Mac or iPhone.
struct UsernameGeneratorView: View {
    let model: AppModel
    /// The login's own, whose address is the first to be offered.
    let username: String
    let website: String?
    let onUse: (String) -> Void

    private enum Kind: String, CaseIterable, Identifiable {
        case words = "Random Words"
        case plusAddress = "Plus Address"
        case ownDomain = "Own Domain"
        var id: Self { self }
    }

    private struct Settings: Equatable {
        var kind = Kind.words
        var address = ""
        var domain = ""
        var beginsWithWebsite = false
    }

    @Environment(\.dismiss) private var dismiss
    @State private var settings = Settings()
    @State private var generated = ""
    @State private var problem: String?

    private var websiteWord: String? { website.flatMap(UsernameGenerator.word) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: VKSpace.xxs) {
                        ZStack(alignment: .leading) {
                            // Room for a long address, so that nothing below moves.
                            Text(verbatim: " \n ")
                                .hidden()
                            Text(generated)
                        }
                        .font(.title3.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        VKIconButton(title: "Regenerate", systemImage: "arrow.clockwise", action: regenerate)
                        CopyFeedbackButton(label: "username") { model.copy(generated) }
                            .disabled(generated.isEmpty)
                    }
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(VKTextColor.warning)
                    }
                }

                Section {
                    Picker("Type", selection: $settings.kind) {
                        ForEach(Kind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    switch settings.kind {
                    case .words:
                        EmptyView()
                    case .plusAddress:
                        TextField("Your address", text: $settings.address, prompt: Text("name@example.com"))
                            .plainTextEntry()
                        websiteToggle
                        note("Mail arrives only if your mail provider supports plus addresses. Some websites do not accept them.")
                    case .ownDomain:
                        TextField("Your domain", text: $settings.domain, prompt: Text("example.com"))
                            .plainTextEntry()
                        websiteToggle
                        note("Mail arrives only if the domain is yours and its mail server accepts every name.")
                    }
                }
            }
            .formStyle(.grouped)
            #if os(macOS)
            .fixedSize(horizontal: false, vertical: true)
            #endif
            .navigationTitle("Username Generator")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use Username") {
                        onUse(generated)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(generated.isEmpty)
                }
            }
            .onAppear {
                let items = model.items
                settings.address = UsernameGenerator.untagged(username) ?? UsernameGenerator.usualAddress(in: items) ?? ""
                settings.domain = UsernameGenerator.usualDomain(in: items) ?? ""
                regenerate()
            }
            .onChange(of: settings) { regenerate() }
        }
        #if os(macOS)
        .frame(width: VKLayout.passwordSheetWidth)
        #endif
    }

    @ViewBuilder
    private var websiteToggle: some View {
        if let websiteWord {
            Toggle("Begin with the website’s name (\(websiteWord))", isOn: $settings.beginsWithWebsite)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func regenerate() {
        problem = nil
        do {
            let website = settings.beginsWithWebsite ? website : nil
            generated = switch settings.kind {
            case .words: UsernameGenerator.words()
            case .plusAddress where settings.address.isEmpty, .ownDomain where settings.domain.isEmpty: ""
            case .plusAddress: try UsernameGenerator.plusAddress(settings.address, website: website)
            case .ownDomain: try UsernameGenerator.address(at: settings.domain, website: website)
            }
        } catch {
            generated = ""
            problem = ErrorText.message(for: error)
        }
        model.session.noteActivity()
    }
}
