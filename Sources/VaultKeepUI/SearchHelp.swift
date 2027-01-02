#if os(macOS)
import SwiftUI

/// The "?" beside the search: what can be typed there besides words. Choosing a line puts it into the search.
struct SearchHelpButton: View {
    let onChoose: (String) -> Void
    @State private var isShown = false

    var body: some View {
        VKIconButton(title: "How to search", systemImage: "questionmark.circle") { isShown.toggle() }
            .popover(isPresented: $isShown, arrowEdge: .bottom) {
                SearchHelp { term in
                    isShown = false
                    onChoose(term)
                }
            }
    }
}

struct SearchHelp: View {
    let onChoose: (String) -> Void

    private struct Term: Identifiable {
        let example: String
        let meaning: String
        /// What is put into the search. A value that has to be typed is left out.
        let typed: String

        var id: String { example }

        init(_ example: String, _ meaning: String, typed: String? = nil) {
            self.example = example
            self.meaning = meaning
            self.typed = typed ?? example
        }
    }

    private static let terms = [
        Term("tag:work", "has a tag with “work” in it", typed: "tag:"),
        Term("site:github", "has “github” in a website", typed: "site:"),
        Term("user:ada", "has “ada” in the username or the name on the card", typed: "user:"),
        Term("title:bank", "has “bank” in the title", typed: "title:"),
        Term("kind:card", "is a login, note or card", typed: "kind:"),
        Term("is:favorite", "is a favorite"),
        Term("is:expiring", "is a card that ran out or soon does"),
        Term("has:code", "has a one-time code"),
        Term("has:note", "has a note"),
        Term("-tag:old", "leaves these out; works with words too", typed: "-"),
        Term("\"two words\"", "has the words side by side", typed: "\""),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            VKSelectableRows(sections: [VKRowSection(title: "Add to the search", items: Self.terms)], selection: nil,
                             onSelect: { onChoose($0.typed) }) { term, _ in
                HStack(spacing: VKSpace.sm) {
                    Text(term.example)
                        .monospaced()
                        .frame(width: VKLayout.labelWidth, alignment: .leading)
                    Text(term.meaning)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
            } menu: { _ in }
            Text("Put several side by side: tag:work -site:github")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, VKSpace.inset)
                .padding(.bottom, VKSpace.inset)
        }
        .padding(VKSpace.inset)
        .fixedSize()
    }
}
#endif
