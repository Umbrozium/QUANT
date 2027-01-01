// AX exposes CF handles without Sendable annotations. Only the handle
// just revalidated goes back to the AX worker, with no overlapping use.
@preconcurrency import class ApplicationServices.AXUIElement
import SwiftUI

private typealias SequenceButton = SystemClickTarget<AXUIElement>

private extension SystemClickTarget where Element == AXUIElement {
    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func isOrdinaryButton(_ button: AXUIElement) -> Bool {
        guard attribute(button, kAXRoleAttribute) as? String == kAXButtonRole else { return false }
        var subrole: CFTypeRef?
        // An ordinary push button has no subrole. A communication failure
        // must not be mistaken for an absent subrole on a window control.
        let result = AXUIElementCopyAttributeValue(button, kAXSubroleAttribute as CFString, &subrole)
        return result == .attributeUnsupported || result == .noValue
    }

    // AX IPC can wait for an unresponsive app. Keep it off the main actor and
    // use short, per-object timeouts without changing global AX settings.
    static func find(at point: CGPoint, screenHeight: CGFloat, windowNumber: Int,
                     pid: pid_t, appName: String) async throws -> Self {
        try Task.checkCancellation()
        let app = AXUIElementCreateApplication(pid)
        // An app-scoped hit test can return a button behind another app's
        // floating window. Only accept the owner of the actual topmost control.
        let desktop = AXUIElementCreateSystemWide()
        var picked: AXUIElement?
        var owner: pid_t = -1
        var actions: CFArray?
        guard AXUIElementSetMessagingTimeout(app, 0.2) == .success,
              AXUIElementCopyElementAtPosition(desktop, Float(point.x), Float(screenHeight - point.y), &picked) == .success,
              let button = picked, AXUIElementGetPid(button, &owner) == .success, owner == pid,
              AXUIElementSetMessagingTimeout(button, 0.2) == .success,
              isOrdinaryButton(button),
              attribute(button, kAXEnabledAttribute) as? Bool == true,
              AXUIElementCopyActionNames(button, &actions) == .success,
              (actions as? [String])?.contains(kAXPressAction) == true else {
            throw QError("Choose an enabled button that supports macOS Accessibility.")
        }

        try Task.checkCancellation()
        guard let raw = attribute(button, kAXWindowAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID(),
              let top = attribute(button, kAXTopLevelUIElementAttribute), CFEqual(top, raw),
              let focused = attribute(app, kAXFocusedWindowAttribute), CFEqual(focused, raw) else {
            throw QError("The button must be in the active window. Sheets and dialogs are unavailable.")
        }
        let window = raw as! AXUIElement // Checked against AXUIElementGetTypeID above.
        guard AXUIElementSetMessagingTimeout(window, 0.2) == .success,
              attribute(window, kAXRoleAttribute) as? String == kAXWindowRole,
              attribute(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
              attribute(window, kAXModalAttribute) as? Bool == false else {
            throw QError("Choose a button in a standard application window.")
        }
        let names = [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { attribute(button, $0) as? String }
        guard let label = names.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw QError("Choose a button with an accessible label so you can review it first.")
        }
        return Self(point: point, windowNumber: windowNumber, pid: pid, appName: appName,
                    label: label, window: window, button: button)
    }

    static func press(_ button: AXUIElement) async throws {
        try Task.checkCancellation()
        // AXPress addresses only the reviewed button. Never fall back to a
        // synthetic mouse click or retry an action with an ambiguous result.
        guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
            throw QError("The button did not confirm the action. Check the target app before trying again.")
        }
    }
}

@MainActor
private final class ButtonSequence: ObservableObject {
    @Published private(set) var buttons: [SequenceButton] = []
    @Published private(set) var apps: [NSRunningApplication] = []
    @Published var settings = ClickSettings()
    @Published var demoSettings = ClickSettings()
    @Published private(set) var demoCount = 0
    @Published private(set) var status = ""
    @Published private(set) var detail = ""
    @Published var trusted = false
    @Published private(set) var reviewing = false
    @Published private var task: Task<Void, Never>?
    @Published private(set) var target: NSRunningApplication?
    private var panel: NSPanel?
    private var deadline = ContinuousClock.now
    private var watchingFocus = false
    var busy: Bool { task != nil }
    var canAdd: Bool { buttons.count < SystemClickPlan.maxTargets }
    var appName: String { target?.localizedName ?? target?.bundleIdentifier ?? "App" }

    var access: QInputAccess { .buttons(bundleID: target?.bundleIdentifier) }

    func checkAccess() {
        apps = NSWorkspace.shared.runningApplications.filter(ClickAppPolicy.allows).sorted {
            ($0.localizedName ?? "").localizedStandardCompare($1.localizedName ?? "") == .orderedAscending
        }
        if target?.isTerminated == true {
            if panel != nil { stop() }
            buttons = []
            target = nil
            if !busy { status = String(localized: "The selected app quit. Choose it again.") }
        }
        trusted = target != nil && access.granted
        if !trusted, panel != nil { stop() }
    }

    func changeMode() {
        guard !busy else { return }
        finish("")
        demoCount = 0
    }

    func remove(_ button: SequenceButton) {
        guard !busy else { return }
        buttons.removeAll { $0.id == button.id }
        if buttons.isEmpty { clear() } else { finish("") }
    }

    func clear() {
        guard !busy else { return }
        buttons = []
        target = nil
        trusted = false
        finish("")
    }

    func stop() {
        guard busy || panel != nil else { return }
        task?.cancel()
        finish(busy ? String(localized: "Stopped.") : "")
    }

    func activeAppChanged() {
        guard watchingFocus, NSWorkspace.shared.frontmostApplication != target else { return }
        if busy { stop() } else { finish(status) }
    }

    private func finish(_ message: String) {
        watchingFocus = false
        reviewing = false
        panel?.close()
        panel = nil
        task = nil
        status = message
        detail = ""
    }

    func edit() {
        guard !busy else { return }
        finish(status)
        NSApp.activate()
    }

    func startDemo() {
        guard !busy, panel == nil else { return }
        demoCount = 0
        status = String(localized: "Demo running")
        task = Task {
            do {
                let plan = try demoSettings.plan(buttons: 1)
                try await plan.forEachClick(pause: { ms in
                    try await SystemClickPlan.wait(milliseconds: ms, validate: {
                        if NSEvent.modifierFlags.contains(.control) { throw CancellationError() }
                    })
                }) { step, _ in
                    demoCount = step
                }
                finish(String(localized: "Demo complete"))
            } catch {
                if !Task.isCancelled { finish(error is CancellationError ? String(localized: "Stopped.") : error.localizedDescription) }
            }
        }
    }

    private func showStopPanel() throws {
        guard let screen = NSScreen.main else { throw QError("No screen available for the Stop control.") }
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 356, height: 118),
                             styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = String(localized: "QUANT Auto clicker")
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isMovableByWindowBackground = true
        let host = ClickPanelHost(rootView: ClickPanel(sequence: self))
        host.sizingOptions = []
        window.contentView = host
        let available = screen.visibleFrame.insetBy(dx: 14, dy: 14)
        let size = window.frame.size
        for y in [available.maxY - size.height, available.minY, available.midY - size.height / 2] {
            for x in [available.maxX - size.width, available.minX] {
                let frame = NSRect(x: x, y: y, width: size.width, height: size.height)
                if available.contains(frame) && !buttons.contains(where: { frame.contains($0.point) }) {
                    window.setFrameOrigin(frame.origin)
                    window.orderFrontRegardless()
                    panel = window
                    return
                }
            }
        }
        throw QError("Leave a corner of the screen free for the Stop control.")
    }

    private func validateRun() throws {
        try Task.checkCancellation()
        guard !NSEvent.modifierFlags.contains(.control) else { throw CancellationError() }
        guard ContinuousClock.now < deadline, let panel, panel.isVisible,
              panel.occlusionState.contains(.visible), !NSApp.isHidden else {
            throw QError("Stopped because the time limit expired or the Stop control was hidden.")
        }
        if watchingFocus {
            guard let target, target.isActive, NSWorkspace.shared.frontmostApplication == target else {
                throw QError("Stopped because the active app changed.")
            }
        }
    }

    private func pause(milliseconds: Int) async throws {
        try await SystemClickPlan.wait(milliseconds: milliseconds, validate: validateRun)
    }

    private func readButton(at point: CGPoint) async throws -> SequenceButton {
        try validateRun()
        let number = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        guard access.granted, let height = NSScreen.screens.first?.frame.maxY,
              let app = target, ClickAppPolicy.allows(app), app.isActive, number > 0 else {
            throw QError("Check Accessibility and keep the selected app in front.")
        }
        if let first = buttons.first, first.pid != app.processIdentifier || first.windowNumber != number {
            throw QError("Keep the original window in front. Clear the list to choose a different window.")
        }
        let picked = try await SequenceButton.find(at: point, screenHeight: height, windowNumber: number,
                                                   pid: app.processIdentifier, appName: appName)
        try validateRun()
        guard app.isActive, NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == number,
              buttons.first.map({ $0.sameWindow(as: picked) }) ?? true else {
            throw QError("The target window changed. Pick the button again.")
        }
        return picked
    }

    func select(_ app: NSRunningApplication) {
        guard !busy, buttons.isEmpty, ClickAppPolicy.allows(app) else { return }
        target = app
        trusted = access.granted
        finish("")
    }

    func begin(picking: Bool) {
        guard !busy, picking ? canAdd : !buttons.isEmpty else { return }
        checkAccess()
        guard trusted, let app = target, ClickAppPolicy.allows(app) else {
            finish(String(localized: "Choose an open app with Accessibility enabled."))
            return
        }
        finish(String(localized: "Preparing \(appName)…"))
        do {
            try showStopPanel()
        } catch {
            finish(error.localizedDescription)
            return
        }
        deadline = .now.advanced(by: .seconds(75))
        task = Task {
            do {
                try Task.checkCancellation()
                if !app.isActive {
                    guard NSApp.isActive else { throw CancellationError() }
                    NSApp.yieldActivation(to: app)
                    guard app.activate(from: .current, options: []) else {
                        throw QError("Couldn’t bring the app forward. Open its window and try again.")
                    }
                }
                try await ClickAppPolicy.waitForFocus(target: app, own: .current,
                    frontmost: { NSWorkspace.shared.frontmostApplication }, active: { app.isActive }, pause: pause)
                watchingFocus = true
                try await SystemClickPlan.countdown(pause: pause) { seconds in
                    status = picking ? String(localized: "Hover over a button · \(seconds) s") : String(localized: "Starting in \(seconds) s")
                    detail = picking ? String(localized: "Keep the pointer still. No click needed.") : settings.summary(buttons: buttons.count)
                }
                if picking {
                    status = String(localized: "Checking button…")
                    let picked = try await readButton(at: NSEvent.mouseLocation)
                    try Task.checkCancellation()
                    buttons.append(picked)
                    settings.limit(to: buttons.count)
                    review()
                } else {
                    let plan = try settings.plan(buttons: buttons.count)
                    try await plan.execute(buttons, pause: pause, read: readButton, validate: validateRun) { step in
                        status = String(localized: "Click \(step) of \(plan.order.count)")
                        detail = buttons[plan.order[step - 1]].label
                    } press: { current in
                        guard access.granted else { throw QError("Accessibility access was lost.") }
                        try validateRun()
                        try await SequenceButton.press(current.button)
                    }
                    finish(plan.order.count == 1 ? String(localized: "Completed 1 click.") : String(localized: "Completed \(plan.order.count) clicks."))
                }
            } catch {
                // A manual stop already dismissed the panel. Never touch a newer run.
                if !Task.isCancelled {
                    if error is CancellationError { finish(String(localized: "Stopped.")) }
                    else if watchingFocus, app.isActive { review(error: error.localizedDescription) }
                    else { finish(error.localizedDescription) }
                }
            }
        }
    }

    private func review(error: String = "") {
        status = error
        task = nil
        reviewing = true
        let height = error.isEmpty ? 122 + 24 * buttons.count : 148
        if let panel {
            let origin = panel.frame
            panel.setContentSize(NSSize(width: 356, height: height))
            let frame = NSRect(x: origin.minX, y: origin.maxY - panel.frame.height,
                               width: panel.frame.width, height: panel.frame.height)
            panel.setFrame(panel.constrainFrameRect(frame, to: panel.screen), display: true)
        }
    }
}

private final class ClickPanelHost: NSHostingView<ClickPanel> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Stay in the selected app while reviewing the labels. Capturing a button
/// never schedules a press. Start is a separate action with its own countdown.
private struct ClickPanel: View {
    @ObservedObject var sequence: ButtonSequence

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(sequence.appName).font(.headline).lineLimit(1)
                Spacer()
                if !sequence.reviewing {
                    Button("Stop", role: .destructive, action: sequence.stop)
                        .buttonStyle(.borderedProminent).tint(.red)
                } else {
                    Button("Done", action: sequence.stop)
                }
            }
            if !sequence.reviewing {
                Text(sequence.status).font(.title3.bold()).monospacedDigit().lineLimit(1)
                Text(sequence.detail).lineLimit(1)
                Text("Hold Control to stop.").font(.caption).foregroundStyle(MacInk.hint)
            } else if !sequence.status.isEmpty {
                Text(sequence.status).fixedSize(horizontal: false, vertical: true)
                Button("Back to QUANT", action: sequence.edit)
            } else {
                ForEach(Array(sequence.buttons.enumerated()), id: \.element.id) { index, button in
                    Text("\(index + 1).  \(button.label)").lineLimit(1).help(button.label)
                }
                Text("\(sequence.settings.summary(buttons: sequence.buttons.count)) · \(sequence.settings.interval) between clicks")
                    .foregroundStyle(MacInk.hint).font(.callout)
                HStack {
                    Button("Edit in QUANT", action: sequence.edit)
                    if sequence.canAdd {
                        Button("Add button") { sequence.begin(picking: true) }
                    }
                    Spacer()
                    Button("Start") { sequence.begin(picking: false) }
                        .buttonStyle(.borderedProminent)
                        .disabled(sequence.buttons.isEmpty)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct ClickTiming: View {
    @Binding var settings: ClickSettings
    let buttons: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(QLanguage.label(buttons == 1 ? "Clicks" : "Rounds"))
                Spacer()
                Text("\(settings.cycles)").monospacedDigit().bold()
                Stepper(QLanguage.label(buttons == 1 ? "Clicks" : "Rounds"), value: $settings.cycles,
                        in: 1...ClickSettings.maxCycles(buttons: buttons)).labelsHidden()
            }
            HStack {
                Text("Interval")
                Spacer()
                Picker("Interval between clicks", selection: $settings.intervalMS) {
                    ForEach(SystemClickPlan.intervals, id: \.self) { ms in
                        Text("\((Double(ms) / 1000).formatted()) s").tag(ms)
                    }
                }
                .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 188)
            }
            if buttons > 1 {
                Text("\(settings.summary(buttons: buttons)) in list order").font(.callout).foregroundStyle(MacInk.hint)
            }
        }
    }
}

struct ButtonSequenceView: View {
    @StateObject private var sequence = ButtonSequence()
    @State private var demo = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Mode", selection: $demo) {
                Text("App buttons").tag(false)
                Text("Try a demo").tag(true)
            }
            .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 320)
            .disabled(sequence.busy)
            .onChange(of: demo) { _, _ in sequence.changeMode() }

            if demo {
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Label("Practice counter", systemImage: "hand.tap").font(.headline)
                            Spacer()
                            Text("\(sequence.demoCount)").font(.title.bold()).monospacedDigit()
                        }
                        Text("Watch this counter go up at your chosen speed. No permissions or real clicks.")
                            .foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
                        ClickTiming(settings: $sequence.demoSettings, buttons: 1).disabled(sequence.busy)
                        HStack {
                            if sequence.busy { stop }
                            else { Button("Run demo", action: sequence.startDemo).buttonStyle(.borderedProminent) }
                            Text(sequence.status).font(.callout)
                        }
                    }.padding(8)
                }
            } else {
                targets
                if sequence.trusted {
                    controls
                } else if let app = sequence.target {
                    QAccessibilitySetup(granted: $sequence.trusted, access: sequence.access)
                        .id(app)
                }
                if !sequence.busy, !sequence.status.isEmpty {
                    Text(sequence.status).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear { sequence.checkAccess() }
        .onDisappear { sequence.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in sequence.checkAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in sequence.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in sequence.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in sequence.stop() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)) { _ in sequence.activeAppChanged() }
        .onReceive(QSession.interruptionsPublisher) { _ in sequence.stop() }
    }

    @ViewBuilder private var controls: some View {
        GroupBox {
            ClickTiming(settings: $sequence.settings, buttons: max(1, sequence.buttons.count))
                .padding(8)
        }
        .disabled(sequence.busy)
        if sequence.busy {
            HStack { stop; Text(sequence.status).monospacedDigit() }
        } else if !sequence.buttons.isEmpty {
            let count = sequence.buttons.count * sequence.settings.cycles
            Button(count == 1 ? String(localized: "Start · 1 click") : String(localized: "Start · \(count) clicks")) { sequence.begin(picking: false) }
                .buttonStyle(.borderedProminent)
        }
        Text("Start gives you 5 seconds to cancel. Hold Control or use Stop at any time. Only repeat actions you know are safe.")
            .font(.callout).foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
    }

    private var stop: some View {
        Button("Stop", role: .destructive, action: sequence.stop)
            .buttonStyle(.borderedProminent).tint(.red)
    }

    private var targets: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if sequence.buttons.isEmpty {
                    Text("Target app").font(.headline)
                    HStack {
                        Menu {
                            ForEach(sequence.apps, id: \.self) { app in
                                Button(app.localizedName ?? app.bundleIdentifier ?? "App") { sequence.select(app) }
                            }
                        } label: {
                            Text(sequence.target == nil ? String(localized: "Choose an open app…") : sequence.appName).lineLimit(1)
                        }
                        .frame(maxWidth: 250).disabled(sequence.apps.isEmpty)
                        Button { sequence.checkAccess() } label: { Image(systemName: "arrow.clockwise") }
                            .accessibilityLabel("Refresh apps").help("Refresh apps")
                        Spacer()
                    }
                    if sequence.apps.isEmpty {
                        Text("Open an app with a standard window, then refresh.").foregroundStyle(MacInk.hint)
                    } else if sequence.target == nil {
                        Text("Choose an app to check Accessibility access. You’ll pick a button and review it before any clicks.")
                            .foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
                    } else if sequence.trusted {
                        Text("The app will come forward. You have 5 seconds to point at a button without clicking. Review it before starting.")
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Pick button") { sequence.begin(picking: true) }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    HStack {
                        Text(sequence.appName).font(.headline).lineLimit(1)
                        Spacer()
                        Button("Clear", action: sequence.clear)
                    }
                    ForEach(Array(sequence.buttons.enumerated()), id: \.element.id) { index, button in
                        HStack {
                            Text("\(index + 1).").monospacedDigit().foregroundStyle(MacInk.hint)
                            Text(button.label).lineLimit(2).help(button.label)
                            Spacer()
                            Button { sequence.remove(button) } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless).accessibilityLabel("Remove \(button.label)")
                        }
                    }
                    if sequence.canAdd, sequence.trusted {
                        Button("Add another button") { sequence.begin(picking: true) }
                    }
                    Text("Up to six buttons in one window. Keep them in place.")
                        .font(.callout).foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
        .disabled(sequence.busy)
    }
}
