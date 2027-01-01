import AppKit
import Carbon.HIToolbox

/// One local, physical key. Its label is only for display. Replaying a key
/// never uses the clipboard, an input monitor, or a string of typed text.
struct ClickKey: Identifiable, Equatable {
    let id: CGKeyCode
    let title: String
    private let flags: CGEventFlags
    private let modifier: Bool

    private init(_ code: Int, _ title: String, flags: CGEventFlags = [], modifier: Bool = false) {
        self.id = CGKeyCode(code)
        self.title = title
        self.flags = flags
        self.modifier = modifier
    }

    static let special: [Self] = [
        .init(kVK_Space, String(localized: "Space")),
        .init(kVK_Return, "↩ Return"),
        .init(kVK_ANSI_KeypadEnter, String(localized: "Keypad Enter"), flags: .maskNumericPad),
        .init(kVK_Tab, "⇥ Tab"),
        .init(kVK_Escape, "⎋ Esc"),
        .init(kVK_Delete, "⌫ Backspace"),
        .init(kVK_ForwardDelete, String(localized: "Forward Delete"), flags: .maskSecondaryFn),
        .init(kVK_LeftArrow, "←", flags: [.maskSecondaryFn, .maskNumericPad]),
        .init(kVK_RightArrow, "→", flags: [.maskSecondaryFn, .maskNumericPad]),
        .init(kVK_UpArrow, "↑", flags: [.maskSecondaryFn, .maskNumericPad]),
        .init(kVK_DownArrow, "↓", flags: [.maskSecondaryFn, .maskNumericPad]),
        .init(kVK_Home, String(localized: "Home"), flags: .maskSecondaryFn),
        .init(kVK_End, String(localized: "End"), flags: .maskSecondaryFn),
        .init(kVK_PageUp, String(localized: "Page Up"), flags: .maskSecondaryFn),
        .init(kVK_PageDown, String(localized: "Page Down"), flags: .maskSecondaryFn),
    ]

    static let functions: [Self] = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ].enumerated().map { Self($0.element, "F\($0.offset + 1)", flags: .maskSecondaryFn) }

    // Choose modifiers explicitly. A held shortcut must never be recorded.
    static let modifiers: [Self] = [
        (kVK_Shift, kVK_RightShift, "⇧ Shift", CGEventFlags.maskShift),
        (kVK_Option, kVK_RightOption, "⌥ Option", .maskAlternate),
        (kVK_Command, kVK_RightCommand, "⌘ Command", .maskCommand),
        (kVK_Control, kVK_RightControl, "⌃ Control", .maskControl)
    ].flatMap { left, right, name, flag in
        [Self(left, String(localized: "Left \(name)"), flags: flag, modifier: true),
         Self(right, String(localized: "Right \(name)"), flags: flag, modifier: true)]
    }

    init?(event: NSEvent) {
        guard event.type == .keyDown, !event.isARepeat,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return nil }
        let code = Int(event.keyCode)
        if let named = Self.special.first(where: { $0.id == event.keyCode }) ??
            Self.functions.first(where: { $0.id == event.keyCode }) {
            self = named
            return
        }
        guard code < 0x7f, ![kVK_CapsLock, kVK_Function, kVK_Mute, kVK_VolumeDown, kVK_VolumeUp].contains(code),
              !Self.modifiers.contains(where: { $0.id == event.keyCode }) else { return nil }
        let chars = event.charactersIgnoringModifiers ?? ""
        let label: String
        if chars.count == 1, chars.rangeOfCharacter(from: .controlCharacters.union(.whitespacesAndNewlines)) == nil,
           !chars.unicodeScalars.contains(where: { (0xF700...0xF8FF).contains($0.value) }) {
            label = chars.uppercased().count == 1 ? chars.uppercased() : chars
        } else {
            // Dead keys and alternate input sources can produce no character.
            label = String(localized: "Key \(code)")
        }
        if event.modifierFlags.contains(.numericPad) {
            self.init(code, String(localized: "Keypad \(label)"), flags: .maskNumericPad)
        } else {
            self.init(code, label)
        }
    }

    func events() -> (down: CGEvent, up: CGEvent)? {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: id, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: id, keyDown: false) else { return nil }
        if modifier {
            down.type = .flagsChanged
            up.type = .flagsChanged
        }
        down.flags = flags
        up.flags = modifier ? [] : flags
        return (down, up)
    }

    static func canSend(secure: Bool, flags: CGEventFlags, active: Bool, frontmost: Bool) -> Bool {
        let held: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn]
        return active && frontmost && !secure && flags.intersection(held).isEmpty
    }
}
