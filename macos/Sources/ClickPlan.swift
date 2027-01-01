import AppKit

struct SystemClickPlan {
    static let maxTargets = 6
    static let maxActions = 30
    static let intervals = [500, 1000, 2000]
    let order: [Int]
    let intervalMS: Int
    private let buttonCount: Int

    init(buttons: Int, cycles: Int, intervalMS: Int) throws {
        guard (1...Self.maxTargets).contains(buttons), (1...(Self.maxActions / buttons)).contains(cycles),
              Self.intervals.contains(intervalMS) else {
            throw QError("Choose up to six buttons and no more than 30 clicks per run.")
        }
        self.buttonCount = buttons
        self.intervalMS = intervalMS
        order = (0..<(buttons * cycles)).map { $0 % buttons }
    }

    @MainActor static func countdown(pause: (Int) async throws -> Void, update: (Int) -> Void) async throws {
        for seconds in (1...5).reversed() {
            try Task.checkCancellation()
            update(seconds)
            try await pause(1000)
        }
        try Task.checkCancellation()
    }

    @MainActor static func wait(
        milliseconds: Int, now: () -> ContinuousClock.Instant = { .now },
        sleep: (ContinuousClock.Instant) async throws -> Void = { try await Task.sleep(until: $0, clock: .continuous) },
        validate: () throws -> Void
    ) async throws {
        let until = now().advanced(by: .milliseconds(milliseconds))
        while now() < until {
            try Task.checkCancellation()
            try await sleep(min(until, now().advanced(by: .milliseconds(80))))
            try validate()
        }
        guard now() < until.advanced(by: .seconds(1)) else {
            throw QError("Stopped after an unexpected delay.")
        }
    }

    /// The demo shares the same schedule, with no AX objects or press closure.
    @MainActor func forEachClick(pause: (Int) async throws -> Void,
                                 action: (Int, Int) async throws -> Void) async throws {
        for (step, index) in order.enumerated() {
            try Task.checkCancellation()
            if step > 0 { try await pause(intervalMS) }
            try Task.checkCancellation()
            try await action(step + 1, index)
            try Task.checkCancellation()
        }
    }

    /// Run an immutable snapshot. Re-read the exact control before each press,
    /// even when the previous press succeeded at this same point.
    @MainActor func execute<Element>(
        _ targets: [SystemClickTarget<Element>], pause: (Int) async throws -> Void,
        read: (CGPoint) async throws -> SystemClickTarget<Element>, validate: () throws -> Void,
        now: () -> ContinuousClock.Instant = { .now },
        update: (Int) -> Void, press: @MainActor (SystemClickTarget<Element>) async throws -> Void
    ) async throws {
        guard targets.count == buttonCount, let first = targets.first,
              targets.allSatisfy({ $0.sameWindow(as: first) }) else {
            throw QError("The sequence must use buttons in one window.")
        }
        try await forEachClick(pause: pause) { step, index in
            try validate()
            let target = targets[index]
            let started = now()
            let current = try await read(target.point)
            try Task.checkCancellation()
            // A stalled Accessibility lookup must not trigger a late press
            // after the user has stopped waiting for the target to respond.
            guard started.duration(to: now()) < .seconds(1) else {
                throw QError("The target took too long to respond. Pick the button again.")
            }
            guard target.matches(current) else { throw QError("The button changed. Pick it again.") }
            update(step)
            try validate()
            try Task.checkCancellation()
            try await press(current)
        }
    }
}

/// Keep the exact AX objects as well as a point. A replaced control, a sheet or
/// a different app under the point must never receive the next action.
struct SystemClickTarget<Element: AnyObject>: Identifiable {
    let id = UUID()
    let point: CGPoint
    let windowNumber: Int
    let pid: pid_t
    let appName: String
    let label: String
    let window: Element
    let button: Element

    func sameWindow(as other: Self) -> Bool {
        pid == other.pid && windowNumber == other.windowNumber && CFEqual(window, other.window)
    }

    func matches(_ other: Self) -> Bool {
        sameWindow(as: other) && point == other.point && label == other.label && CFEqual(button, other.button)
    }
}

struct ClickSettings {
    var cycles = 3
    var intervalMS = 1000

    static func maxCycles(buttons: Int) -> Int { SystemClickPlan.maxActions / max(1, buttons) }

    mutating func limit(to buttons: Int) {
        cycles = min(cycles, Self.maxCycles(buttons: buttons))
    }

    func plan(buttons: Int) throws -> SystemClickPlan {
        try SystemClickPlan(buttons: buttons, cycles: cycles, intervalMS: intervalMS)
    }

    var interval: String { String(localized: "\((Double(intervalMS) / 1000).formatted()) s") }

    func summary(buttons: Int) -> String {
        let count = buttons * cycles
        let clicks = count == 1 ? String(localized: "1 click") : String(localized: "\(count) clicks")
        return buttons > 1 ? String(localized: "\(buttons) × \(cycles) = \(clicks)") : clicks
    }
}

enum ClickAppPolicy {
    static func allows(bundle: String?, pid: pid_t, current: pid_t, regular: Bool) -> Bool {
        guard regular, pid > 0, pid != current, let id = bundle?.lowercased(), !id.isEmpty else { return false }
        return !["com.apple.systempreferences", "com.apple.systemsettings", "com.apple.securityagent",
                 "com.apple.loginwindow", "com.apple.passwords", "com.apple.keychainaccess"].contains(id)
    }

    static func allows(_ app: NSRunningApplication) -> Bool {
        !app.isTerminated && allows(bundle: app.bundleIdentifier, pid: app.processIdentifier,
                                    current: ProcessInfo.processInfo.processIdentifier,
                                    regular: app.activationPolicy == .regular)
    }

    /// Activation is asynchronous. Give the app time to come forward before
    /// showing the five-second timer. Never follow a switch to an unrelated app.
    @MainActor static func waitForFocus<App: Equatable>(
        target: App, own: App, frontmost: () -> App?, active: () -> Bool, pause: (Int) async throws -> Void
    ) async throws {
        for attempt in 0...25 {
            try Task.checkCancellation()
            let front = frontmost()
            guard front == nil || front == own || front == target else { throw CancellationError() }
            if front == target, active() { return }
            if attempt < 25 { try await pause(80) }
        }
        throw QError("Couldn’t bring the app forward. Open its window and try again.")
    }
}
