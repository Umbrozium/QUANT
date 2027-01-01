import AppKit
import Combine
import NetworkExtension
import SystemExtensions

/// The signed provider stays separate from the local, opt-in experiment.
/// Never substitute a different method if a requested setup fails.
@MainActor
final class TrafficController: NSObject, ObservableObject, @preconcurrency OSSystemExtensionRequestDelegate {
    let service = TrafficService()
    @Published private(set) var busy = false
    @Published private(set) var ready = false
    @Published private(set) var active = false
    @Published private(set) var sessionApproved = false
    @Published private(set) var status = ""
    private var request: OSSystemExtensionRequest?
    private var channel: NSXPCConnection?
    private var target: NSRunningApplication?
    private var session = UUID()

    enum Approval { case once, session, existing }

    #if QUANT_EXPERIMENTAL_LIMITER
    // The local session can outlive a panel. Only the approval survives
    // navigation. A limit always belongs to the panel that started it.
    static let shared = TrafficController()
    private enum Closing { case none, limit, session }
    private var closing = Closing.none
    private var temporary: TrafficExperiment?
    private var interruptions: AnyCancellable?
    deinit { temporary?.stop() }
    #endif

    var offersTemporaryLimit: Bool {
        #if QUANT_EXPERIMENTAL_LIMITER
        return service == nil && Bundle.main.object(forInfoDictionaryKey: "QUANTExperimentalLimiter") as? Bool == true
        #else
        return false
        #endif
    }

    func temporaryRateAllowed(_ rate: Int) -> Bool {
        #if QUANT_EXPERIMENTAL_LIMITER
        return TrafficHelper.rates.contains(rate)
        #else
        return false
        #endif
    }

    func startTemporary(rate: Int, app: NSRunningApplication?, approval: Approval) {
        #if QUANT_EXPERIMENTAL_LIMITER
        guard offersTemporaryLimit, !busy, !active, app?.isTerminated != true else { return }
        do {
            if approval == .existing {
                // Never turn a stale Start click into a fresh permission prompt.
                guard sessionApproved, let temporary else { return }
                try temporary.resume(rate: rate, app: app?.processIdentifier)
                target = app
                busy = true
                status = String(localized: "Starting the temporary limit…")
                return
            }
            guard temporary == nil else { return }
            let worker = try TrafficExperiment(rate: rate, app: app?.processIdentifier, reusable: approval == .session)
            temporary = worker
            interruptions = QSession.interruptionsPublisher.sink { [weak self] _ in
                self?.endTemporaryApproval()
            }
            target = app
            busy = true
            status = String(localized: "Waiting for administrator approval…")
            worker.start { [weak self, weak worker] update in
                guard let self, let worker, self.temporary === worker else { return }
                switch update {
                case .ready(let waiting):
                    guard self.closing == .none else { return }
                    self.busy = false
                    self.active = true
                    self.sessionApproved = worker.reusable
                    self.status = waiting
                        ? String(localized: "Waiting for this app to connect. No traffic is limited.")
                        : String(localized: "Temporary limit active. Leaving this tool stops the limit.")
                case .paused(let message):
                    guard self.closing != .session else { return }
                    self.target = nil
                    self.active = false
                    self.busy = false
                    self.closing = .none
                    self.sessionApproved = true
                    self.status = message
                case .ended(let message):
                    self.status = message
                    self.interruptions = nil
                    self.temporary = nil
                    self.target = nil
                    self.active = false
                    self.busy = false
                    self.sessionApproved = false
                    self.closing = .none
                }
            }
        } catch { status = error.localizedDescription }
        #endif
    }

    func endTemporaryApproval() {
        #if QUANT_EXPERIMENTAL_LIMITER
        guard let temporary, closing != .session else { return }
        closing = .session
        busy = true
        active = false
        sessionApproved = false
        status = String(localized: "Ending the limiter session…")
        temporary.stop()
        #endif
    }

    func activate() {
        guard service != nil, !busy, channel == nil else { return }
        busy = true
        status = String(localized: "Approve the network extension and filter in System Settings if asked.")
        let task = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: TrafficService.filterID, queue: .main)
        request = task
        task.delegate = self
        OSSystemExtensionManager.shared.submitRequest(task)
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        status = String(localized: "Approve the network extension and filter in System Settings if asked.")
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        ext.bundleVersion.compare(existing.bundleVersion, options: .numeric) == .orderedAscending ? .cancel : .replace
    }

    func request(_ task: OSSystemExtensionRequest, didFailWithError error: Error) {
        guard task === request else { return }
        request = nil
        busy = false
        status = error.localizedDescription
    }

    func request(_ task: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        guard task === request else { return }
        request = nil
        busy = false
        if result == .completed { configure(true) }
        else { status = String(localized: "Restart your Mac to finish setting up the extension.") }
    }

    func updateState() {
        guard service != nil, !busy, channel == nil else { return }
        Task {
            let manager = NEFilterManager.shared()
            do {
                try await manager.loadFromPreferences()
                guard !busy, channel == nil else { return }
                ready = manager.isEnabled &&
                    manager.providerConfiguration?.filterDataProviderBundleIdentifier == TrafficService.filterID
            } catch {
                if !busy && channel == nil { ready = false }
            }
        }
    }

    func configure(_ enabled: Bool) {
        guard service != nil, !busy, channel == nil else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let manager = NEFilterManager.shared()
                try await manager.loadFromPreferences()
                if let current = manager.providerConfiguration?.filterDataProviderBundleIdentifier,
                   current != TrafficService.filterID {
                    throw QError("QUANT won’t change another filter.")
                }
                if enabled {
                    let config = NEFilterProviderConfiguration()
                    config.filterSockets = true
                    config.filterPackets = false
                    config.filterDataProviderBundleIdentifier = TrafficService.filterID
                    manager.providerConfiguration = config
                    manager.localizedDescription = "QUANT Download Limiter"
                }
                manager.isEnabled = enabled
                try await manager.saveToPreferences()
                try await manager.loadFromPreferences()
                ready = manager.isEnabled
                status = ready ? String(localized: "Filter enabled. Start a limit to apply it.") :
                                 String(localized: "Network filter disabled.")
            } catch {
                status = error.localizedDescription
            }
        }
    }

    func start(rate: Int, app: NSRunningApplication?) {
        guard let service, ready, !busy, channel == nil, TrafficBudget.rates.contains(rate) else { return }
        guard app?.isTerminated != true else { status = String(localized: "Choose an app that is running."); return }
        let id = UUID()
        let xpc = NSXPCConnection(machServiceName: service.name, options: .privileged)
        session = id
        target = app
        channel = xpc
        busy = true
        status = String(localized: "Connecting to the network filter…")
        xpc.setCodeSigningRequirement(service.requirement(for: TrafficService.filterID))
        xpc.remoteObjectInterface = NSXPCInterface(with: TrafficControl.self)
        let lost: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.lost(id) }
        }
        xpc.invalidationHandler = lost
        xpc.interruptionHandler = lost
        xpc.resume()
        guard let remote = xpc.remoteObjectProxyWithErrorHandler({ _ in lost() }) as? TrafficControl else {
            lost()
            return
        }
        remote.begin(bytesPerSecond: rate, process: app?.processIdentifier ?? 0) { [weak self] accepted in
            Task { @MainActor in
                guard let self, self.session == id else { return }
                guard accepted, self.target?.isTerminated != true else { self.lost(id); return }
                self.busy = false
                self.active = true
                self.status = String(localized: "Limit active for new connections. Restart existing transfers to include them.")
            }
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, self.busy else { return }
            self.lost(id)
        }
    }

    private func lost(_ id: UUID) {
        guard session == id else { return }
        stop()
        status = String(localized: "No limit is active. Check the network filter in System Settings and try again.")
        updateState()
    }

    func stopIfTargetQuit(_ terminated: NSRunningApplication?) {
        guard let target else { return }
        if target.isTerminated || target == terminated { stop() }
    }

    func stop() {
        #if QUANT_EXPERIMENTAL_LIMITER
        if let temporary {
            guard closing == .none, busy || active else { return }
            guard temporary.reusable, active else { endTemporaryApproval(); return }
            closing = .limit
            busy = true
            active = false
            status = String(localized: "Stopping the temporary limit…")
            temporary.pause()
            return
        }
        #endif
        guard let channel else { return }
        session = UUID()
        self.channel = nil
        target = nil
        active = false
        busy = false
        status = String(localized: "Limit stopped.")
        // Invalidating the connection releases every paused flow, including
        // if QUANT quits before a reply could be delivered.
        channel.invalidate()
    }
}
