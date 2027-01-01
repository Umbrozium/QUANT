import AppKit
import Carbon.HIToolbox
import Combine
import CoreGraphics

@MainActor
final class PointerClicker: NSObject, ObservableObject {
    enum Action {
        case mouse(ClickButton)
        case keyboard(ClickKey)

        var isKeyboard: Bool {
            if case .keyboard = self { return true }
            return false
        }

        func progress(_ count: Int, limit: Int?) -> String {
            switch self {
            case .keyboard:
                return limit.map { String(localized: "Sent \(count) of \($0) key presses") }
                    ?? String(localized: "Key presses sent · \(count)")
            case .mouse:
                return limit.map { String(localized: "Sent \(count) of \($0) clicks") }
                    ?? String(localized: "Clicks sent · \(count)")
            }
        }
    }

    @Published private(set) var busy = false
    @Published private(set) var status = "" {
        didSet { label?.stringValue = status }
    }

    private struct Target {
        let point: CGPoint
        let window: Int
        let app: NSRunningApplication
        let action: Action
    }

    private var target: Target?
    private var runner: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var heartbeat = ContinuousClock.now
    private var panel: NSPanel?
    private weak var label: NSTextField?

    func start(rate: ClickRate, limit: Int?, action: Action) {
        guard !busy else { return }
        guard limit.map({ $0 > 0 }) ?? true else { status = String(localized: "Enter a positive repeat count."); return }
        guard QInputAccess.pointer.granted else { status = String(localized: "Allow QUANT to send input in System Settings."); return }
        guard let screen = NSScreen.main else { status = String(localized: "No display available."); return }
        busy = true
        showPanel(on: screen)
        heartbeat = .now
        monitor = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(35), tolerance: .milliseconds(2))
                    guard let self else { return }
                    try self.validate()
                    self.heartbeat = .now
                }
            } catch {
                if !Task.isCancelled { self?.finish(error.localizedDescription) }
            }
        }
        runner = Task {
            do {
                let start = ContinuousClock.now
                for second in 0..<3 {
                    try validate()
                    status = action.isKeyboard
                        ? String(localized: "Focus the target · \(3 - second) s")
                        : String(localized: "Hover over another app · \(3 - second) s")
                    try await ContinuousClock().sleep(until: start + .seconds(second + 1))
                }
                try validate()
                target = try capture(action: action)
                try await rate.run(limit: limit) { ordinal in
                    try send()
                    status = action.progress(ordinal, limit: limit)
                }
                try Task.checkCancellation()
                finish(String(localized: "Completed · \(status)"))
            } catch {
                if !Task.isCancelled { finish(error.localizedDescription) }
            }
        }
    }

    @objc func stop() {
        if busy { finish(String(localized: "Stopped.")) }
    }

    private func finish(_ message: String) {
        runner?.cancel()
        monitor?.cancel()
        runner = nil
        monitor = nil
        target = nil
        panel?.orderOut(nil)
        panel = nil
        status = message
        busy = false
    }

    private func validate() throws {
        try Task.checkCancellation()
        guard ContinuousClock.now - heartbeat < .milliseconds(500) else {
            throw QError("Stopped after an unexpected delay.")
        }
        guard !NSEvent.modifierFlags.contains(.control) else { throw QError("Stopped.") }
        guard let panel, panel.isVisible, !NSApp.isHidden,
              target == nil || panel.occlusionState.contains(.visible) else {
            throw QError("The Stop control was hidden.")
        }
        if let target {
            let p = NSEvent.mouseLocation
            guard hypot(p.x - target.point.x, p.y - target.point.y) <= 6 else {
                throw QError("Stopped because the pointer moved.")
            }
            guard !target.app.isTerminated, window(at: p) == target.window else {
                throw QError("Stopped because the target window changed.")
            }
            if target.action.isKeyboard {
                let secure = IsSecureEventInputEnabled()
                let frontmost = NSWorkspace.shared.frontmostApplication == target.app
                guard ClickKey.canSend(secure: secure, flags: CGEventSource.flagsState(.combinedSessionState),
                                       active: target.app.isActive, frontmost: frontmost) else {
                    if secure { throw QError("Stopped because secure keyboard input is active.") }
                    if !frontmost || !target.app.isActive {
                        throw QError("Click inside the target app during the countdown and keep it in front.")
                    }
                    throw QError("Stopped because a modifier key is down.")
                }
            }
        }
    }

    private func window(at point: CGPoint) -> Int {
        NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
    }

    private func capture(action: Action) throws -> Target {
        let point = NSEvent.mouseLocation
        let number = window(at: point)
        guard number > 0, let id = CGWindowID(exactly: number),
              let entries = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
              let info = entries.first, info[kCGWindowLayer as String] as? Int == 0,
              let pid = info[kCGWindowOwnerPID as String] as? pid_t,
              let app = NSRunningApplication(processIdentifier: pid), ClickAppPolicy.allows(app) else {
            throw QError("Hover over a standard window in another app and try again.")
        }
        return Target(point: point, window: number, app: app, action: action)
    }

    private func send() throws {
        try validate()
        guard QInputAccess.pointer.granted else { throw QError("Permission to send input was lost.") }
        guard NSEvent.pressedMouseButtons == 0 else { throw QError("Stopped because a mouse button is down.") }
        guard let target else { throw CancellationError() }
        let current = try capture(action: target.action)
        guard current.window == target.window, current.app == target.app else {
            throw QError("Stopped because the target window changed.")
        }
        switch target.action {
        case .mouse(let button):
            // AppKit uses the bottom left of the primary display, Quartz the top left.
            guard let top = NSScreen.screens.first?.frame.maxY else { throw QError("No display available.") }
            let location = CGPoint(x: current.point.x, y: top - current.point.y)
            guard let events = button.events(at: location) else { throw QError("Couldn’t create a pointer click.") }
            try validate()
            events.down.post(tap: .cghidEventTap)
            events.up.post(tap: .cghidEventTap)
        case .keyboard(let key):
            guard let events = key.events() else { throw QError("Couldn’t create a key press.") }
            // Avoid redirecting a key to another app if focus changes between
            // validation and dispatch. Always release it on the same process.
            let pid = target.app.processIdentifier
            try validate()
            events.down.postToPid(pid)
            events.up.postToPid(pid)
        }
    }

    private func showPanel(on screen: NSScreen) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 364, height: 68),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = String(localized: "QUANT Auto clicker")
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let label = NSTextField(labelWithString: "")
        label.frame = NSRect(x: 14, y: 37, width: 244, height: 20)
        let hint = NSTextField(labelWithString: String(localized: "Hold Control to stop"))
        hint.textColor = .secondaryLabelColor
        hint.frame = NSRect(x: 14, y: 13, width: 244, height: 20)
        let button = NSButton(title: String(localized: "Stop"), target: self, action: #selector(stop))
        button.frame = NSRect(x: 260, y: 17, width: 92, height: 34)
        for view in [label, hint, button] as [NSView] { panel.contentView?.addSubview(view) }
        self.label = label
        self.panel = panel
        let area = screen.visibleFrame.insetBy(dx: 14, dy: 14)
        panel.setFrameTopLeftPoint(NSPoint(x: area.maxX - panel.frame.width, y: area.maxY))
        panel.orderFrontRegardless()
    }
}
