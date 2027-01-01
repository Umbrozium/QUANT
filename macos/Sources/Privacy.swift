import AppKit
import Combine

// MARK: - Local display cover

enum QCoverDuration: Int, CaseIterable {
    case fifteenSeconds = 15, thirtySeconds = 30, oneMinute = 60, fiveMinutes = 300
    var title: String { rawValue < 60 ? String(localized: "\(rawValue) sec") : String(localized: "\(rawValue / 60) min") }
}

/// A cover expires on the same monotonic clock used to display its countdown.
struct QCoverCountdown: Equatable {
    let deadline: ContinuousClock.Instant

    init(duration: QCoverDuration, start: ContinuousClock.Instant) {
        deadline = start.advanced(by: .seconds(duration.rawValue))
    }

    func remaining(at now: ContinuousClock.Instant = .now) -> Int {
        guard now < deadline else { return 0 }
        let parts = now.duration(to: deadline).components
        return Int(parts.seconds) + (parts.attoseconds > 0 ? 1 : 0)
    }
}

enum QCoverEvents {
    static func interruptions(app: NotificationCenter, workspace: NotificationCenter)
        -> some Publisher<Notification, Never> {
        app.publisher(for: NSApplication.willHideNotification)
            .merge(with: app.publisher(for: NSApplication.willTerminateNotification))
            .merge(with: QSession.changes(in: workspace, app: app))
    }
}

// The controller can be exercised with a memory-only surface, without taking
// over a display or registering any global input handlers.
@MainActor protocol QCoverPanel: AnyObject {
    var stop: (() -> Void)? { get set }
    var occlusionState: NSWindow.OcclusionState { get }
    func setFrame(_ frame: NSRect, display: Bool)
    func makeKeyAndOrderFront(_ sender: Any?)
    func close()
}

@MainActor final class QDisplayCover: ObservableObject {
    struct Display: Identifiable, Equatable {
        let id: UInt32
        let name: String
        let frame: CGRect
    }
    @Published private(set) var screens = [Display]()
    @Published var selection: UInt32 = 0
    @Published private(set) var interval: QCoverCountdown?
    @Published private(set) var message = ""
    private let displays: () -> [Display]
    private let makePanel: (Display, QCoverCountdown) -> QCoverPanel
    private let now: @MainActor () -> ContinuousClock.Instant
    private let sleep: @MainActor (ContinuousClock.Instant) async throws -> Void
    private var window: QCoverPanel?
    private var coveredID: UInt32?
    private var timeout: Task<Void, Never>?

    init(displays: @escaping () -> [Display], makePanel: @escaping (Display, QCoverCountdown) -> QCoverPanel,
         now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
         sleep: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void = {
             try await Task.sleep(until: $0, clock: .continuous)
         }) {
        self.displays = displays
        self.makePanel = makePanel
        self.now = now
        self.sleep = sleep
    }

    func refresh() {
        let requested = coveredID ?? selection
        let previous = screens.first(where: { $0.id == requested })
        let connected = displays()
        if screens != connected { screens = connected }
        if let display = connected.first(where: { $0.id == requested }) {
            if selection != requested { selection = requested }
            if previous?.frame != display.frame { window?.setFrame(display.frame, display: true) }
        } else {
            if window != nil { stop(String(localized: "The selected display disconnected. The cover has closed.")) }
            let fallback = connected.first?.id ?? 0
            if selection != fallback { selection = fallback }
        }
    }

    func start(duration: QCoverDuration) {
        guard window == nil else { return }
        let requested = selection
        refresh()
        guard let display = screens.first(where: { $0.id == requested }) else {
            message = String(localized: "The selected display is no longer available. Choose a display and try again.")
            return
        }
        // The countdown starts before window setup. The timer must use the same
        // starting point even when the main actor is busy presenting the panel.
        let time = QCoverCountdown(duration: duration, start: now())
        let panel = makePanel(display, time)
        guard now() < time.deadline else {
            panel.close()
            message = String(localized: "The selected time elapsed before the cover could open.")
            return
        }
        // A delayed callback from an earlier cover must not reveal a new one.
        panel.stop = { [weak self, weak panel] in
            guard let self, let panel, self.window === panel else { return }
            self.stop()
        }
        panel.setFrame(display.frame, display: true)
        window = panel
        coveredID = display.id
        interval = time
        message = ""
        // Keep the stop controls alive even if the parent view is torn down unexpectedly.
        timeout = Task {
            do {
                // Ordering can fail silently. Give AppKit one bounded chance
                // to show the cover before waiting for its full lifetime.
                try Task.checkCancellation()
                if !panel.occlusionState.contains(.visible) {
                    try await sleep(min(time.deadline, now().advanced(by: .milliseconds(400))))
                    try Task.checkCancellation()
                    guard self.window === panel else { return }
                    guard panel.occlusionState.contains(.visible) else {
                        self.stop(String(localized: "The cover did not appear. Check the display and try again."))
                        return
                    }
                }
                repeat {
                    try Task.checkCancellation()
                    try await sleep(time.deadline)
                    try Task.checkCancellation()
                } while now() < time.deadline
            } catch {
                if !Task.isCancelled, self.window === panel {
                    self.stop(String(localized: "The timer stopped. The display is visible again."))
                }
                return
            }
            guard self.window === panel else { return }
            self.stop(String(localized: "Time is up. The display is visible again."))
        }
        panel.makeKeyAndOrderFront(nil)
    }

    func interruptIfNeeded() {
        guard window != nil else { return }
        stop(String(localized: "The cover closed. Choose Cover display to start again."))
    }

    func visibilityChanged(_ changed: QCoverPanel?) {
        // A lock screen or another system surface can obscure the cover without
        // deactivating the session. Never keep reporting a hidden cover as active.
        guard let window, changed === window, !window.occlusionState.contains(.visible) else { return }
        interruptIfNeeded()
    }

    func stop(_ reason: String = "") {
        timeout?.cancel()
        timeout = nil
        let panel = window
        window = nil
        coveredID = nil
        interval = nil
        panel?.stop = nil
        panel?.close()
        message = reason
    }
}
