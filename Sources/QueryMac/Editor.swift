import SwiftUI
import QueryCore

/// Acesso ao editor aberto: seleção para executar e inserção de nomes de campo.
@MainActor final class EditorHandle {
    weak var view: NSTextView?
    var selection: NSRange { view?.selectedRange() ?? NSRange(location: 0, length: 0) }
    func insert(_ s: String) {
        guard let view else { return }
        view.window?.makeFirstResponder(view)
        view.insertText(s, replacementRange: view.selectedRange())
    }
}

/// Editor monoespaçado com cores de SQL e busca (⌘F).
struct SQLEditor: NSViewRepresentable {
    var text: String
    let handle: EditorHandle
    let onChange: (String) -> Void

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: SQLEditor
        init(_ p: SQLEditor) { parent = p }
        func textDidChange(_ n: Notification) {
            guard let v = n.object as? NSTextView else { return }
            SQLEditor.color(v); parent.onChange(v.string)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let s = NSTextView.scrollableTextView(), v = s.documentView as! NSTextView
        v.delegate = context.coordinator
        v.allowsUndo = true; v.isRichText = false; v.font = Self.font
        v.textContainerInset = NSSize(width: 6, height: 8)
        v.usesFindBar = true; v.isIncrementalSearchingEnabled = true
        v.isAutomaticQuoteSubstitutionEnabled = false; v.isAutomaticDashSubstitutionEnabled = false
        v.isAutomaticTextReplacementEnabled = false; v.isAutomaticSpellingCorrectionEnabled = false
        v.isContinuousSpellCheckingEnabled = false; v.isGrammarCheckingEnabled = false; v.isAutomaticLinkDetectionEnabled = false
        v.setAccessibilityLabel("SQL")
        v.string = text; Self.color(v)
        v.setSelectedRange(NSRange(location: 0, length: 0))
        handle.view = v
        DispatchQueue.main.async { v.window?.makeFirstResponder(v) }
        return s
    }
    func updateNSView(_ s: NSScrollView, context: Context) {
        context.coordinator.parent = self
        let v = s.documentView as! NSTextView
        handle.view = v
        // Durante a composição de acento o texto da tela ainda não é o definitivo.
        guard !v.hasMarkedText(), v.string != text else { return }
        v.string = text; Self.color(v); v.undoManager?.removeAllActions(withTarget: v.textStorage as Any)
    }
    static let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    static func color(_ v: NSTextView) {
        guard let st = v.textStorage, !v.hasMarkedText() else { return }
        st.beginEditing()
        st.setAttributes([.font: font, .foregroundColor: NSColor.labelColor], range: NSRange(location: 0, length: st.length))
        // Acima disso colorir a cada tecla trava; o texto fica sem cor.
        if st.length < 200_000 {
            for t in SQLText.tokens(st.string) where NSMaxRange(t.range) <= st.length {
                let c: NSColor? = switch t.kind { case .keyword: .systemBlue; case .string: .systemRed; case .number: .systemOrange; case .comment: .secondaryLabelColor; case .macro: .systemPurple; case .word, .symbol: nil }
                if let c { st.addAttribute(.foregroundColor, value: c, range: t.range) }
            }
        }
        st.endEditing()
        v.typingAttributes = [.font: font, .foregroundColor: NSColor.labelColor]
    }
}
