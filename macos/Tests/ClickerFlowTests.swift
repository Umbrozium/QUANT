import Foundation

// Synthetic app identities and an injected clock only. No AX or input events.
@main
enum ClickerFlowTests {
    @MainActor static func main() async throws {
        let own: pid_t = 12
        func allowed(_ id: String?, _ pid: pid_t = 18, _ regular: Bool = true) -> Bool {
            ClickAppPolicy.allows(bundle: id, pid: pid, current: own, regular: regular)
        }
        precondition(allowed("test.counter"))
        precondition(!allowed(nil) && !allowed("") && !allowed("test.counter", own))
        precondition(!allowed("test.counter", -1) && !allowed("test.counter", 18, false))
        for name in ["SystemPreferences", "SystemSettings", "SecurityAgent", "LoginWindow", "Passwords", "KeychainAccess"] {
            precondition(!allowed("com.apple." + name))
        }

        precondition(QInputAccess.pointer.applicationTarget == nil)
        precondition(QInputAccess.buttons(bundleID: nil).applicationTarget == nil)
        precondition(QInputAccess.buttons(bundleID: "").applicationTarget == nil)
        let scoped = QInputAccess.buttons(bundleID: "test.counter").applicationTarget
        #if QUANT_AX_TARGETS
        if #available(macOS 27.3, *) { precondition(scoped == "test.counter") }
        else { precondition(scoped == nil) }
        #else
        precondition(scoped == nil)
        #endif

        try await activation()
        try await demo()
        try await editedSequence()
        try await waitChecks()
        try await sequenceChecks()
        print("clicker: app exclusions, focus, timing, cancellation, target identity and sequence checks passed.")
    }

    @MainActor static func activation() async throws {
        var elapsed = 0
        let pause: (Int) async throws -> Void = { elapsed += $0 }
        // The window server may briefly report no frontmost app, then an
        // app that isn't active yet. Neither should consume countdown time.
        try await ClickAppPolicy.waitForFocus(target: 17, own: 12, frontmost: {
            elapsed == 0 ? 12 : elapsed == 80 ? nil : 17
        }, active: { elapsed >= 240 }, pause: pause)
        var countdown = [Int]()
        try await SystemClickPlan.countdown(pause: pause) { _ in countdown.append(elapsed) }
        precondition(countdown == [240, 1240, 2240, 3240, 4240] && elapsed == 5240)

        elapsed = 0
        do {
            try await ClickAppPolicy.waitForFocus(target: 17, own: 12, frontmost: { 12 },
                                                   active: { false }, pause: pause)
            preconditionFailure("An inactive app was accepted.")
        } catch is QError {}
        precondition(elapsed == 2000)

        elapsed = 0
        do {
            try await ClickAppPolicy.waitForFocus(target: 17, own: 12,
                frontmost: { elapsed == 0 ? 12 : 42 }, active: { true }, pause: pause)
            preconditionFailure("An app switch was ignored.")
        } catch is CancellationError {}
        precondition(elapsed == 80)
    }

    @MainActor static func demo() async throws {
        let live = ClickSettings()
        var demo = live
        precondition(live.summary(buttons: 1) == "3 clicks" && live.intervalMS == 1000)
        demo.cycles = 4
        for delay in [500, 1000, 2000] {
            demo.intervalMS = delay
            let plan = try demo.plan(buttons: 1)
            var elapsed = 0, times = [Int]()
            try await plan.forEachClick(pause: { elapsed += $0 }) { step, index in
                precondition(step == times.count + 1 && index == 0)
                times.append(elapsed)
            }
            precondition(times == [0, delay, 2 * delay, 3 * delay])
        }
        precondition(live.cycles == 3 && live.intervalMS == 1000)
        let interrupted = Task {
            var counter = 0
            let plan = try demo.plan(buttons: 1)
            do {
                try await plan.forEachClick(pause: { _ in withUnsafeCurrentTask { $0?.cancel() } }) { step, _ in
                    counter = step
                }
                preconditionFailure("Demo resumed after Stop.")
            } catch is CancellationError {}
            return counter
        }
        let count = try await interrupted.value
        precondition(count == 1)
    }

    @MainActor static func editedSequence() async throws {
        var settings = ClickSettings(cycles: 30)
        for buttons in 1...6 {
            settings.limit(to: buttons)
            let plan = try settings.plan(buttons: buttons)
            precondition(plan.order.count == (30 / buttons) * buttons)
        }
        settings.limit(to: 1)
        precondition(settings.cycles == 5, "Removing a target increased its repeat count.")
        precondition(settings.summary(buttons: 2) == "2 × 5 = 10 clicks")

        typealias Target = SystemClickTarget<NSObject>
        let target = Target(point: .zero, windowNumber: 3, pid: 18, appName: "Demo", label: "+1",
                            window: NSObject(), button: NSObject())
        let replaced = Target(point: .zero, windowNumber: 3, pid: 18, appName: "Demo", label: "+1",
                              window: NSObject(), button: target.button)
        let plan = try settings.plan(buttons: 1)
        var presses = 0
        do {
            try await plan.execute([target], pause: { _ in }, read: { _ in presses == 0 ? target : replaced },
                                   validate: {}, update: { _ in }, press: { _ in presses += 1 })
            preconditionFailure("A replacement window received a press.")
        } catch is QError {}
        precondition(presses == 1)
    }

    @MainActor static func waitChecks() async throws {
        for duration in SystemClickPlan.intervals {
            let start = ContinuousClock.now
            var instant = start, validations = 0
            try await SystemClickPlan.wait(milliseconds: duration, now: { instant }, sleep: { deadline in
                precondition(deadline > instant && deadline - instant <= .milliseconds(80))
                instant = deadline
            }, validate: { validations += 1 })
            precondition(instant - start == .milliseconds(duration))
            precondition(validations == (duration + 79) / 80)
        }

        // A stalled machine must not continue a sequence after a long sleep.
        var instant = ContinuousClock.now
        do {
            try await SystemClickPlan.wait(milliseconds: 500, now: { instant }, sleep: { deadline in
                instant = deadline + .seconds(2)
            }, validate: {})
            preconditionFailure("An unexpected delay was accepted.")
        } catch is QError {}

        enum Stop: Error { case requested }
        instant = .now
        var sleeps = 0
        do {
            try await SystemClickPlan.wait(milliseconds: 2000, now: { instant }, sleep: { deadline in
                sleeps += 1
                instant = deadline
            }, validate: { throw Stop.requested })
            preconditionFailure("A stopped wait continued.")
        } catch Stop.requested {}
        precondition(sleeps == 1)
    }

    @MainActor static func sequenceChecks() async throws {
        typealias Target = SystemClickTarget<NSObject>
        let window = NSObject(), firstButton = NSObject(), secondButton = NSObject()
        func target(_ x: CGFloat, _ button: NSObject, window: NSObject, pid: pid_t = 18,
                    number: Int = 3, label: String = "Button") -> Target {
            Target(point: CGPoint(x: x, y: 1), windowNumber: number, pid: pid,
                   appName: "Demo", label: label, window: window, button: button)
        }
        let first = target(1, firstButton, window: window)
        let second = target(2, secondButton, window: window)
        let plan = try SystemClickPlan(buttons: 2, cycles: 2, intervalMS: 500)
        var reads = [CGFloat](), presses = [CGFloat](), steps = [Int](), pauses = [Int](), validations = 0
        try await plan.execute([first, second], pause: { pauses.append($0) }, read: { point in
            reads.append(point.x)
            return point.x == 1 ? first : second
        }, validate: { validations += 1 }, update: { steps.append($0) }, press: { presses.append($0.point.x) })
        precondition(reads == [1, 2, 1, 2] && presses == reads)
        precondition(steps == [1, 2, 3, 4] && pauses == [500, 500, 500] && validations == 8)

        let changes = [target(3, firstButton, window: window), target(1, NSObject(), window: window),
                       target(1, firstButton, window: window, label: "Changed"),
                       target(1, firstButton, window: window, pid: 19),
                       target(1, firstButton, window: window, number: 4),
                       target(1, firstButton, window: NSObject())]
        let single = try SystemClickPlan(buttons: 1, cycles: 1, intervalMS: 500)
        for changed in changes {
            do {
                try await single.execute([first], pause: { _ in }, read: { _ in changed }, validate: {},
                                         update: { _ in preconditionFailure("Updated a changed target") },
                                         press: { _ in preconditionFailure("Pressed a changed target") })
                preconditionFailure("A changed target was accepted.")
            } catch is QError {}
        }

        // Cancellation while a lookup is in flight must prevent the press,
        // even if the lookup itself returns a valid target.
        let cancelled = Task { @MainActor in
            do {
                try await single.execute([first], pause: { _ in }, read: { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return first
                }, validate: {}, update: { _ in preconditionFailure("Updated after Stop") },
                                         press: { _ in preconditionFailure("Pressed after Stop") })
                preconditionFailure("Cancellation was ignored.")
            } catch is CancellationError {}
        }
        try await cancelled.value

        var instant = ContinuousClock.now
        do {
            try await single.execute([first], pause: { _ in }, read: { _ in
                instant += .seconds(1)
                return first
            }, validate: {}, now: { instant }, update: { _ in preconditionFailure("Updated after timeout") },
                                    press: { _ in preconditionFailure("Pressed after timeout") })
            preconditionFailure("A late lookup was accepted.")
        } catch is QError {}
    }
}
