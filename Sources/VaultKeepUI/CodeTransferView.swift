#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers
import VaultCore
import VaultPlatform

/// The sheet that takes codes over from Google Authenticator: pictures of its transfer codes in, a list of the accounts
/// in them with the login each goes to, then one save. It shows names and never a key.
struct CodeTransferView: View {
    let transfer: CodeTransferImport
    let session: VaultSession
    let logins: [Credential]

    @State private var picks = false
    @State private var isDropTarget = false
    @State private var agreement: Agreement?
    @State private var notice: String?
    @State private var errorMessage: String?

    private struct Agreement {
        let titles: [String]
        /// The codes the question speaks of. Others may arrive by sync while it is open.
        let codes: [UUID: String]
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Codes from Google Authenticator")
                .toolbar { toolbar }
        }
        .frame(width: VKLayout.editorWidth, height: VKLayout.editorHeight)
        .fileImporter(isPresented: $picks, allowedContentTypes: [.image], allowsMultipleSelection: true) { picked in
            reportingErrors(to: $errorMessage) {
                let files = try picked.get()
                read(files.map { file in { .file(file) } })
            }
        }
        .onDrop(of: [.fileURL, .image], isTargeted: $isDropTarget) { providers in
            read(providers.map { provider in { try await QRImage(provider) } })
            return !providers.isEmpty
        }
        .onPasteCommand(of: [.fileURL, .image]) { providers in
            read(providers.map { provider in { try await QRImage(provider) } })
        }
        .asksToReplaceACode($agreement, title: "Replace one-time codes?") { agreement in
            "\(agreement.titles.formatted(.list(type: .and))) \(agreement.titles.count == 1 ? "has another one-time code" : "have other one-time codes"). If you go on, the old ones are only in the backup made now."
        } replace: { agreement in
            save(replacing: agreement.codes)
        } extra: { _ in }
        .errorAlert($errorMessage)
        .onChange(of: transfer.isReading) { _, isReading in
            if !isReading { announce(outcome) }
        }
    }

    private func read(_ images: [@Sendable () async throws -> QRImage]) {
        notice = nil
        transfer.read(images)
    }

    /// What the last pictures gave, for VoiceOver.
    private var outcome: String {
        ([transfer.rows.isEmpty ? nil : Self.accounts(transfer.rows.count), missing] + transfer.problems.map(\.message))
            .compactMap(\.self).joined(separator: " ")
    }

    private static func accounts(_ count: Int) -> String { count == 1 ? "1 account." : "\(count) accounts." }

    private var missing: String? {
        transfer.read < transfer.total
            ? "\(transfer.read) of \(transfer.total) pictures. Add the others too, or their accounts are missing here." : nil
    }

    @ViewBuilder private var content: some View {
        if let count = transfer.savedCodes {
            VKMessage(title: count == 1 ? "1 code saved" : "\(count) codes saved",
                      message: "Compare one of them with your phone before you remove anything there. "
                        + "Then delete the pictures, also on your phone: who has one can make your codes.",
                      systemImage: "checkmark.circle")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if transfer.rows.isEmpty {
            VStack(spacing: VKSpace.md) {
                VKMessage(title: "Add pictures of the transfer codes",
                          message: "In Google Authenticator, choose Transfer accounts, then Export accounts. Take a picture of each QR code, "
                            + "and drop, paste or choose the pictures here. They are read on this Mac and not kept.",
                          systemImage: "qrcode.viewfinder")
                problems
                Button("Choose Pictures…") { picks = true }
                    .buttonStyle(.vkPrimary)
                    .disabled(transfer.isReading)
                if transfer.isReading { ProgressView().controlSize(.small) }
            }
            .padding(VKSpace.lg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(isDropTarget ? VKSurface.hover : .clear)
        } else {
            list
        }
    }

    @ViewBuilder private var problems: some View {
        ForEach(transfer.problems, id: \.self) { problem in
            warning(problem.message)
        }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(VKTextColor.warning)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var list: some View {
        List {
            if let missing { warning(missing) }
            if let notice { warning(notice) }
            problems
            Section {
                ForEach(transfer.rows) { row in
                    CodeTransferRow(row: row, transfer: transfer, logins: logins, onActivity: session.noteActivity)
                }
            } header: {
                Text("Where each code goes")
            }
        }
        .disabled(transfer.isSaving)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if transfer.savedCodes != nil {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { transfer.close() }
            }
        } else {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", role: .cancel) { transfer.close() }
                    .disabled(transfer.isSaving)
            }
            if !transfer.rows.isEmpty {
                // At the leading end of the sheet's buttons.
                ToolbarItem(placement: .destructiveAction) {
                    Button(transfer.isReading ? "Reading…" : "Add Pictures…") { picks = true }
                        .disabled(transfer.isReading || transfer.isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    let count = transfer.chosenCount
                    Button(transfer.isSaving ? "Saving…" : count == 1 ? "Save 1 Code" : "Save \(count) Codes") { save() }
                        .disabled(count == 0 || transfer.isSaving || transfer.isReading)
                }
            }
        }
    }

    private func save(replacing agreed: [UUID: String] = [:]) {
        notice = nil
        Task {
            do {
                switch try await transfer.save(replacing: agreed) {
                case .saved(let count): announce(count == 1 ? "1 code saved" : "\(count) codes saved")
                case .vaultChanged: notice = "A login changed meanwhile, so nothing was saved yet. Check the list, then save again."
                case .asksToReplace(let ids):
                    let asked = ids.compactMap { id in logins.first { $0.id == id } }
                    agreement = Agreement(titles: asked.map { "“\($0.displayTitle)”" },
                                          codes: Dictionary(asked.map { ($0.id, $0.totpSecret.value) }) { first, _ in first })
                }
            } catch {
                errorMessage = ErrorText.message(for: error)
            }
        }
    }
}

/// One account of the phone, and a menu with where its code goes.
private struct CodeTransferRow: View {
    let row: CodeTransferImport.Row
    let transfer: CodeTransferImport
    let logins: [Credential]
    let onActivity: () -> Void

    @State private var searches = false
    @State private var query = ""
    @State private var found: UUID?

    private static let shownSuggestions = 6

    private var title: String { row.account.shownIssuer ?? row.account.shownName ?? "Not named" }

    var body: some View {
        HStack(spacing: VKSpace.sm) {
            MonogramAvatar(title: title, seed: title, size: .small)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: title)
                    .lineLimit(1)
                if row.account.shownIssuer != nil, let name = row.account.shownName {
                    Text(verbatim: name)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let note {
                    Text(note)
                        .font(.callout)
                        .foregroundStyle(row.code == nil ? VKTextColor.warning : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let code = row.code { destination(code) }
        }
        .padding(.vertical, VKSpace.xxs)
    }

    private var note: String? {
        switch row.account.code {
        case .failure(.counterBased): return "Counts up with each use. VaultKeep makes only codes that change with time."
        case .failure(.unsupported): return "VaultKeep cannot make codes of this kind."
        case .failure: return "The key is missing or damaged."
        case .success(let code):
            if let holder = transfer.holder(of: code, in: logins) { return "Already in “\(holder.displayTitle)”." }
            if case .login(let id) = row.target, let login = logins.first(where: { $0.id == id }) {
                return login.totpSecret.value.isEmpty ? nil : "This login has another code. You are asked before it is replaced."
            }
            if row.target == .leaveOut, let best = code.bestLogin(in: logins), !best.totpSecret.value.isEmpty {
                return "“\(best.displayTitle)” has another code."
            }
            return nil
        }
    }

    private func destination(_ code: CodeSetup) -> some View {
        Menu {
            Picker("Goes to", selection: target) {
                ForEach(choices(for: code)) { login in
                    Text(verbatim: login.choiceLabel).tag(CodeTransferImport.Target.login(login.id))
                }
                Divider()
                Text("New Login").tag(CodeTransferImport.Target.newLogin)
                Text("Leave Out").tag(CodeTransferImport.Target.leaveOut)
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Button("Other Login…") { searches = true }
        } label: {
            Text(verbatim: chosenLabel)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(width: VKLayout.codeTargetWidth, alignment: .trailing)
        .accessibilityLabel("Where the code of \(title) goes")
        .accessibilityValue(chosenLabel)
        .popover(isPresented: $searches, arrowEdge: .bottom) { search }
    }

    private var target: Binding<CodeTransferImport.Target> {
        Binding(get: { row.target }, set: { transfer.choose($0, for: row.id) })
    }

    private var chosenLabel: String {
        switch row.target {
        case .leaveOut: "Leave Out"
        case .newLogin: "New Login"
        case .login(let id): logins.first { $0.id == id }?.choiceLabel ?? "Login is gone"
        }
    }

    /// The suggested logins no other row has, and the chosen one.
    private func choices(for code: CodeSetup) -> [Credential] {
        let free = logins.suggested(for: code).filter { !transfer.isTaken($0.id, except: row.id) }.prefix(Self.shownSuggestions)
        guard case .login(let id) = row.target, !free.contains(where: { $0.id == id }), let chosen = logins.first(where: { $0.id == id })
        else { return Array(free) }
        return free + [chosen]
    }

    private var search: some View {
        let free = logins.filter { !transfer.isTaken($0.id, except: row.id) }
        return VStack(spacing: VKSpace.sm) {
            LoginSearchList(query: $query, selection: $found, sections: [VKRowSection(title: nil, items: free.matching(ItemSearch(query)))],
                            loginCount: free.count, onActivity: onActivity)
            HStack {
                Spacer()
                Button("Choose") {
                    if let found { transfer.choose(.login(found), for: row.id) }
                    searches = false
                }
                .buttonStyle(.vkPrimary)
                .keyboardShortcut(.defaultAction)
                .disabled(found == nil)
            }
        }
        .padding(VKSpace.sm)
        .frame(width: VKLayout.promptWidth)
    }
}

extension CodeTransferImport.Problem {
    var message: String {
        switch self {
        case .notAnImage: "VaultKeep cannot read one of these as a picture."
        case .tooLarge: "A picture has more than 50 megapixels, so it was not read. Crop it to the QR code."
        case .noCode: "There is no QR code that can be read in one of the pictures. Take it again, closer and sharp."
        case .damaged: "A transfer code is damaged or incomplete. Nothing of it was taken."
        case .otherCode: "A picture shows another QR code. Put the code of one website into its login, in the editor."
        case .readBefore: "One of these pictures was read before."
        }
    }
}
#endif
