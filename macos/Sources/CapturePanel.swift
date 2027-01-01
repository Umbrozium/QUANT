import AVFoundation
import Carbon.HIToolbox
import ScreenCaptureKit
import SwiftUI

// Register only our own shortcut while the stream is active. No keyboard monitor
// or Accessibility permission is needed.
@MainActor private final class CaptureShortcut {
    private var registration: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void
    private nonisolated static let keyID = EventHotKeyID(signature: 0x51434c50, id: 1)

    init?(key: CaptureSaveKey, action: @escaping () -> Void) {
        guard let code = key.code else { return nil }
        self.action = action
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let target = GetApplicationEventTarget()
        let status = InstallEventHandler(target, { _, event, context in
            var id = EventHotKeyID()
            guard let event, let context,
                  GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == CaptureShortcut.keyID.signature, id.id == CaptureShortcut.keyID.id else {
                return OSStatus(eventNotHandledErr)
            }
            let shortcut = Unmanaged<CaptureShortcut>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { [weak shortcut] in shortcut?.action() }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr,
              RegisterEventHotKey(code, UInt32(controlKey | optionKey | cmdKey),
                                  Self.keyID, target, 0, &registration) == noErr else { return nil }
    }

    isolated deinit {
        if let registration { UnregisterEventHotKey(registration) }
        if let handler { RemoveEventHandler(handler) }
    }
}

// Only immutable callbacks cross the ScreenCaptureKit delegate boundary.
// Framework objects stay on the callback's thread.
private final class CaptureCallbacks: NSObject, SCStreamDelegate, SCRecordingOutputDelegate, Sendable {
    private let stopped: @MainActor @Sendable (Error) -> Void
    private let finished: @MainActor @Sendable (Error?) -> Void

    init(stopped: @escaping @MainActor @Sendable (Error) -> Void,
         finished: @escaping @MainActor @Sendable (Error?) -> Void) {
        self.stopped = stopped
        self.finished = finished
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let callback = stopped
        Task { @MainActor in callback(error) }
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        let callback = finished
        Task { @MainActor in callback(nil) }
    }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        let callback = finished
        Task { @MainActor in callback(error) }
    }
}

struct CapturePanel: View {
    let id: String
    @ObservedObject private var capture = CaptureController.shared
    @State private var options = CaptureSettings()
    @State private var keepBuffering = false
    @AppStorage("capture.saveShortcut.v1") private var saveKey = CaptureSaveKey.s

    private var replay: Bool { id == "clipping" }
    private var longReplay: Bool { replay && options.longReplay }
    // Preserve the shorter history's settings when switching to two minutes.
    private var frameRate: Binding<Int> {
        Binding(get: { replay ? options.replayFrameRate : options.fps }, set: { options.fps = $0 })
    }

    @MainActor static func prepareForQuit() async {
        await CaptureController.prepareForQuit()
    }

    var body: some View {
        Group {
            if capture.phase != .idle && capture.replay != replay {
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(capture.replay ? "Clipping is active." : "Recording is active.")
                            .font(.headline)
                        Text("Stop the active capture before starting another.")
                            .foregroundStyle(MacInk.hint)
                        Button("Stop") { capture.stop() }
                            .disabled(capture.phase == .stopping)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
            } else {
                controls
            }
        }
        .onAppear {
            if capture.phase != .idle && capture.replay == replay {
                options = capture.settings
                keepBuffering = capture.continuity.optedIn
            }
        }
        .onChange(of: id) { old, _ in
            capture.leavePanel(replay: old == "clipping")
        }
        .onDisappear {
            capture.leavePanel(replay: replay)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 20) {
                        Picker("Source", selection: $options.window) {
                            Text("Display").tag(false)
                            Text("Window").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 340, alignment: .leading)
                        Spacer()
                        Toggle("Show pointer", isOn: $options.cursor)
                    }
                    Divider()
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                        GridRow {
                            Text("Max edge")
                            if longReplay {
                                Text("\(CaptureSettings.longEdge) px")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                Picker("Maximum long edge", selection: $options.maxEdge) {
                                    ForEach(replay ? [1280, 1920, 2560] : [1280, 1920, 2560, 3840], id: \.self) {
                                        Text("\($0) px").tag($0)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            Text("Frame rate")
                            Picker("Frame rate", selection: frameRate) {
                                ForEach(longReplay ? [24, 30] : [24, 30, 60], id: \.self) { Text("Up to \($0) fps").tag($0) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        GridRow {
                            Text("Audio")
                            Picker("Audio", selection: $options.audio) {
                                ForEach(CaptureAudio.allCases, id: \.self) {
                                    Text(QLanguage.label($0.rawValue)).tag($0)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if replay {
                                Text("History")
                                Picker("History", selection: $options.history) {
                                    ForEach(CaptureSettings.replayHistories, id: \.self) { duration in
                                        if duration == CaptureSettings.longHistory {
                                            Text("Up to 2 minutes").tag(duration)
                                        } else {
                                            Text("\(duration) seconds").tag(duration)
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                Text("Stop after")
                                Picker("Stop after", selection: $options.limitMinutes) {
                                    Text("Manual stop").tag(0)
                                    ForEach([1, 5, 15, 30, 60, 120], id: \.self) { Text("\($0) min").tag($0) }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        GridRow {
                            Text("Shortcut")
                            Picker("Keyboard shortcut", selection: $saveKey) {
                                ForEach(CaptureSaveKey.allCases, id: \.self) { key in
                                    if let chord = key.chord {
                                        Text(verbatim: chord)
                                            .accessibilityLabel("Control, Option, Command and \(key.rawValue)")
                                            .tag(key)
                                    } else {
                                        Text("Off").tag(key)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Text(replay ? "Save clip" : "Stop and save")
                                .gridCellColumns(2)
                                .foregroundStyle(MacInk.hint)
                        }
                    }
                    .labelsHidden()
                    if replay {
                        Toggle("Keep clipping in the background", isOn: $keepBuffering)
                        if capture.phase == .idle {
                            Text(keepBuffering
                                 ? "Buffering continues when you leave this tool or close the window. Use the menu bar to save or stop."
                                 : "Leaving this tool stops capture and clears unsaved history.")
                                .font(.callout).foregroundStyle(MacInk.hint)
                        }
                    }
                }
                .padding(8)
            }
            .disabled(capture.phase != .idle || capture.saving)

            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        if capture.phase == .running {
                            Image(systemName: replay ? "clock.arrow.circlepath" : "record.circle.fill")
                                .foregroundStyle(replay ? MacInk.accent : .problem)
                            if replay {
                                Text("Buffering  \(capture.buffered) of \(options.history) s").monospacedDigit()
                            } else {
                                Text("Recording")
                                Text(capture.started, style: .timer).monospacedDigit()
                            }
                        } else {
                            if capture.phase != .idle || capture.saving {
                                ProgressView().controlSize(.small)
                            }
                            Text(capture.saving ? String(localized: "Saving clip…") : QLanguage.label(capture.phase.rawValue))
                        }
                        Spacer()
                        buttons
                    }
                    .font(.headline)
                    if replay && capture.phase == .running {
                        ProgressView(value: Double(capture.buffered), total: Double(options.history))
                            .accessibilityLabel("Replay buffer")
                    }
                    if capture.phase == .running {
                        if let chord = capture.requestedShortcut {
                            if capture.shortcutAvailable {
                                Label(replay ? "Press \(chord) in any app to save a clip." : "Press \(chord) in any app to stop and save.",
                                      systemImage: "keyboard")
                            } else {
                                Text("The global shortcut is unavailable. Use the controls here.")
                            }
                        }
                        Text(replay
                             ? (capture.keepsBuffering
                                ? "Buffering continues when you leave this tool or close the window. Use the menu bar to save or stop."
                                : "Leaving this tool stops capture and clears unsaved history.")
                             : "Leaving this tool stops and saves the recording.")
                            .foregroundStyle(MacInk.hint)
                    } else if capture.phase == .idle {
                        Text(replay
                             ? "Choose a source in the macOS picker. Save a clip when the moment has passed."
                             : "Choose a source in the macOS picker. Recording begins after you select it and grant any requested access.")
                            .foregroundStyle(MacInk.hint)
                    }
                    if replay {
                        Text(longReplay
                             ? "The two-minute option supports up to 30 fps and 1280 × 720 for widescreen video. Fast motion or high-rate audio can shorten the clip."
                             : "Clips start on a keyframe. The available history can be shorter when the memory buffer fills.")
                            .font(.callout).foregroundStyle(MacInk.hint)
                    }
                    HStack {
                        Image(systemName: "folder")
                        Text(Q.outputDirectory.path)
                            .truncationMode(.middle).lineLimit(1)
                        Spacer()
                        Text("MP4 · H.264")
                    }
                    .foregroundStyle(MacInk.hint).font(.callout)
                    if !replay {
                        Button("Open output folder in Finder") {
                            capture.openOutputFolder()
                        }
                    }
                }
                .padding(8)
            }
            if capture.replay == replay, let message = capture.message {
                Label {
                    Text(message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(MacInk.warning)
                }
            }
            if !replay, capture.phase == .idle { CaptureRecovery(kind: .screen) }
            if capture.replay == replay, let url = capture.saved { ResultFile(url: url) }
        }
    }

    @ViewBuilder private var buttons: some View {
        switch capture.phase {
        case .idle:
            Button {
                var selection = options
                selection.saveKey = saveKey
                capture.select(selection, replay: replay, keepBuffering: replay && keepBuffering)
            } label: {
                Label(replay ? "Start buffering" : "Start recording",
                      systemImage: replay ? "clock.arrow.circlepath" : "record.circle")
            }
            .buttonStyle(.borderedProminent).disabled(capture.saving)
        case .picking, .starting:
            Button("Cancel") { capture.stop() }
        case .running:
            if replay {
                Button("Stop") { capture.stop() }
                Button(capture.saving ? "Saving…" : "Save clip") { capture.saveClip() }
                    .buttonStyle(.borderedProminent).disabled(!capture.canSaveClip)
            } else {
                Button("Stop and save") { capture.stop() }.buttonStyle(.borderedProminent)
            }
        case .stopping:
            EmptyView()
        }
    }
}

@MainActor
final class CaptureController: NSObject, ObservableObject, NSMenuDelegate {
    static let shared = CaptureController()
    private override init() { super.init() }

    @Published private(set) var phase: CapturePhase = .idle
    @Published private(set) var started = Date()
    @Published private(set) var buffered = 0
    @Published private(set) var saving = false
    @Published private(set) var message: String?
    @Published private(set) var saved: URL?
    @Published private(set) var settings = CaptureSettings()
    @Published private(set) var continuity = CaptureContinuity()
    var replay: Bool { continuity.replay }
    var keepsBuffering: Bool { continuity.keepsRunning(in: phase) }
    var canSaveClip: Bool { continuity.canSave(in: phase, buffered: buffered, saving: saving) }
    var shortcutAvailable: Bool { shortcut != nil }
    var requestedShortcut: String? { settings.saveKey.chord }
    var openWindow: ((Bool) -> Void)?

    private var generation = UUID()
    private var startup: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var limit: Task<Void, Never>?
    private var shortcut: CaptureShortcut?
    private var indicator: NSStatusItem?
    private var stream: SCStream?
    private var callbacks: CaptureCallbacks?
    private var startRequested = false
    private var streamRunning = false
    private var recording: SCRecordingOutput?
    private var movie: CaptureRecording?
    private var buffer: CaptureReplay?
    private var stoppedExternally = false

    // The picker, stream and global key have a single app-wide owner.
    private weak var hostWindow: NSWindow?
    private var closedForBackground = false
    private var sourcePicker: QSourcePicker?
    private var pendingQuit: CheckedContinuation<Void, Never>?

    private lazy var lifetime = CaptureLifetime(notifications: NSWorkspace.shared.notificationCenter)

    func openOutputFolder() {
        if !NSWorkspace.shared.open(Q.outputDirectory) {
            message = String(localized: "Could not open the output folder. Choose an output folder in Settings.")
        }
    }

    // The delegate starts this once, in parallel with file and audio cleanup.
    static func prepareForQuit() async {
        let active = shared
        guard active.phase != .idle || active.saving else { return }
        await withCheckedContinuation { continuation in
            active.pendingQuit = continuation
            active.stop()
            active.releaseIfFinished()
        }
    }

    private func releaseIfFinished() {
        guard phase == .idle, !saving else { return }
        if let pendingQuit {
            self.pendingQuit = nil
            pendingQuit.resume()
        } else if closedForBackground {
            closedForBackground = false
            if hostWindow?.isVisible != true { NSApp.terminate(nil) }
        }
    }

    // Keep the menu available until the stream and its outputs have stopped.
    private func markCapture() throws {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = item.button else {
            NSStatusBar.system.removeStatusItem(item)
            throw QError("Could not show the capture control in the menu bar.")
        }
        indicator = item
        let label = replay ? String(localized: "QUANT replay buffering") : String(localized: "QUANT recording")
        button.image = NSImage(systemSymbolName: replay ? "clock.arrow.circlepath" : "record.circle.fill",
                               accessibilityDescription: label)
        button.imagePosition = .imageLeading
        button.title = replay ? " " + String(localized: "Clips") : " REC"
        button.toolTip = label
        button.setAccessibilityLabel(label)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        rebuildMenu(menu)
    }

    func menuNeedsUpdate(_ menu: NSMenu) { rebuildMenu(menu) }

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
            menu.addItem(item)
        }
        if replay {
            add(String(localized: "Save clip"), #selector(saveFromMenu),
                enabled: canSaveClip)
        }
        add(replay ? String(localized: "Stop") : String(localized: "Stop and save"),
            #selector(stopFromMenu), enabled: continuity.canStop(in: phase))
        menu.addItem(.separator())
        add(String(localized: "Open QUANT"), #selector(openFromMenu))
        if saved != nil {
            add(String(localized: "Reveal saved file in Finder"), #selector(revealFromMenu))
        }
        if let message {
            let item = NSMenuItem(title: message, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
    }

    @objc private func stopFromMenu() { stop() }
    @objc private func saveFromMenu() { saveClip() }
    @objc private func openFromMenu() {
        closedForBackground = false
        NSApp.activate()
        if let hostWindow, hostWindow.isMiniaturized { hostWindow.deminiaturize(nil) }
        openWindow?(replay)
    }
    @objc private func revealFromMenu() {
        if let saved { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
    }

    func windowOpened(_ window: NSWindow) {
        closedForBackground = false
        hostWindow = window
    }

    @objc private func hostWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === hostWindow else { return }
        if keepsBuffering {
            closedForBackground = true
            NotificationCenter.default.post(name: QSession.windowClosed, object: nil)
        } else if continuity.stopsWhenLeaving(in: phase) {
            stop()
        }
    }

    func leavePanel(replay: Bool) {
        guard self.replay == replay, continuity.stopsWhenLeaving(in: phase) else { return }
        stop()
    }

    func select(_ settings: CaptureSettings, replay: Bool, keepBuffering: Bool) {
        guard phase == .idle, !saving else { return }
        if hostWindow == nil, let window = NSApp.mainWindow ?? NSApp.keyWindow, !(window is NSPanel) {
            windowOpened(window)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(hostWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: nil)
        self.settings = settings
        continuity = CaptureContinuity(replay: replay, optedIn: keepBuffering)
        generation = lifetime.begin { [weak self] in self?.stopForInactiveSession() }
        message = nil
        saved = nil
        phase = .picking
        do {
            sourcePicker = try QSourcePicker(settings.window ? .window : .display) { [weak self] result in
                guard let self, self.phase == .picking else { return }
                switch result {
                case .success(let filter?):
                    self.phase = .starting
                    let token = self.generation
                    self.startup = Task { await self.start(filter, token: token) }
                case .success(nil): self.stop()
                case .failure(let error):
                    self.message = CaptureSettings.message(for: error)
                    self.stop()
                }
            }
        } catch {
            message = CaptureSettings.message(for: error)
            stop()
        }
    }

    private func start(_ filter: SCContentFilter, token: UUID) async {
        do {
            try lifetime.check(token)
            try await settings.authorizeAudio {
                guard (try? self.lifetime.check(token)) != nil else { return false }
                return await AVCaptureDevice.requestAccess(for: .audio)
            }
            try lifetime.check(token)
            let config = try settings.configuration(for: filter, replay: replay)
            // The framework calls these delegates off the main actor. Each
            // session gets its own immutable callbacks and a generation check.
            let callbacks = CaptureCallbacks(stopped: { [weak self] error in
                guard let self, self.generation == token, self.stream != nil else { return }
                self.stoppedExternally = true
                if self.phase != .stopping, (error as? SCStreamError)?.code != .userStopped {
                    self.message = CaptureSettings.message(for: error)
                }
                self.stop()
            }, finished: { [weak self] error in
                guard let self, self.generation == token, self.recording != nil,
                      let movie = self.movie, !movie.finished else { return }
                movie.complete(error: error)
                self.stop()
            })
            self.callbacks = callbacks
            let stream = SCStream(filter: filter, configuration: config, delegate: callbacks)
            self.stream = stream
            if replay {
                let current = generation
                let options = self.settings
                let width = config.width, height = config.height
                let progress: @Sendable (Int) -> Void = { [weak self] seconds in
                    Task { @MainActor in
                        guard let self, self.generation == current, self.phase == .running else { return }
                        self.buffered = seconds
                    }
                }
                let failed: @Sendable (String) -> Void = { [weak self] reason in
                    Task { @MainActor in
                        guard let self, self.generation == current, self.phase != .idle else { return }
                        self.message = reason
                        self.stop()
                    }
                }
                let buffer = try await Task.detached(priority: .userInitiated) {
                    try CaptureReplay(width: width, height: height, settings: options, progress: progress, failed: failed)
                }.value
                self.buffer = buffer
                try lifetime.check(token)
                try stream.addStreamOutput(buffer, type: .screen, sampleHandlerQueue: buffer.queue)
                if settings.audio.usesSystem {
                    try stream.addStreamOutput(buffer, type: .audio, sampleHandlerQueue: buffer.queue)
                }
                if settings.audio.usesMicrophone {
                    try stream.addStreamOutput(buffer, type: .microphone, sampleHandlerQueue: buffer.queue)
                }
            } else {
                let file = try await CaptureRecording.prepare(in: Q.outputDirectory)
                try lifetime.check(token)
                movie = file
                let output = SCRecordingOutput(configuration: file.configuration, delegate: callbacks)
                recording = output
                try stream.addRecordingOutput(output)
            }
            try lifetime.check(token)
            try markCapture()
            startRequested = true
            try await stream.startCapture()
            // A start request can complete after the session became inactive.
            // Stop the stream in cleanup without publishing an unconfirmed movie.
            try lifetime.check(token)
            streamRunning = true
            movie?.markStarted()
            started = Date()
            shortcut = CaptureShortcut(key: settings.saveKey) { [weak self] in
                guard let self, self.phase == .running else { return }
                if self.replay { self.saveClip() } else { self.stop() }
            }
            phase = .running
            if !replay, settings.limitMinutes > 0 {
                let minutes = settings.limitMinutes
                limit = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(minutes * 60))
                    if !Task.isCancelled { self?.stop() }
                }
            }
        } catch {
            if !Task.isCancelled, !(error is CancellationError) { message = CaptureSettings.message(for: error) }
            stop()
        }
    }

    func saveClip() {
        guard canSaveClip, let buffer else { return }
        saving = true
        message = nil
        saveTask = Task {
            defer {
                saving = false
                saveTask = nil
                releaseIfFinished()
            }
            do {
                let snapshot = try await buffer.snapshot()
                saved = try await snapshot.save(in: Q.outputDirectory)
                if settings.audio.usesSystem && snapshot.audio.isEmpty ||
                    settings.audio.usesMicrophone && snapshot.microphone.isEmpty {
                    message = String(localized: "Clip saved. One or more selected audio sources supplied no samples.")
                }
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func stopForInactiveSession() {
        guard phase != .idle, phase != .stopping else { return }
        message = String(localized: "Capture stopped when the Mac or display went to sleep or the session became inactive. Start it again when ready.")
        stop()
    }

    func stop() {
        guard continuity.canStop(in: phase) else { return }
        let starting = phase == .starting
        lifetime.end()
        movie?.markStopped()
        phase = .stopping
        limit?.cancel()
        limit = nil
        shortcut = nil
        startup?.cancel()
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        indicator?.button?.title = " " + String(localized: "Stopping…")
        buffer?.freeze()
        sourcePicker?.close()
        sourcePicker = nil
        // Keep the delegate alive through file finalization, even after the panel disappears.
        Task { [self] in
            // ScreenCaptureKit may still be completing startCapture. Ask it to
            // stop now, then retry normal cleanup once the start call settles.
            if starting, let stream, startRequested, !stoppedExternally {
                try? await stream.stopCapture()
            }
            await startup?.value
            startup = nil
            let wasRecording = streamRunning && recording != nil
            if let stream, startRequested, !stoppedExternally {
                // Detach sinks independently of stopCapture so an OS stop error
                // cannot keep appending to a file or filling the replay buffer.
                if let recording, movie?.finished == false { try? stream.removeRecordingOutput(recording) }
                if let buffer {
                    try? stream.removeStreamOutput(buffer, type: .screen)
                    if settings.audio.usesSystem { try? stream.removeStreamOutput(buffer, type: .audio) }
                    if settings.audio.usesMicrophone { try? stream.removeStreamOutput(buffer, type: .microphone) }
                }
                do { try await stream.stopCapture() }
                catch {
                    if !stoppedExternally, (error as? SCStreamError)?.code != .attemptToStopStreamState {
                        do { try await stream.stopCapture() }
                        catch { if message == nil { message = error.localizedDescription } }
                    }
                }
            }
            startRequested = false
            streamRunning = false
            stoppedExternally = false
            // A save requested just before Stop still needs the frozen history.
            await saveTask?.value
            await buffer?.close()
            buffer = nil
            if let movie, wasRecording {
                do {
                    saved = try await movie.finalize(started: wasRecording)
                    if let warning = movie.warning { message = warning }
                } catch {
                    if message == nil { message = CaptureSettings.message(for: error) }
                }
            }
            stream = nil
            callbacks = nil
            if let indicator { NSStatusBar.system.removeStatusItem(indicator) }
            indicator = nil
            recording = nil
            movie = nil
            buffered = 0
            phase = .idle
            releaseIfFinished()
        }
    }
}
