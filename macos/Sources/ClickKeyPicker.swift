import Carbon.HIToolbox
import SwiftUI

/// Only this control, while focused and explicitly armed, reads a key.
/// A separate menu also works for keys intercepted by macOS, such as F3.
struct ClickKeyPicker: View {
    @Binding var key: ClickKey?
    @Binding var choosing: Bool

    var body: some View {
        HStack(spacing: 10) {
            Text("Key")
            KeyButton(key: $key, choosing: $choosing)
                .frame(minWidth: 150, idealWidth: 164, maxWidth: 210, minHeight: 24)
            if choosing {
                Button("Cancel") { choosing = false }
            } else {
                Menu("Special keys") {
                    choices(ClickKey.special)
                    Divider()
                    Menu("Function keys") { choices(ClickKey.functions) }
                    Menu("Modifier keys") { choices(ClickKey.modifiers) }
                }.fixedSize()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            choosing = false
        }
        .onDisappear { choosing = false }
    }

    private func choices(_ keys: [ClickKey]) -> some View {
        ForEach(keys) { item in
            Button { key = item } label: { Text(verbatim: item.title) }
        }
    }
}

private struct KeyButton: NSViewRepresentable {
    @Binding var key: ClickKey?
    @Binding var choosing: Bool

    func makeNSView(context: Context) -> ButtonView {
        let view = ButtonView()
        view.bezelStyle = .rounded
        view.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: nil)
        view.imagePosition = .imageLeading
        view.target = view
        view.action = #selector(ButtonView.toggle)
        return view
    }

    func updateNSView(_ view: ButtonView, context: Context) {
        view.isEnabled = context.environment.isEnabled
        view.picker = self
        view.title = choosing ? String(localized: "Press a key…") : key?.title ?? String(localized: "Choose key…")
        view.setAccessibilityHelp(String(localized: "Press one key without a shortcut. Escape cancels."))
    }

    final class ButtonView: NSButton {
        var picker: KeyButton?
        override var acceptsFirstResponder: Bool { true }

        @objc func toggle() {
            guard isEnabled, let picker else { return }
            if picker.choosing { picker.choosing = false }
            else if window?.makeFirstResponder(self) == true { picker.choosing = true }
        }

        override func resignFirstResponder() -> Bool {
            guard super.resignFirstResponder() else { return false }
            if picker?.choosing == true { picker?.choosing = false }
            return true
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            consume(event) || super.performKeyEquivalent(with: event)
        }

        override func keyDown(with event: NSEvent) {
            if !consume(event) && !event.isARepeat { super.keyDown(with: event) }
        }

        private func consume(_ event: NSEvent) -> Bool {
            guard isEnabled, let picker, picker.choosing, window?.firstResponder === self,
                  window?.isKeyWindow == true, event.type == .keyDown else { return false }
            if event.isARepeat { return true }
            if event.keyCode == kVK_Escape {
                picker.choosing = false
            } else if let key = ClickKey(event: event) {
                picker.key = key
                picker.choosing = false
            } else {
                title = String(localized: "One key only…")
            }
            return true
        }
    }
}
