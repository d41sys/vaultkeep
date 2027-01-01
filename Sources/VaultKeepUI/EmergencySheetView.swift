#if os(macOS)
import PDFKit
import SwiftUI
import VaultCore
import VaultPlatform

/// The page to print on the left, as it will be, and what goes on it on the right.
struct EmergencySheetView: View {
    let sheet: EmergencySheet
    let items: [Credential]
    @State private var password = ""
    @State private var search = ""
    @State private var printing = PrintPanel()
    @FocusState private var isTyping: Bool

    var body: some View {
        VStack(spacing: 0) {
            Text("Emergency Sheet")
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, VKSpace.lg)
                .frame(height: VKLayout.headerHeight)
            Divider()
            HStack(spacing: 0) {
                pages
                Divider()
                VStack(alignment: .leading, spacing: VKSpace.md) {
                    Text("Print this page and keep it in a safe place. Write the master password on it by hand.")
                    Text("Nothing on it is secret until you add items. Save as PDF in the print window makes a file that is not encrypted.")
                        .foregroundStyle(.secondary)
                    Divider()
                    if sheet.showsItems { choice } else { question }
                }
                .fixedSize(horizontal: false, vertical: !sheet.showsItems)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(VKSpace.lg)
            }
            VKActionBar(actions: [
                VKAction(title: "Print…", systemImage: "printer", shortcut: .init("p", modifiers: .command)) {
                    if let document = sheet.document { printing.show(document) }
                },
                VKAction(title: "Close", systemImage: "xmark", shortcut: .cancelAction, perform: sheet.close),
            ]) {
                VKBarTitle(title: pageCount == 1 ? "1 page" : "\(pageCount) pages", systemImage: "printer")
            }
        }
        .frame(width: VKLayout.sheetSize.width, height: VKLayout.sheetSize.height)
        // A lock takes the print window down with the sheet.
        .onDisappear(perform: printing.close)
    }

    private var pageCount: Int { sheet.document?.pageCount ?? 0 }

    private var pages: some View {
        ScrollView {
            VStack(spacing: VKSpace.md) {
                ForEach(0..<pageCount, id: \.self) { index in
                    if let page = sheet.document?.page(at: index) { PrintedPage(page: page, number: index + 1, count: pageCount) }
                }
            }
            .padding(VKSpace.lg)
        }
        .frame(width: VKLayout.printedPageWidth + 2 * VKSpace.lg)
        .background(VKSurface.subtle)
    }

    private var question: some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            Text("Add items")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text("Up to \(EmergencySheet.maxItems) items can be printed in full, with their passwords. Type the master password to choose them.")
                .foregroundStyle(.secondary)
            SecureField("Master password", text: $password)
                .vkField("Master password")
                .focused($isTyping)
                .onSubmit(check)
                .disabled(sheet.isChecking)
            if let problem = sheet.problem {
                Text((problem as? VaultError) == .wrongPasswordOrCorrupted ? "This is not the master password." : ErrorText.message(for: problem))
                    .foregroundStyle(VKTextColor.warning)
            }
            Button(sheet.isChecking ? "Checking…" : "Choose Items", action: check)
                .buttonStyle(.vkSecondary)
                .disabled(password.isEmpty || sheet.isChecking)
        }
    }

    private var choice: some View {
        let chosen = Set(sheet.chosen), isFull = chosen.count == EmergencySheet.maxItems
        let found = search.isEmpty ? items : items.filter {
            $0.displayTitle.localizedStandardContains(search) || $0.username.value.localizedStandardContains(search)
        }
        return VStack(alignment: .leading, spacing: VKSpace.xs) {
            HStack {
                Text("Items on the page")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text("\(chosen.count) of \(EmergencySheet.maxItems)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            TextField("Find items", text: $search)
                .vkField("Find items")
            List(found) { item in
                Toggle(isOn: Binding(get: { chosen.contains(item.id) }, set: { _ in sheet.toggle(item.id) })) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(item.displayTitle)
                        if !item.username.value.isEmpty {
                            Text(item.username.value)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                }
                .disabled(isFull && !chosen.contains(item.id))
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
    }

    private func check() {
        guard !password.isEmpty else { return }
        sheet.check(password)
        password = ""
    }
}

/// A picture of the page: nothing of it can be selected or copied.
private struct PrintedPage: View {
    let page: PDFPage
    let number: Int
    let count: Int
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let size = page.bounds(for: .mediaBox).size, height = VKLayout.printedPageWidth * size.height / max(size.width, 1)
        Image(nsImage: page.thumbnail(of: CGSize(width: VKLayout.printedPageWidth * displayScale, height: height * displayScale), for: .mediaBox))
            .resizable()
            .frame(width: VKLayout.printedPageWidth, height: height)
            .background(.white)
            .overlay { Rectangle().strokeBorder(.separator) }
            .accessibilityLabel("Page \(number) of \(count)")
            .accessibilityValue(page.string ?? "")
    }
}

/// The system's print window on the sheet.
@MainActor
private final class PrintPanel {
    private weak var window: NSWindow?

    func show(_ document: PDFDocument) {
        guard let window = NSApp.keyWindow, window.attachedSheet == nil,
              let operation = document.printOperation(for: .shared, scalingMode: .pageScaleToFit, autoRotate: false) else { return }
        operation.jobTitle = "VaultKeep Emergency Sheet"
        self.window = window
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    func close() {
        guard let window, let panel = window.attachedSheet else { return }
        window.endSheet(panel, returnCode: .cancel)
    }
}
#endif
