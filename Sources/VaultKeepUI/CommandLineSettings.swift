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
                    .foregroundStyle(.red)
            }
            Toggle("Command-line access", isOn: Binding(
                get: { model.commands.isAccessEnabled },
                set: { model.commands.isAccessEnabled = $0 }))
                .controlSize(.mini)
        } header: {
            Label("Command Line", systemImage: "terminal")
        } footer: {
            Text("Lets the vaultkeep command in a terminal see whether the vault is locked, and lock it. While this is off, nothing listens for it.")
        }

        Section {
            AutoLockPicker(model: model)
        } footer: {
            Text("Locking the vault ends every terminal approval. Commands run in a terminal do not put off the automatic lock.")
        }
    }
}
#endif
