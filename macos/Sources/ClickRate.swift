import CoreGraphics
import Foundation

enum ClickButton: Int, CaseIterable {
    case left, right, middle, button4, button5

    var title: String {
        switch self {
        case .left: return String(localized: "Left button")
        case .right: return String(localized: "Right button")
        case .middle: return String(localized: "Middle button")
        case .button4: return String(localized: "Mouse button 4")
        case .button5: return String(localized: "Mouse button 5")
        }
    }

    // Quartz uses other-mouse events for the middle and additional buttons.
    // The button-number field distinguishes the additional USB buttons.
    func events(at point: CGPoint) -> (down: CGEvent, up: CGEvent)? {
        let types: (CGEventType, CGEventType, CGMouseButton, Int64)
        switch self {
        case .left: types = (.leftMouseDown, .leftMouseUp, .left, 0)
        case .right: types = (.rightMouseDown, .rightMouseUp, .right, 1)
        case .middle: types = (.otherMouseDown, .otherMouseUp, .center, 2)
        case .button4: types = (.otherMouseDown, .otherMouseUp, .center, 3)
        case .button5: types = (.otherMouseDown, .otherMouseUp, .center, 4)
        }
        guard let down = CGEvent(mouseEventSource: nil, mouseType: types.0,
                                 mouseCursorPosition: point, mouseButton: types.2),
              let up = CGEvent(mouseEventSource: nil, mouseType: types.1,
                               mouseCursorPosition: point, mouseButton: types.2) else { return nil }
        for event in [down, up] {
            event.flags = []
            event.setIntegerValueField(.mouseEventButtonNumber, value: types.3)
            event.setIntegerValueField(.mouseEventClickState, value: 1)
        }
        return (down, up)
    }
}

struct ClickRate {
    enum Unit: String, CaseIterable {
        case second, minute

        fileprivate var seconds: Int { self == .second ? 1 : 60 }
    }

    let value: Int
    let unit: Unit

    init?(value: Int, unit: Unit) {
        guard (1...(30 * unit.seconds)).contains(value) else { return nil }
        self.value = value
        self.unit = unit
    }

    var interval: Duration { .seconds(unit.seconds) / value }

    @MainActor
    func run(limit: Int?, click: (Int) throws -> Void) async throws {
        let count = limit ?? Int.max
        guard count > 0 else { return }
        let clock = ContinuousClock()
        let period = interval
        let jitter = min(period / 4, .milliseconds(10))
        var deadline = clock.now
        for ordinal in 1...count {
            try Task.checkCancellation()
            // Keep the original cadence through small timer delays, but start
            // a new period after a late wake instead of catching up in bursts.
            let start = clock.now
            if start - deadline > jitter { deadline = start }
            try click(ordinal)
            if ordinal == count { return }

            deadline += period
            let now = clock.now
            if now >= deadline { deadline = now + period }
            try await clock.sleep(until: deadline, tolerance: .milliseconds(1))
        }
    }
}
