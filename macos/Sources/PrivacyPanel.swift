import AppKit
import Combine
import SwiftUI

struct PrivacyPanel: View {
    let id: String

    var body: some View {
        switch id {
        case "limiter": LimitedDownloadView()
        case "antiscreenshare": DisplayCoverView()
        default: EmptyView()
        }
    }
}

private struct LimitedDownloadView: View {
    @State private var address = ""
    @State private var speed = "25"
    @State private var unit = QLimitedDownload.Unit.bits
    @State private var sample: QLimitedDownload.Sample?
    @State private var job: Task<Void, Never>?
    @State private var result: URL?
    @State private var message = ""

    private enum Scope { case file, app, mac }
    @State private var scope = Scope.file
    #if QUANT_EXPERIMENTAL_LIMITER
    @ObservedObject private var filter = TrafficController.shared
    #else
    @StateObject private var filter = TrafficController()
    #endif
    @State private var confirmingTemporaryLimit = false
    @State private var apps: [NSRunningApplication] = []
    @State private var pid: pid_t = 0

    private var selectedApp: NSRunningApplication? {
        apps.first { $0.processIdentifier == pid && !$0.isTerminated }
    }

    var body: some View {
        let link = QLimitedDownload.address(address)
        let rate = QLimitedDownload.rate(speed, unit: unit)
        VStack(alignment: .leading, spacing: 16) {
            Picker("Limit downloads for", selection: $scope) {
                Text("One file").tag(Scope.file)
                Text("One app").tag(Scope.app)
                Text("This Mac").tag(Scope.mac)
            }
            .pickerStyle(.segmented).labelsHidden()
            .disabled(job != nil || filter.busy || filter.active)
            .onChange(of: scope) {
                if scope != .file { filter.updateState() }
                if scope == .app && (filter.service != nil || filter.offersTemporaryLimit) { refreshApps() }
            }
            if scope == .file {
                Text("Set an average speed limit for one file you download here. Short bursts can exceed the limit. Other apps and existing downloads are unaffected.")
                    .foregroundStyle(MacInk.hint)
            } else if filter.service != nil {
                Text("Applies to new TCP and UDP downloads. Leaving this tool stops the limit. The filter remains enabled until you disable it.")
                    .foregroundStyle(MacInk.hint)
            }
            if scope == .file || filter.service != nil || filter.offersTemporaryLimit {
                settings(link: link, rate: rate)
            }
            if scope == .file { transfer(link, rate: rate) }
            else { systemLimit(rate: rate) }
            if filter.sessionApproved {
                HStack {
                    Label("Limiter approved for this session", systemImage: "checkmark.shield")
                        .foregroundStyle(MacInk.hint)
                    Spacer()
                    Button("End approval") { filter.endTemporaryApproval() }
                }
            }
        }
        .fileOperation(.downloading, task: $job)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { note in
            guard scope == .app else { return }
            filter.stopIfTargetQuit(note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
            if selectedApp == nil { pid = 0 }
        }
        .onReceive(QSession.interruptionsPublisher) { _ in
            // Temporary sessions also observe interruptions while this view is gone.
            if !filter.offersTemporaryLimit { filter.stop() }
        }
        .onDisappear { filter.stop() }
    }

    private func settings(link: URL?, rate: Int?) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                if scope == .file {
                    Text("Direct file link").font(.headline)
                    TextField("https://example.com/archive.zip", text: $address)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Direct file link")
                        .autocorrectionDisabled()
                        .onChange(of: address) {
                            if job == nil { result = nil; sample = nil; message = "" }
                        }
                    if !address.isEmpty && link == nil {
                        Text("Use an HTTP or HTTPS link without a username or password.").foregroundStyle(MacInk.warning)
                    } else if link?.scheme?.lowercased() == "http" {
                        Label("This HTTP link is unencrypted.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(MacInk.warning)
                    }
                    Divider()
                } else if scope == .app {
                    HStack {
                        Picker("Application", selection: $pid) {
                            Text("Choose a running app").tag(pid_t(0))
                            ForEach(apps, id: \.processIdentifier) { app in
                                Text(app.localizedName ?? String(app.processIdentifier)).tag(app.processIdentifier)
                            }
                        }
                        Button("Refresh", systemImage: "arrow.clockwise") { refreshApps() }
                            .labelStyle(.iconOnly)
                    }
                    if filter.offersTemporaryLimit {
                        Text("Uses the app’s current ports. Short transfers and helper processes can escape the limit. Other traffic using the same ports may slow down.")
                            .font(.callout).foregroundStyle(MacInk.hint)
                    } else {
                        Text("Only connections attributed to the selected process count. Separate helpers may use their own connections.")
                            .font(.callout).foregroundStyle(MacInk.hint)
                    }
                    Divider()
                }
                HStack {
                    Text("Speed limit")
                    TextField("25", text: $speed)
                        .frame(width: 92).textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Speed limit")
                    Picker("Unit", selection: $unit) {
                        ForEach(QLimitedDownload.Unit.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 140)
                    .onChange(of: unit) { old, new in
                        if let value = QLimitedDownload.rate(speed, unit: old) {
                            speed = (Double(value) / new.multiplier)
                                .formatted(.number.grouping(.never).precision(.fractionLength(0...6)))
                        }
                    }
                    Spacer()
                    if let rate {
                        Text("\(rate.formatted()) B/s").monospacedDigit().foregroundStyle(MacInk.hint)
                    }
                }
                if scope != .file, filter.offersTemporaryLimit {
                    if rate.map(filter.temporaryRateAllowed) != true {
                        Text("Enter 0.1–2,000 Mbps or 0.0125–250 MB/s.").foregroundStyle(MacInk.warning)
                    }
                } else if rate == nil { Text("Enter a speed from \(unit.range).").foregroundStyle(MacInk.warning) }
                if scope == .file {
                    LabeledContent("Save to") {
                        Text(Q.outputDirectory.path).lineLimit(1).truncationMode(.middle).help(Q.outputDirectory.path)
                    }
                }
            }
            .padding(8)
        }
        .disabled(job != nil || filter.busy || filter.active)
    }

    private func refreshApps() {
        apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier > 1 }
            .sorted { ($0.localizedName ?? "").localizedStandardCompare($1.localizedName ?? "") == .orderedAscending }
        if selectedApp == nil { pid = 0 }
    }

    @ViewBuilder private func systemLimit(rate: Int?) -> some View {
        if filter.offersTemporaryLimit {
            temporaryLimit(rate: rate)
        } else if filter.service == nil {
            Label("Network extension required", systemImage: "puzzlepiece.extension")
                .font(.headline)
            Text("This build supports direct downloads. Limiting other apps requires a Developer ID build with the QUANT network extension and your approval in System Settings.")
                .fixedSize(horizontal: false, vertical: true).foregroundStyle(MacInk.hint)
            Button("Use one file instead") { scope = .file }
        } else {
            if !filter.ready {
                Text("Setup asks macOS to enable a content filter. QUANT uses incoming byte counts for pacing. It never saves network traffic.")
                    .font(.callout)
            }
            HStack {
                if filter.active {
                    Button("Stop limiting", role: .destructive) { filter.stop() }
                } else if filter.busy {
                    ProgressView().controlSize(.small)
                } else if !filter.ready {
                    Button("Set up network filter") { filter.activate() }.buttonStyle(.borderedProminent)
                    Button("Check again") { filter.updateState() }
                } else {
                    Button("Start limiting") {
                        guard let rate else { return }
                        if scope == .app {
                            if let selectedApp { filter.start(rate: rate, app: selectedApp) }
                        } else if scope == .mac { filter.start(rate: rate, app: nil) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(rate == nil || (scope == .app && selectedApp == nil))
                    Button("Disable network filter") { filter.configure(false) }
                }
            }
            if !filter.status.isEmpty { Text(filter.status).textSelection(.enabled) }
        }
    }

    @ViewBuilder private func temporaryLimit(rate: Int?) -> some View {
        if filter.sessionApproved || filter.active {
            Label("Experimental · Temporary limit", systemImage: "exclamationmark.shield")
                .font(.headline)
        } else {
            Label("Experimental · Administrator approval required", systemImage: "exclamationmark.shield")
                .font(.headline)
        }
        if scope == .mac {
            Text("Limits incoming TCP and UDP traffic for everyone on this Mac, including calls and streaming.")
                .fixedSize(horizontal: false, vertical: true)
        }
        Text("Uses the macOS packet filter temporarily. It may interfere with other network tools. Stop the limit before switching networks.")
            .fixedSize(horizontal: false, vertical: true).foregroundStyle(MacInk.hint)
        HStack {
            if filter.active {
                Button("Stop limiting", role: .destructive) { filter.stop() }
            } else if filter.busy {
                ProgressView().controlSize(.small)
                Button("Cancel") { filter.endTemporaryApproval() }
            } else if filter.sessionApproved {
                Button("Start limiting") { beginLimit(rate, approval: .existing) }
                    .buttonStyle(.borderedProminent)
                    .disabled(rate.map(filter.temporaryRateAllowed) != true || (scope == .app && selectedApp == nil))
            } else {
                Button("Start temporary limit…") { confirmingTemporaryLimit = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(rate.map(filter.temporaryRateAllowed) != true || (scope == .app && selectedApp == nil))
                    .confirmationDialog("Allow a temporary network change?", isPresented: $confirmingTemporaryLimit,
                                        titleVisibility: .visible) {
                        Button("Allow for this session") { beginLimit(rate, approval: .session) }
                        Button("Allow just once") { beginLimit(rate, approval: .once) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        let name = scope == .mac ? String(localized: "This Mac") : selectedApp?.localizedName ?? ""
                        Text("\(name) · \(speed) \(unit.rawValue)\n\nSession approval lets you start new limits for one app or this Mac until you quit QUANT or your Mac sleeps. Only macOS handles your password.")
                    }
            }
        }
        if !filter.status.isEmpty { Text(filter.status).textSelection(.enabled) }
    }

    private func beginLimit(_ rate: Int?, approval: TrafficController.Approval) {
        guard let rate else { return }
        switch scope {
        case .app:
            guard let selectedApp else { return }
            filter.startTemporary(rate: rate, app: selectedApp, approval: approval)
        case .mac:
            filter.startTemporary(rate: rate, app: nil, approval: approval)
        case .file:
            break
        }
    }

    @ViewBuilder private func transfer(_ link: URL?, rate: Int?) -> some View {
        HStack(spacing: 12) {
            if let job {
                Button("Cancel", role: .cancel) { job.cancel() }
                ProgressView().controlSize(.small)
            } else {
                Button {
                    if let link, let rate { start(link, rate: rate) }
                } label: { Label("Download", systemImage: "arrow.down.circle") }
                .buttonStyle(.borderedProminent)
                .disabled(link == nil || rate == nil)
            }
            Text("Leaving this tool cancels an active download.").foregroundStyle(MacInk.hint)
        }
        if job != nil || result != nil {
            Text(sample?.detail ?? String(localized: "Waiting for data…")).monospacedDigit()
        }
        if !message.isEmpty { Text(message).textSelection(.enabled) }
        if let result {
            HStack {
                Label(result.lastPathComponent, systemImage: "checkmark.circle.fill")
                    .lineLimit(1).truncationMode(.middle).help(result.path)
                Spacer()
                Button("Show in Finder") { Q.reveal(result) }
            }
        }
    }

    private func start(_ url: URL, rate: Int) {
        guard job == nil else { return }
        sample = nil
        result = nil
        message = ""
        let began = ProcessInfo.processInfo.systemUptime
        let selectedUnit = unit
        job = QFileJobs.start {
            defer { job = nil }
            do {
                result = try await QLimitedDownload.fetch(url, rate: rate) { count in
                    sample = .init(bytes: count, elapsed: ProcessInfo.processInfo.systemUptime - began, unit: selectedUnit)
                }
            } catch {
                message = Task.isCancelled ? String(localized: "Download cancelled.") : error.localizedDescription
            }
        }
    }
}

private final class PrivacyWindow: NSWindow, QCoverPanel {
    var stop: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { stop?() }
    override func performClose(_ sender: Any?) { stop?() }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown && event.charactersIgnoringModifiers == "\u{1B}" { stop?() }
        else { super.sendEvent(event) }
    }
}

extension QDisplayCover {
    convenience init() {
        self.init(displays: Self.connectedDisplays, makePanel: Self.makeWindow)
    }

    private static func connectedDisplays() -> [Display] {
        NSScreen.screens.enumerated().compactMap { index, screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return nil }
            return Display(id: number.uint32Value, name: "\(index + 1) · \(screen.localizedName)", frame: screen.frame)
        }
    }

    static func makeWindow(_ display: Display, _ time: QCoverCountdown) -> QCoverPanel {
        let panel = PrivacyWindow(contentRect: display.frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.title = String(localized: "QUANT display cover")
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.isMovable = false
        panel.canHide = false
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .black
        panel.isOpaque = true
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: CoverContent(interval: time) { [weak panel] in panel?.stop?() })
        return panel
    }
}

private struct CoverCountdownText: View {
    let countdown: QCoverCountdown
    @State private var remaining: Int

    init(_ countdown: QCoverCountdown) {
        self.countdown = countdown
        _remaining = State(initialValue: countdown.remaining())
    }

    var body: some View {
        Text(verbatim: String(format: "%d:%02d", remaining / 60, remaining % 60))
            .monospacedDigit()
            .task(id: countdown) {
                while !Task.isCancelled {
                    remaining = countdown.remaining()
                    guard remaining > 0 else { return }
                    let next = countdown.deadline.advanced(by: .seconds(-(remaining - 1)))
                    do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
                }
            }
    }
}

private struct CoverContent: View {
    let interval: QCoverCountdown
    let stop: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Label("Display covered", systemImage: "eye.slash").font(.title2)
            CoverCountdownText(interval)
                .font(.largeTitle).multilineTextAlignment(.center)
            Button("Stop cover", action: stop)
                .keyboardShortcut(.cancelAction).buttonStyle(.bordered).controlSize(.large)
            Text("Press Esc to show the display again.").foregroundStyle(MacInk.hint)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .environment(\.colorScheme, .dark)
    }
}

private struct DisplayCoverView: View {
    @StateObject private var cover = QDisplayCover()
    @State private var duration = QCoverDuration.thirtySeconds

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("The selected display goes black on this Mac, with a countdown and a Stop button. A full-display share normally shows the same cover.")
            GroupBox {
                VStack(alignment: .leading, spacing: 14) {
                    if cover.screens.isEmpty {
                        Text("No display available.").foregroundStyle(MacInk.hint)
                    } else {
                        Picker("Display", selection: $cover.selection) {
                            ForEach(cover.screens) { Text($0.name).tag($0.id) }
                        }.pickerStyle(.menu)
                    }
                    Picker("Duration", selection: $duration) {
                        ForEach(QCoverDuration.allCases, id: \.self) { Text($0.title) }
                    }.pickerStyle(.segmented)
                }
                .padding(8)
            }
            .disabled(cover.interval != nil)
            VStack(alignment: .leading, spacing: 6) {
                Label("Window and app shares can bypass this cover", systemImage: "exclamationmark.triangle")
                    .font(.headline)
                Text("This tool cannot block screenshots or recording. Other displays and system alerts may remain visible. Stop sharing in your meeting app before opening private content.")
                    .foregroundStyle(MacInk.hint)
            }
            HStack(spacing: 12) {
                if let interval = cover.interval {
                    Button("Stop cover") { cover.stop() }.buttonStyle(.borderedProminent)
                    CoverCountdownText(interval)
                } else {
                    Button {
                        cover.start(duration: duration)
                    } label: { Label("Cover display", systemImage: "eye.slash") }
                    .buttonStyle(.borderedProminent)
                    .disabled(cover.screens.isEmpty)
                }
            }
            Text("Press Esc while the cover has focus or click Stop cover. Switching tools, hiding QUANT or putting the display to sleep also closes the cover.")
                .foregroundStyle(MacInk.hint)
            if !cover.message.isEmpty { Text(cover.message) }
        }
        .onAppear { cover.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            cover.refresh()
        }
        .onReceive(QCoverEvents.interruptions(app: .default, workspace: NSWorkspace.shared.notificationCenter)) { _ in
            cover.interruptIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { event in
            cover.visibilityChanged(event.object as? QCoverPanel)
        }
        .onDisappear { cover.stop() }
    }
}
