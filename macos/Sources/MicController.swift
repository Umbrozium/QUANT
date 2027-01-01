import AppKit
import AVFoundation
import Combine
import CoreAudio

enum MicActivity {
    case idle, starting, metering, measuringGain, recording, paused, stopping, rendering, playing, exporting
    var live: Bool { self == .metering || self == .measuringGain || capturing }
    var capturing: Bool { self == .recording || self == .paused }
    var fileBusy: Bool { self == .rendering || self == .playing || self == .exporting }
}

@MainActor
final class MicController: ObservableObject {
    // Keep sessions in the quit gate while a view is disappearing and its WAV is still closing.
    private static var active: [ObjectIdentifier: MicController] = [:]
    static func prepareForQuit() async {
        let controllers = Array(active.values)
        for controller in controllers { controller.stop() }
        // Previews have no on-disk output and their player has already stopped.
        // A canceled preview can be abandoned if its renderer is stuck in I/O.
        for controller in controllers where controller.activity != .rendering && controller.activity != .playing {
            await controller.job?.value
        }
    }

    let id: String
    @Published var tuning: MicTuning
    @Published var devices: [MicInput] = []
    @Published var device: AudioDeviceID = 0 {
        didSet { if device != oldValue { suggestedGain = nil } }
    }
    @Published private(set) var driverStatus: MicInstaller.Status = .manual
    @Published var virtualDevices: [MicVirtualDevice] = []
    @Published var virtualUID = ""
    @Published private(set) var sending: MicVirtualDevice?
    var selectedVirtual: MicVirtualDevice? { virtualDevices.first { $0.uid == virtualUID } }
    @Published var useFile = false
    @Published var useModel = false
    @Published var modelPort = "18888"
    @Published var modelPreview: MicModelPreview = .quick
    var modelFile: Bool { id == "voice" && useFile && useModel }
    @Published var source: URL?
    @Published var result: URL? { didSet { cleanedTake = nil } }
    @Published private(set) var cleanedTake: URL?
    @Published var error: String?
    @Published var reading = MicReading()
    var calibrating: Bool { activity == .measuringGain }
    @Published private(set) var suggestedGain: Float?
    @Published var activity: MicActivity = .idle {
        didSet {
            if activity == .idle { Self.active.removeValue(forKey: ObjectIdentifier(self)) }
            else if oldValue == .idle { Self.active[ObjectIdentifier(self)] = self }
        }
    }
    @Published var progress = 0.0
    typealias Authorization = @MainActor () async -> Bool
    typealias InputStart = @MainActor (MicLiveEngine, AudioDeviceID, Bool, MicTuning, MicInputRequest,
                                     @escaping @Sendable (MicReading) -> Void) async throws -> Void

    private let live = MicLiveEngine()
    private let renderer = MicRenderer()
    private let authorize: Authorization
    private let startInput: InputStart
    private let previewWork: (@MainActor () async throws -> Data)?
    private var previewPlayer: AVAudioPlayer?
    private var observers: QSession.Observers?
    private var job: Task<Void, Never>?
    private var calibrationDeadline: Task<Void, Never>?
    private var session = UUID()

    convenience init(id: String) {
        self.init(id: id, notifications: NSWorkspace.shared.notificationCenter, authorize: {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: return true
            case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
            default: return false
            }
        }, startInput: { live, device, voice, tuning, request, update in
            try await live.start(device: device, voice: voice, tuning: tuning, request: request, update: update)
        })
    }

    // Inject the notification and input boundaries for offline lifecycle tests.
    init(id: String, notifications: NotificationCenter, authorize: @escaping Authorization,
         startInput: @escaping InputStart, previewWork: (@MainActor () async throws -> Data)? = nil) {
        self.id = id
        self.authorize = authorize
        self.startInput = startInput
        self.previewWork = previewWork
        tuning = MicTuning(lowCut: id == "narration", level: id == "narration")
        observers = QSession.Observers(notifications) { [weak self] in self?.stopForInactiveSession() }
    }

    func stopForInactiveSession() {
        guard activity == .starting || activity.live else { return }
        stop(reason: String(localized: "Microphone input stopped when the Mac or display went to sleep or the session became inactive. Start it again when ready."))
    }

    var stem: String {
        switch id {
        case "voice": return "Voice"
        case "narration": return "Narration"
        default: return "Microphone"
        }
    }

    func refresh() async {
        let inputs = await live.devices()
        let outputs = id == "voice" ? await live.virtualDevices() : []
        guard activity == .idle else { return }
        if id == "voice" { driverStatus = MicInstaller().status }
        virtualDevices = outputs
        if selectedVirtual == nil {
            // Third-party cables always require an explicit choice.
            virtualUID = outputs.first { $0.uid == MicVirtualDevice.quantUID }?.uid ?? ""
        }
        if !inputs.contains(where: { $0.id == device }) { device = 0 }
        devices = inputs
    }

    func record() { start(.record(stem)) }

    func start(_ request: MicInputRequest) {
        let running = activity == .metering
        let record = request.recordingStem != nil
        let calibrate = request == .measureGain
        guard activity == .idle || (running && record), !calibrate || id == "narration" else { return }
        if let target = request.virtualDevice {
            guard id == "voice", !useFile, target == selectedVirtual else { return }
            guard target.id != device else {
                error = String(localized: "Choose a different microphone and Mac sound output to avoid a feedback loop.")
                return
            }
        }
        error = nil
        suggestedGain = nil
        if !running {
            session = UUID()
            sending = request.virtualDevice
            reading = MicReading()
        }
        let token = session
        activity = .starting
        job = Task { [self] in
            do {
                try Task.checkCancellation()
                if running {
                    try await live.beginTake(stem: stem)
                } else {
                    let allowed = await authorize()
                    try Task.checkCancellation()
                    guard allowed else {
                        throw QError("Allow QUANT to use the microphone in System Settings → Privacy & Security → Microphone.")
                    }
                    var settings = tuning
                    if calibrate { settings.listen = false }
                    try await startInput(live, device, id == "voice", settings, request) { [weak self] reading in
                        Task { @MainActor in
                            guard let self, self.session == token else { return }
                            if let failure = reading.error { self.stop(reason: failure) }
                            else if calibrate, let sample = reading.calibration {
                                self.stop(reason: nil, sample: sample)
                            } else { self.reading = reading }
                        }
                    }
                }
                try Task.checkCancellation()
                guard session == token else { return }
                if record { result = nil }
                activity = record ? .recording : calibrate ? .measuringGain : .metering
                if calibrate {
                    calibrationDeadline = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(8)) } catch { return }
                        guard let self, self.session == token, self.calibrating else { return }
                        self.stop(reason: String(localized: "Gain measurement timed out. Check the input and try again."))
                    }
                }
            } catch {
                guard session == token else { return }
                self.error = error.localizedDescription
                if !running { sending = nil }
                activity = running ? .metering : .idle
            }
        }
    }

    func setPaused(_ value: Bool) {
        guard activity.capturing else { return }
        activity = value ? .paused : .recording
        let token = session
        Task {
            if let error = await live.pause(value), session == token { stop(reason: error) }
        }
    }

    func apply() {
        guard activity.live, !calibrating else { return }
        let token = session
        Task {
            guard token == session else { return }
            do { try await live.apply(tuning) }
            catch { if token == session { stop(reason: error.localizedDescription) } }
        }
    }

    func stop(reason: String? = nil) { stop(reason: reason, sample: nil) }

    private func stop(reason: String?, sample: MicGainSample?) {
        guard activity != .idle && activity != .stopping else { return }
        previewPlayer?.stop()
        job?.cancel()
        if activity.fileBusy { return }
        calibrationDeadline?.cancel()
        calibrationDeadline = nil
        session = UUID()
        activity = .stopping
        tuning.listen = false
        error = reason
        job = Task {
            do {
                let saved = try await live.stop()
                if let file = saved.url { result = file }
                if let issue = saved.error ?? reason {
                    error = saved.url == nil ? issue : String(localized: "Partial recording saved. \(issue)")
                } else if let sample {
                    suggestedGain = try await MicGainSuggestion.tune(sample)
                }
            } catch {
                let detail = error.localizedDescription
                if let reason, reason != detail { self.error = "\(reason) \(detail)" }
                else { self.error = detail }
            }
            sending = nil
            reading = MicReading()
            activity = .idle
        }
    }

    func applySuggestedGain() {
        guard id == "narration", activity == .idle, let gain = suggestedGain,
              gain.isFinite, (-20...24).contains(gain) else { return }
        tuning.gain = gain
        suggestedGain = nil
    }

    func cleanNarration(in folder: URL) {
        guard id == "narration", let result, cleanedTake == nil, activity == .idle else { return }
        error = nil
        activity = .exporting
        job = Task { [self] in
            defer { activity = .idle }
            do { cleanedTake = try await MicNarration.export(result, in: folder) }
            catch is CancellationError {}
            catch { self.error = error.localizedDescription }
        }
    }

    func render(preview: Bool) {
        guard id == "voice", useFile, let source, activity == .idle else { return }
        error = nil
        if !preview { result = nil }
        progress = 0
        session = UUID()
        let token = session
        activity = preview ? .rendering : .exporting
        let settings = tuning
        let port = modelFile ? modelPort : nil
        let length = modelPreview
        job = Task { [self] in
            defer { activity = .idle }
            do {
                try Task.checkCancellation()
                let model = try port.map { try MicAI(port: $0) }
                let update: @Sendable (Double) -> Void = { [weak self] value in
                    Task { @MainActor in
                        guard let self, self.session == token,
                              self.activity == .rendering || self.activity == .exporting else { return }
                        self.progress = value
                    }
                }
                if preview {
                    let data: Data
                    if let previewWork { data = try await previewWork() }
                    else {
                        data = try await renderer.preview(input: source, tuning: settings, model: model,
                                                          modelPreview: length, progress: update)
                    }
                    try Task.checkCancellation()
                    let player = try AVAudioPlayer(data: data)
                    previewPlayer = player
                    defer { player.stop(); previewPlayer = nil }
                    guard player.play() else { throw QError("Could not start playback. Check your sound output.") }
                    progress = 0
                    activity = .playing
                    while player.isPlaying {
                        try await Task.sleep(for: .milliseconds(100))
                        progress = player.currentTime / max(0.01, player.duration)
                    }
                } else {
                    result = try await renderer.export(input: source, folder: Q.outputDirectory, tuning: settings,
                                                       model: model, progress: update)
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}
