import AuthenticationServices
import SwiftUI
import VaultCore
import VaultPlatform

/// The app's whole window: onboarding, the lock screen, recovery, or the vault, depending on the session state.
/// Nothing from the vault is part of the view tree while it is locked.
public struct RootView: View {
    let model: AppModel
    #if os(iOS)
    private let isNarrow = true
    #else
    private let isNarrow = false
    #endif

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 0) {
            content
            SaveNotices(model: model, inset: VKSpace.sm, isCompact: isNarrow)
            #if os(macOS)
            BackupFolderOverdueNotice(model: model, inset: VKSpace.sm, isCompact: isNarrow)
            ChromeReconnectNotice(model: model, inset: VKSpace.sm)
            #endif
        }
        #if os(macOS)
        .vkWindowChrome()
        #endif
        .privacyCover()
        .errorAlert(Binding(get: { model.errorMessage }, set: { model.errorMessage = $0 }))
        #if os(iOS)
        .modifier(UnsavedLockAlert(model: model))
        #endif
    }

    @ViewBuilder
    private var content: some View {
        switch model.session.state {
        case .noVault: OnboardingView(model: model)
        case .unreachable: UnreachableView(model: model)
        case .locked: UnlockView(model: model)
        case .unlocked: MainView(model: model)
        case .recovery(let problem): RecoveryView(model: model, problem: problem)
        }
    }
}

struct PrivacyCover: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.background)
            VStack(spacing: VKSpace.sm) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(.tint)
                Text("VaultKeep")
                    .font(.title2.bold())
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

// MARK: Credential Exchange

extension View {
    /// Accepts imports from other credential managers (FIDO Credential Exchange, iOS / macOS 26) and shows the
    /// review sheet once the vault is unlocked.
    public func handlesCredentialExchange(_ model: AppModel) -> some View {
        modifier(CredentialExchangeHandler(model: model))
    }
}

struct CredentialExchangeHandler: ViewModifier {
    let model: AppModel

    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            content
                .onContinueUserActivity(ASCredentialExchangeActivity) { activity in
                    model.pendingImport = activity
                }
                .sheet(isPresented: Binding(
                    get: { model.pendingImport != nil && model.session.vault != nil },
                    set: { if !$0 { model.pendingImport = nil } })) {
                    if let activity = model.pendingImport {
                        ImportReviewView(model: model, activity: activity)
                            .privacyCover()
                    }
                }
        } else {
            content
        }
    }
}

@available(iOS 26.0, macOS 26.0, *)
struct ImportReviewView: View {
    let model: AppModel
    let activity: NSUserActivity
    @Environment(\.dismiss) private var dismiss

    private enum Phase {
        case loading
        case loaded(CredentialExchangeImport.Preview)
        case failed(String)
    }

    @State private var phase = Phase.loading
    @State private var items: [DraftItem] = []

    var body: some View {
        NavigationStack {
            Group {
                switch phase {
                case .loading:
                    ProgressView("Reading the exported passwords…")
                case .failed(let message):
                    ContentUnavailableView("Import failed", systemImage: "exclamationmark.triangle",
                                           description: Text(message))
                case .loaded(let preview):
                    loaded(preview)
                }
            }
            .navigationTitle("Import")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task { await load() }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 560)
        #endif
    }

    private func loaded(_ preview: CredentialExchangeImport.Preview) -> some View {
        VKPageScroll {
            VStack(alignment: .leading, spacing: VKSpace.sm) {
                Text("\(preview.candidates.count) items from \(preview.exporterDisplayName). Review each one, then save it.")
                    .foregroundStyle(.secondary)
                if preview.skippedPasskeys > 0 {
                    Label("\(preview.skippedPasskeys) passkeys were skipped: VaultKeep cannot store passkeys yet.",
                          systemImage: "person.badge.key")
                        .font(.callout)
                }
                if preview.skippedOther > 0 {
                    Label("\(preview.skippedOther) items (SSH keys, references) have no place in VaultKeep and were skipped.",
                          systemImage: "info.circle")
                        .font(.callout)
                }
                SaveAllNewButton(model: model, items: items)
                ForEach(items) { item in
                    DraftCard(model: model, item: item)
                }
            }
            .padding()
        }
    }

    private func load() async {
        guard case .loading = phase else { return }
        guard let vault = model.session.vault else {
            phase = .failed(ErrorText.message(for: VaultSession.SessionError.locked))
            return
        }
        do {
            let preview = try await CredentialExchangeImport.preview(activity, against: vault)
            items = preview.candidates.map { DraftItem($0.draft) }
            phase = .loaded(preview)
        } catch {
            phase = .failed(ErrorText.message(for: error))
        }
    }
}
