#if os(macOS)
import AppKit
import SwiftUI
import VaultPlatform

extension MacWindowID {
    public static let commandApproval = "command-approval"
}

extension View {
    /// Opens the approval window when a terminal asks for logins. Apply to views that are alive whenever the app
    /// runs, such as the menu bar label.
    public func presentsCommandApprovals(_ model: AppModel) -> some View {
        modifier(CommandApprovalPresenter(model: model))
    }
}

private struct CommandApprovalPresenter: ViewModifier {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onChange(of: model.commands.pendingApproval?.id, initial: true) { _, id in
            guard id != nil else { return }
            openWindow(id: MacWindowID.commandApproval)
            NSApp.activate()
        }
    }
}

/// Asks the user whether a terminal may use the vault. Closing the window refuses.
public struct CommandApprovalView: View {
    let model: AppModel
    @Environment(\.dismissWindow) private var dismissWindow

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        Group {
            if let pending = model.commands.pendingApproval {
                CommandApprovalPrompt(request: pending.request, isAuthenticating: pending.isAuthenticating) { allow in
                    model.commands.answer(pending.id, allow: allow)
                }
                // By ID, so that closing the window cannot answer a prompt other than the one it showed.
                .id(pending.id)
                .onDisappear { model.commands.answer(pending.id, allow: false) }
            } else {
                Text("No terminal is waiting.")
                    .foregroundStyle(.secondary)
                    .padding(VKSpace.xxl)
            }
        }
        .frame(width: VKLayout.promptWidth)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: model.commands.pendingApproval == nil, initial: true) { _, idle in
            if idle { dismissWindow(id: MacWindowID.commandApproval) }
        }
    }
}

/// What is asked, and by what. No button is the default, so that a key pressed as the window comes up does nothing.
/// Text from outside the app is shown verbatim, never as Markdown.
struct CommandApprovalPrompt: View {
    let request: ApprovalRequest
    let isAuthenticating: Bool
    let answer: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.md) {
            VKTitleRow(pictureSize: 48) {
                VaultShieldEmblem(symbol: "terminal.fill", size: 48)
            } words: {
                Text(request.coversSession ? "Allow this terminal?" : "Allow this command?")
                    .font(.title3.bold())
            }

            VStack(alignment: .leading, spacing: VKSpace.sm) {
                detail("Action", request.action)
                detail("Asked by", request.program)
                detail("In the app", request.app ?? "No terminal app (for example tmux or SSH)")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(VKSpace.sm)
            .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.md))

            Text(scope)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: VKSpace.xs) {
                Spacer()
                Button("Don’t Allow", role: .cancel) { answer(false) }
                    .buttonStyle(.vkSecondary)
                    .keyboardShortcut(.cancelAction)
                Button("Allow…") { answer(true) }
                    .buttonStyle(.vkPrimary)
                    .disabled(isAuthenticating)
            }
        }
        .padding(VKSpace.lg)
    }

    private var scope: LocalizedStringKey {
        if request.isAlwaysAsked {
            "VaultKeep asks every time a command deletes something. What is deleted stays in Recently Deleted for 30 days."
        } else if request.coversSession {
            "Everything started in this terminal session can read your items, including notes and cards, and change them until the approval ends."
        } else {
            "This program does not run in a terminal session of its own, so the approval is for this command only."
        }
    }

    private func detail(_ label: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.xxs) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
#endif
