import AppKit
import Carbon.HIToolbox

// Test timestamps and unposted Quartz events in memory. No accessibility access.
@main
@MainActor
enum ClickRateTests {
    static func main() async throws {
        buttons()
        keys()
        let slow = ClickRate(value: 1, unit: .minute)!
        precondition(slow.interval == .seconds(60))
        precondition(ClickRate(value: 1, unit: .second)!.interval == .seconds(1))
        precondition(ClickRate(value: 90, unit: .minute)!.interval == .seconds(2) / 3)
        for unit in ClickRate.Unit.allCases {
            let maximum = unit == .second ? 30 : 1800
            for value in [Int.min, 0, maximum + 1, Int.max] {
                precondition(ClickRate(value: value, unit: unit) == nil)
            }
            precondition(ClickRate(value: maximum, unit: unit)!.interval == .seconds(1) / 30)
        }

        for limit in [-1, 0] {
            try await slow.run(limit: limit) { _ in preconditionFailure("Unexpected click") }
        }
        let start = ContinuousClock.now
        var calls = [Int]()
        try await slow.run(limit: 1) { calls.append($0) }
        precondition(calls == [1] && ContinuousClock.now - start < .seconds(1))

        try await pacing()
        try await cancellation(slow)
        print("Mouse and keyboard events, input guards, rates, pacing, limits, errors and cancellation passed.")
    }

    static func keys() {
        func key(_ code: Int, _ text: String, _ flags: NSEvent.ModifierFlags = [], held: Bool = false) -> ClickKey? {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                        windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                                        isARepeat: held, keyCode: CGKeyCode(code))!
            return ClickKey(event: event)
        }
        let germanZ = key(kVK_ANSI_Y, "z")!
        precondition(germanZ.title == "Z" && germanZ.id == kVK_ANSI_Y)
        precondition(key(kVK_ANSI_Minus, "ß")?.title == "ß")
        precondition(key(kVK_ANSI_Equal, "")?.title.isEmpty == false)
        precondition(key(kVK_ANSI_E, "e", held: true) == nil)
        for flag: NSEvent.ModifierFlags in [.command, .control, .option, .shift] {
            precondition(key(kVK_ANSI_E, "e", flag) == nil)
        }
        for code in [kVK_CapsLock, kVK_Function, kVK_VolumeUp, kVK_VolumeDown, kVK_Mute, 0x7f] {
            precondition(key(code, "") == nil)
        }
        let named = ClickKey.special + ClickKey.functions
        let namedIDs = Set((named + ClickKey.modifiers).map(\.id))
        precondition(namedIDs.count == named.count + ClickKey.modifiers.count)
        precondition(ClickKey.functions.count == 20 && ClickKey.modifiers.count == 8)
        for item in named { precondition(key(Int(item.id), "") == item) }
        let pad = key(kVK_ANSI_Keypad1, "1", .numericPad)!
        precondition(pad.events()!.down.flags.contains(.maskNumericPad))
        for item in named + [germanZ, pad, key(kVK_ANSI_E, "e")!] {
            let events = item.events()!
            precondition(events.down.type == .keyDown && events.up.type == .keyUp)
            for event in [events.down, events.up] {
                precondition(event.getIntegerValueField(.keyboardEventKeycode) == Int64(item.id))
            }
        }
        for modifier in ClickKey.modifiers {
            let events = modifier.events()!
            precondition(events.down.type == .flagsChanged && events.up.type == .flagsChanged)
            precondition(!events.down.flags.isEmpty && events.up.flags.isEmpty)
        }
        precondition(ClickKey.canSend(secure: false, flags: [], active: true, frontmost: true))
        precondition(!ClickKey.canSend(secure: true, flags: [], active: true, frontmost: true))
        precondition(!ClickKey.canSend(secure: false, flags: [], active: false, frontmost: true))
        precondition(!ClickKey.canSend(secure: false, flags: [], active: true, frontmost: false))
        for flag: CGEventFlags in [.maskShift, .maskControl, .maskCommand, .maskAlternate, .maskSecondaryFn] {
            precondition(!ClickKey.canSend(secure: false, flags: flag, active: true, frontmost: true))
        }
        selectedKeys()
    }

    static func selectedKeys() {
        // Build local NSEvents only. They are never posted or delivered to an app.
        func event(_ code: Int, _ text: String, type: NSEvent.EventType = .keyDown,
                   flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                             windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                             isARepeat: false, keyCode: CGKeyCode(code))!
        }
        let letters = [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F,
                       kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L,
                       kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
                       kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
                       kVK_ANSI_Y, kVK_ANSI_Z]
        let digits = [kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4,
                      kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        let keypad = [kVK_ANSI_Keypad0, kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3,
                      kVK_ANSI_Keypad4, kVK_ANSI_Keypad5, kVK_ANSI_Keypad6, kVK_ANSI_Keypad7,
                      kVK_ANSI_Keypad8, kVK_ANSI_Keypad9]
        let alphabet = Array(zip(letters, "abcdefghijklmnopqrstuvwxyz".map { String($0) }))
        let numbers = Array(zip(digits, "0123456789".map { String($0) }))
        for (code, text) in alphabet + numbers {
            let key = ClickKey(event: event(code, text))!
            precondition(key.id == code && key.title == text.uppercased())
            precondition(ClickKey(event: event(code, text, type: .keyUp)) == nil)
            let pair = key.events()!
            precondition(pair.down.type == .keyDown && pair.up.type == .keyUp)
            for item in [pair.down, pair.up] {
                precondition(item.getIntegerValueField(.keyboardEventKeycode) == Int64(code))
                precondition(item.flags.isEmpty)
                guard let local = NSEvent(cgEvent: item) else { preconditionFailure("Could not convert test key") }
                precondition(local.keyCode == key.id)
            }
        }
        for (code, text) in zip(keypad, "0123456789".map { String($0) }) {
            let key = ClickKey(event: event(code, text, flags: .numericPad))!
            let pair = key.events()!
            precondition(key.id == code && pair.down.flags.contains(.maskNumericPad) && pair.up.flags.contains(.maskNumericPad))
            precondition(pair.down.getIntegerValueField(.keyboardEventKeycode) == Int64(code))
        }
        let fnKeys: Set<CGKeyCode> = [CGKeyCode(kVK_LeftArrow), CGKeyCode(kVK_RightArrow),
                                     CGKeyCode(kVK_UpArrow), CGKeyCode(kVK_DownArrow)]
        let navigation: Set<CGKeyCode> = [CGKeyCode(kVK_Home), CGKeyCode(kVK_End), CGKeyCode(kVK_PageUp),
                                         CGKeyCode(kVK_PageDown), CGKeyCode(kVK_ForwardDelete)]
        let functions = Set(ClickKey.functions.map(\.id))
        for key in ClickKey.special + ClickKey.functions {
            let pair = key.events()!
            for item in [pair.down, pair.up] {
                precondition(item.getIntegerValueField(.keyboardEventKeycode) == Int64(key.id))
                precondition(item.flags.contains(.maskNumericPad) == (fnKeys.contains(key.id) || key.id == kVK_ANSI_KeypadEnter))
                precondition(item.flags.contains(.maskSecondaryFn) == (fnKeys.contains(key.id) || navigation.contains(key.id) || functions.contains(key.id)))
            }
        }
        for key in ClickKey.modifiers {
            let pair = key.events()!
            precondition(pair.down.getIntegerValueField(.keyboardEventKeycode) == Int64(key.id))
            precondition(pair.up.getIntegerValueField(.keyboardEventKeycode) == Int64(key.id))
            precondition(pair.down.type == .flagsChanged && pair.up.type == .flagsChanged && pair.up.flags.isEmpty)
        }
    }

    static func buttons() {
        // Create events in memory only. Never post them or request input access.
        let expected: [(ClickButton, CGEventType, CGEventType, Int64)] = [
            (.left, .leftMouseDown, .leftMouseUp, 0),
            (.right, .rightMouseDown, .rightMouseUp, 1),
            (.middle, .otherMouseDown, .otherMouseUp, 2),
            (.button4, .otherMouseDown, .otherMouseUp, 3),
            (.button5, .otherMouseDown, .otherMouseUp, 4),
        ]
        precondition(ClickButton.allCases == expected.map(\.0))
        let point = CGPoint(x: 12, y: 34)
        for (button, down, up, number) in expected {
            guard let events = button.events(at: point) else { preconditionFailure("Could not create test events") }
            precondition(events.down.type == down && events.up.type == up)
            for event in [events.down, events.up] {
                precondition(event.getIntegerValueField(.mouseEventButtonNumber) == number)
                precondition(event.getIntegerValueField(.mouseEventClickState) == 1)
                precondition(event.location == point && event.flags.isEmpty)
                // A local AppKit receiver must see the selected button as well.
                guard let local = NSEvent(cgEvent: event) else { preconditionFailure("Could not convert test event") }
                precondition(local.buttonNumber == Int(number) && local.clickCount == 1)
            }
        }
    }

    static func pacing() async throws {
        let rate = ClickRate(value: 20, unit: .second)!
        var times = [ContinuousClock.Instant]()
        try await rate.run(limit: 5) { ordinal in
            times.append(.now)
            precondition(ordinal == times.count)
            // Simulate missing several deadlines during a synchronous callback.
            if ordinal == 2 { Thread.sleep(forTimeInterval: 0.16) }
        }
        precondition(times.count == 5)
        for (previous, next) in zip(times, times.dropFirst()) {
            precondition(next - previous >= .milliseconds(38), "Back-to-back callbacks after lag")
        }
        precondition(times[2] - times[1] >= .milliseconds(205))
        precondition(times[4] - times[0] < .seconds(2))

        enum Stop: Error { case requested }
        var calls = [Int]()
        do {
            try await rate.run(limit: nil) { ordinal in
                calls.append(ordinal)
                if ordinal == 2 { throw Stop.requested }
            }
            preconditionFailure("Lost callback error")
        } catch Stop.requested {}
        precondition(calls == [1, 2])
    }

    static func cancellation(_ rate: ClickRate) async throws {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let task = Task {
            try await rate.run(limit: nil) { ordinal in
                precondition(ordinal == 1)
                signal.yield(())
            }
        }
        for await _ in started { break }
        signal.finish()
        let stop = ContinuousClock.now
        task.cancel()
        do {
            try await task.value
            preconditionFailure("Cancellation ignored")
        } catch is CancellationError {}
        precondition(ContinuousClock.now - stop < .seconds(1))

        let cancelled = Task {
            try await rate.run(limit: 1) { _ in preconditionFailure("Clicked after cancellation") }
        }
        cancelled.cancel()
        do {
            try await cancelled.value
            preconditionFailure("Pre-existing cancellation ignored")
        } catch is CancellationError {}
    }
}
