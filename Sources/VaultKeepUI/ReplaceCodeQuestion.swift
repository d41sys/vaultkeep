#if os(macOS)
import SwiftUI

extension View {
    /// Asks before a login's one-time code gives way to another one, or to none. `extra` adds answers of the caller's.
    func asksToReplaceACode<Question, Extra: View>(
        _ question: Binding<Question?>, title: String = "Replace the one-time code?", action: String = "Replace",
        message: @escaping (Question) -> String, replace: @escaping (Question) -> Void,
        @ViewBuilder extra: @escaping (Question) -> Extra
    ) -> some View {
        alert(title, isPresented: Binding(get: { question.wrappedValue != nil },
                                          set: { if !$0 { question.wrappedValue = nil } }),
              presenting: question.wrappedValue) { asked in
            Button(action, role: .destructive) { replace(asked) }
            extra(asked)
            Button("Cancel", role: .cancel) {}
        } message: { asked in
            Text(message(asked))
        }
    }
}
#endif
