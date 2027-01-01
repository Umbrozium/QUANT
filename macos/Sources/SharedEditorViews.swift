import AppKit
import SwiftUI

/// Plain text for transforms, lists and QR codes. AppKit substitutions would
/// change JSON, punctuation and the bytes a user expects to encode.
struct QPlainEditor: NSViewRepresentable {
    let title: String
    @Binding var text: String
    var editable = true
    var monospaced = false

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var buffer = QEditorBuffer()
        var binding: Binding<String>
        init(_ value: Binding<String>) { binding = value }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, editor.isEditable else { return }
            if buffer.replace(with: editor.string) { binding.wrappedValue = buffer.text }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        guard let editor = scroll.documentView as? NSTextView else { return scroll }
        editor.isRichText = false
        editor.importsGraphics = false
        editor.drawsBackground = false
        editor.textColor = .textColor
        editor.isContinuousSpellCheckingEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        if monospaced {
            editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
            editor.textContainerInset = NSSize(width: 7, height: 8)
        } else {
            editor.font = .systemFont(ofSize: NSFont.systemFontSize)
        }
        editor.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        context.coordinator.binding = $text
        let enabled = context.environment.isEnabled
        if editor.isEditable != (enabled && editable) { editor.isEditable = enabled && editable }
        if editor.isSelectable != enabled { editor.isSelectable = enabled }
        if editor.allowsUndo != editable { editor.allowsUndo = editable }
        editor.setAccessibilityLabel(title)
        // Leave selection and ongoing input method composition alone on a
        // binding echo. Reset the viewport only for a new external document.
        guard context.coordinator.buffer.replace(with: text) else { return }
        editor.string = text
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        scroll.contentView.scroll(to: .zero)
    }
}
