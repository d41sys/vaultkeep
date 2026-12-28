import SwiftUI

/// How long the vault stays unlocked without use. Shown under General, and under Command Line because locking is what
/// ends a terminal's approval.
struct AutoLockPicker: View {
    private static let choices: [(label: String, seconds: Int)] = [
        ("After 1 minute", 60), ("After 5 minutes", 300), ("After 15 minutes", 900),
        ("After 30 minutes", 1800), ("After 1 hour", 3600), ("Only when the device locks", 0),
    ]

    let model: AppModel

    var body: some View {
        Picker("Lock vault automatically", selection: Binding(
            get: { model.autoLockInterval.map { Int($0.components.seconds) } ?? 0 },
            set: { model.autoLockInterval = $0 > 0 ? .seconds($0) : nil })) {
            ForEach(Self.choices, id: \.seconds) { choice in
                Text(choice.label).tag(choice.seconds)
            }
        }
    }
}

#if os(macOS)
/// The Command Line tab of Settings.
struct CommandLineSettings: View {
    let model: AppModel

    var body: some View {
        Section {
            if let serverError = model.commands.serverError {
                Label("Command-line access problem: \(serverError)", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(VKTextColor.danger)
            }
            Toggle("Command-line access", isOn: Binding(
                get: { model.commands.isAccessEnabled },
                set: { model.commands.isAccessEnabled = $0 }))
        } header: {
            Label("Command Line", systemImage: "terminal")
                .accessibilityAddTraits(.isHeader)
        } footer: {
            Text("Lets the vaultkeep command in a terminal read, add and change your logins once you approve that terminal, and lock the vault. While this is off, nothing listens for it.")
                .vkFooter()
        }

        if let until = model.commands.pausedUntil {
            CommandPauseSection(until: until) { model.commands.endPause() }
        }

        CommandGrantsSection(model: model)

        Section {
            AutoLockPicker(model: model)
        } footer: {
            Text("Locking the vault ends every terminal approval. Commands run in a terminal do not put off the automatic lock.")
                .vkFooter()
        }
    }
}

/// The terminals that have an approval, each of which the user can take back.
private struct CommandGrantsSection: View {
    let model: AppModel

    var body: some View {
        Section {
            if model.commands.grants.isEmpty {
                Text("No terminal is approved.")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.commands.grants) { grant in
                LabeledContent {
                    Button("Revoke") { model.commands.revoke(grant.id) }
                } label: {
                    Text(verbatim: grant.app ?? "No terminal app")
                    Text(verbatim: "\(grant.program), approved at \(grant.approvedAt.formatted(date: .omitted, time: .shortened))")
                }
            }
        } header: {
            Label("Approved Terminals", systemImage: "checkmark.shield")
                .accessibilityAddTraits(.isHeader)
        } footer: {
            Text("An approval ends after 10 minutes without use, and after 12 hours in any case.")
                .vkFooter()
        }
        // Time ends a grant, or the pause, without anything changing that the view would notice.
        .task {
            while !Task.isCancelled {
                model.commands.dropExpired()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

/// Shown while no terminal can make the app ask.
private struct CommandPauseSection: View {
    let until: Date
    let end: () -> Void

    var body: some View {
        Section {
            LabeledContent {
                Button("End Pause", action: end)
            } label: {
                Text("Approval prompts are paused")
                Text("Until \(until.formatted(date: .omitted, time: .standard))")
            }
        } header: {
            Label("Paused", systemImage: "pause.circle")
                .accessibilityAddTraits(.isHeader)
        } footer: {
            Text("A request was refused or left unanswered, so VaultKeep does not ask again for a minute. Approved terminals keep working.")
                .vkFooter()
        }
    }
}
#endif
