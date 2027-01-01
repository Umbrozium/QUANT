import AppKit
import Combine

/// Stop on workspace interruptions and at the beginning of a normal quit.
/// Resuming a sensitive session requires a new user action.
enum QSession {
    // AppKit sends willTerminate only after outstanding quit replies arrive.
    static let quitRequested = Notification.Name("QUANT.quitRequested")
    // A replay can outlive the main window. Other interactive tools still
    // need the same stop signal they received on a full application quit.
    static let windowClosed = Notification.Name("QUANT.windowClosed")
    static let interruptions = [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                                NSWorkspace.screensDidSleepNotification]

    /// Tokens and their center have one lifetime. Deliver synchronously on
    /// the main queue before a suspended start can resume after sleep.
    final class Observers {
        private let center: NotificationCenter
        private let tokens: [NSObjectProtocol]

        init(_ center: NotificationCenter, onInterrupt: @escaping @MainActor @Sendable () -> Void) {
            self.center = center
            tokens = QSession.interruptions.map { name in
                center.addObserver(forName: name, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated { onInterrupt() }
                }
            }
        }

        deinit { for token in tokens { center.removeObserver(token) } }
    }

    static func changes(in workspace: NotificationCenter, app: NotificationCenter = .default,
                        includeDisplaySleep: Bool = true)
        -> Publishers.MergeMany<NotificationCenter.Publisher> {
        let events = interruptions
            .filter { includeDisplaySleep || $0 != NSWorkspace.screensDidSleepNotification }
            .map { workspace.publisher(for: $0) }
        return Publishers.MergeMany(events + [app.publisher(for: quitRequested), app.publisher(for: windowClosed)])
    }

    @MainActor static var interruptionsPublisher: Publishers.MergeMany<NotificationCenter.Publisher> {
        changes(in: NSWorkspace.shared.notificationCenter)
    }
}
