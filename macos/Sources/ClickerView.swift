import AppKit
import SwiftUI

@MainActor
struct AutoClickerView: View {
    @StateObject private var clicker = PointerClicker()
    @State private var speed = "5"
    @State private var unit: ClickRate.Unit = .second
    @State private var keyboard = false
    @State private var button: ClickButton = .left
    @State private var key: ClickKey?
    @State private var choosing = false
    @State private var limited = false
    @State private var count = "100"
    @State private var granted = QInputAccess.pointer.granted
    @State private var advanced = false

    private func positiveInteger(_ text: String) -> Int? {
        guard text.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(text), value > 0 else { return nil }
        return value
    }

    private var rate: ClickRate? {
        positiveInteger(speed).flatMap { ClickRate(value: $0, unit: unit) }
    }

    private var limit: Int? { limited ? positiveInteger(count) : nil }

    private var action: PointerClicker.Action? {
        keyboard ? key.map(PointerClicker.Action.keyboard) : .mouse(button)
    }

    private var validation: String? {
        if rate == nil {
            return unit == .second
                ? String(localized: "Enter a whole number from 1 to 30 per second.")
                : String(localized: "Enter a whole number from 1 to 1,800 per minute.")
        }
        if limited && limit == nil { return String(localized: "Enter a positive repeat count.") }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if advanced {
                Button("Back to auto clicker", systemImage: "chevron.left") { advanced = false }
                    .buttonStyle(.link)
                ButtonSequenceView()
            } else {
                settings
                if keyboard {
                    Text("Choose one key or use Special keys. Press Start, then click inside the target app within 3 seconds. Keep the pointer still and the app in front.")
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Press Start, then hover over a spot in another app’s window within 3 seconds. Keep the pointer still to repeat the selected click.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                Label("Hold Control or move the pointer to stop.", systemImage: "stop.circle")
                    .font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                if !granted {
                    QAccessibilitySetup(granted: $granted, access: .pointer)
                }
                actions
                Divider()
                Button("Advanced button sequences", systemImage: "chevron.right") { advanced = true }
                    .buttonStyle(.link).font(.callout).disabled(clicker.busy)
            }
        }
        .onAppear { granted = QInputAccess.pointer.granted }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            granted = QInputAccess.pointer.granted
            if !granted && clicker.busy { clicker.stop() }
        }
        .onReceive(QSession.interruptionsPublisher) { _ in clicker.stop() }
        .onDisappear { clicker.stop() }
    }

    private var settings: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Repeat", selection: $keyboard) {
                    Text("Mouse").tag(false)
                    Text("Keyboard").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 240)
                if keyboard {
                    ClickKeyPicker(key: $key, choosing: $choosing)
                } else {
                    Picker("Mouse button", selection: $button) {
                        ForEach(ClickButton.allCases, id: \.self) { button in
                            Text(button.title).tag(button)
                        }
                    }
                }
                HStack {
                    Text(keyboard ? String(localized: "Key presses") : String(localized: "Clicks")).fontWeight(.medium)
                    TextField("5", text: $speed)
                        .accessibilityLabel("Repeat rate")
                        .frame(width: 72)
                    Picker("Time unit", selection: $unit) {
                        Text("Per second").tag(ClickRate.Unit.second)
                        Text("Per minute").tag(ClickRate.Unit.minute)
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 200)
                }
                HStack {
                    Toggle("Stop after", isOn: $limited).toggleStyle(.checkbox)
                    TextField("100", text: $count)
                        .accessibilityLabel("Repeat limit")
                        .frame(width: 88).disabled(!limited)
                    if keyboard {
                        Text(limit == 1 ? String(localized: "key press") : String(localized: "key presses"))
                            .foregroundStyle(MacInk.hint)
                    } else {
                        Text(QLanguage.label(limit == 1 ? "click" : "clicks")).foregroundStyle(MacInk.hint)
                    }
                }
                if let validation {
                    Label(validation, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(MacInk.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .monospacedDigit().padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .disabled(clicker.busy)
    }

    private var actions: some View {
        HStack(spacing: 12) {
            if clicker.busy {
                Button("Stop", systemImage: "stop.fill", role: .destructive) { clicker.stop() }
                    .buttonStyle(.borderedProminent).tint(.red)
            } else {
                Button("Start", systemImage: "play.fill") {
                    granted = QInputAccess.pointer.granted
                    guard granted, !clicker.busy, !choosing, validation == nil, let rate, let action else { return }
                    clicker.start(rate: rate, limit: limit, action: action)
                }
                .buttonStyle(.borderedProminent).disabled(!granted || choosing || action == nil || validation != nil)
            }
            if !clicker.status.isEmpty {
                Text(clicker.status).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
