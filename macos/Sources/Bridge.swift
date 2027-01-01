import AppKit
import Combine
import CoreAudio
import ScreenCaptureKit

/// The raw values are shared by the upstream catalog and the phone protocol.
/// Keep approval, permissions and event routing exhaustive when a mode is added.
enum BridgeMode: String, CaseIterable, Sendable {
    case camera = "wificam", microphone = "wifimic", touchpad, mirror = "second", speaker

    // Mirroring uses a user-selected ScreenCaptureKit filter. Only the
    // audio service needs to enumerate the system's shareable content.
    var needsRecordingAccess: Bool { self == .speaker }
}

/// Freeze only the selections relevant to this connection at pairing time.
struct BridgeSelection {
    let mode: BridgeMode
    let ip: String
    let source: QShareSource?
    let route: AudioDeviceID
    let typing: Bool
    let relay: BridgeCameraRelay?

    init(mode: BridgeMode, ip: String, source: QShareSource? = nil, route: AudioDeviceID, typing: Bool,
         relay: BridgeCameraRelay? = nil) {
        self.mode = mode
        self.ip = ip
        self.source = mode == .mirror ? source : nil
        self.route = mode == .microphone ? route : 0
        self.typing = mode == .touchpad && typing
        self.relay = mode == .camera ? relay : nil
    }

    var canStart: Bool { !ip.isEmpty && (mode != .mirror || source != nil) }
}

@MainActor
final class BridgeSession: ObservableObject {
    enum Phase { case idle, preparing, scanning, confirming, choosing, authorizing, connected }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var message = ""
    let camera = BridgeCameraFeed()
    @Published private(set) var relayStatus: BridgeCameraRelay.Status?
    var preview: CGImage? { camera.preview }
    @Published private(set) var sharing = false
    @Published var pointerReady = false
    @Published private(set) var recordingReady = false
    private let recordingAccess: () -> Bool
    @Published private(set) var audioSettingsNeeded = false
    private let pointerAccess: () -> Bool
    private let pointerInput: ((BridgeInput, Bool) -> Void)?
    private(set) var lastGesture: ContinuousClock.Instant?
    private(set) var speaker = BridgeSpeakerHealth()
    private(set) var lastTestTone: ContinuousClock.Instant?
    var macSignal: BridgeCapture.SpeakerStatus { capture?.speakerStatus ?? .waiting }
    var receivedAt: Date { link?.receivedAt ?? .distantPast }
    @Published var volume = 0.5 {
        didSet { player?.volume(Float(volume)) }
    }
    private(set) var address = "", obs = "", fingerprint = "", code = "", peer = ""
    private(set) var qr: CGImage?
    private(set) var selection: BridgeSelection?
    private var generation = UUID()
    private var link: BridgeLink?
    private var player: BridgePlayer?
    private var touch: BridgeTouch?
    private var capture: BridgeCapture?
    private var picker: QSourcePicker?
    private var chosenSource: SCContentFilter?
    private var stream: SCStream?
    private var work: Task<Void, Never>?
    private var accessMonitor: Task<Void, Never>?

    init(pointerAccess: @escaping () -> Bool = { QInputAccess.pointer.granted },
         pointerInput: ((BridgeInput, Bool) -> Void)? = nil,
         recordingAccess: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() }) {
        self.recordingAccess = recordingAccess
        self.pointerAccess = pointerAccess
        self.pointerInput = pointerInput
    }

    @discardableResult
    func checkPointerAccess() -> Bool {
        let granted = pointerAccess()
        if pointerReady != granted { pointerReady = granted }
        if !granted, selection?.mode == .touchpad, phase == .authorizing || phase == .connected {
            stop(String(localized: "Remote control stopped because macOS no longer allows pointer events. Check access before approving a new session."))
        }
        return granted
    }

    // Probing here never starts a stream and never asks for permission.
    static func recordingAccessRequiresStop(_ granted: Bool, mode: BridgeMode?, phase: Phase) -> Bool {
        !granted && mode?.needsRecordingAccess == true && (phase == .authorizing || phase == .connected)
    }

    @discardableResult
    func checkRecordingAccess() -> Bool {
        let granted = recordingAccess()
        if recordingReady != granted { recordingReady = granted }
        if Self.recordingAccessRequiresStop(granted, mode: selection?.mode, phase: phase) {
            stop(String(localized: "Sharing stopped because recording permission changed. Check access and pair again."))
        }
        return granted
    }

    private func readyToShare(_ mode: BridgeMode) -> Bool {
        switch mode {
        case .touchpad: checkPointerAccess()
        case .speaker: checkRecordingAccess()
        case .mirror: chosenSource != nil
        case .camera, .microphone: true
        }
    }

    // A view can be released without a final onDisappear callback.
    isolated deinit {
        picker?.close()
        link?.stop()
        work?.cancel()
        accessMonitor?.cancel()
        stream?.stopCapture { _ in }
        player?.stop()
    }

    func start(_ selection: BridgeSelection) {
        guard phase == .idle, selection.canStart else { return }
        // A QR ticket is an invitation to compare codes. It cannot grant control.
        _ = readyToShare(selection.mode)
        audioSettingsNeeded = false
        self.selection = selection
        message = ""
        phase = .preparing
        let token = generation
        let link = BridgeLink { [weak self] event in
            guard let self, self.generation == token else { return }
            self.receive(event)
        }
        self.link = link
        link.start(mode: selection.mode, ip: selection.ip, typing: selection.typing, relay: selection.relay)
    }

    typealias Choose = @MainActor (QShareSource, @escaping QSourcePicker.Reply) throws -> QSourcePicker?

    func approve(choose: Choose = { try QSourcePicker($0, reply: $1) }) {
        guard phase == .confirming, !code.isEmpty, let selection else { return }
        guard let source = selection.source else { allow(); return }

        // A matched code alone never authorizes a display or window. A
        // cancelled picker leaves this phone waiting for a fresh decision.
        phase = .choosing
        let token = generation
        do {
            picker = try choose(source) { [weak self] result in
                guard let self, self.generation == token, self.phase == .choosing else { return }
                self.phase = .confirming
                switch result {
                case .success(let filter?) where filter.style == source.style:
                    self.chosenSource = filter
                    self.allow()
                    return
                case .failure(let error): self.message = error.localizedDescription
                default: self.message = String(localized: "Nothing was shared. Choose a source to continue.")
                }
                self.picker?.close()
                self.picker = nil
            }
        } catch {
            phase = .confirming
            message = error.localizedDescription
        }
    }

    private func allow() {
        guard phase == .confirming, !code.isEmpty, let link, let selection,
              readyToShare(selection.mode) else { return }
        message = ""
        phase = .authorizing
        link.send("allow", value: code)
        code = ""
    }

    func sendSpeakerTest() {
        guard phase == .connected, selection?.mode == .speaker, sharing, speaker.canTest,
              lastTestTone.map({ ContinuousClock.now - $0 >= .seconds(2) }) ?? true else { return }
        lastTestTone = .now
        capture?.sendTestTone()
    }

    private func receive(_ event: BridgeEvent) {
        guard let link, let selection else { return }
        let mode = selection.mode
        switch event {
        case .ticket(let url, let obs, let fingerprint, let qr) where phase == .preparing:
            address = url
            self.obs = obs
            self.fingerprint = fingerprint
            self.qr = qr
            phase = .scanning
        case .pair(let code, let peer) where phase == .scanning:
            self.code = code
            self.peer = peer
            address = ""
            qr = nil
            phase = .confirming
        case .ready where phase == .authorizing:
            guard readyToShare(mode) else {
                if phase != .idle { stop(String(localized: "Recording permission changed. Check access and pair again.")) }
                return
            }
            phase = .connected
            fingerprint = ""
            let token = generation
            let failure: @MainActor @Sendable (String) -> Void = { [weak self] message in
                guard let self, self.generation == token else { return }
                self.stop(message)
            }
            switch mode {
            case .touchpad:
                if pointerInput == nil { touch = BridgeTouch() }
            case .microphone:
                let playback = BridgePlayer(route: selection.route, volume: Float(volume), failure: failure)
                player = playback
                link.routeMicrophone { [weak playback] in playback?.play($0) }
            case .mirror, .speaker:
                startSharing(mode, link: link, token: token, failure: failure)
            case .camera: break
            }
        case .mirror(let generation, let profile) where phase == .connected && mode == .mirror:
            capture?.setMirrorVideo(generation, profile: profile)
        case .mirrorPaused where phase == .connected && mode == .mirror:
            capture?.setMirrorVideo(nil)
        case .relay(let status) where phase == .connected && selection.relay != nil:
            relayStatus = status
        case .jpegReason(let reason) where phase == .connected && mode == .camera:
            camera.jpegReason = reason
        case .camera(let frame) where phase == .connected && mode == .camera:
            camera.ingest(frame)
        case .clear:
            camera.clear()
        case .speaker(let report) where phase == .connected && mode == .speaker:
            speaker.receive(report)
        case .input(let request) where phase == .connected && mode == .touchpad:
            guard checkPointerAccess() else { return }
            lastGesture = .now
            if let pointerInput { pointerInput(request, selection.typing) }
            else { touch?.apply(request, typing: selection.typing) }
        case .failure(let message): stop(message)
        case .closed:
            stop(phase == .preparing ? String(localized: "Could not start the phone connection. Check Node.js and local network access.")
                 : String(localized: "The phone disconnected or the session expired."))
        default: break
        }
    }

    private func startSharing(_ mode: BridgeMode, link: BridgeLink, token: UUID,
                              failure: @escaping @MainActor @Sendable (String) -> Void) {
        let capture = BridgeCapture(sound: mode == .speaker, link: link, failure: failure)
        self.capture = capture
        if mode.needsRecordingAccess {
            accessMonitor = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self, self.generation == token, self.checkRecordingAccess() else { return }
                }
            }
        }
        work = Task { [weak self, chosenSource] in
            do {
                try Task.checkCancellation()
                let stream = try await capture.makeStream(source: chosenSource)
                try Task.checkCancellation()
                guard let self, self.generation == token, self.readyToShare(mode) else { return }
                try await stream.startCapture()
                guard self.generation == token, !Task.isCancelled, self.readyToShare(mode) else {
                    try? await stream.stopCapture()
                    return
                }
                self.stream = stream
                self.sharing = true
            } catch {
                if let self, self.generation == token, mode == .speaker {
                    self.audioSettingsNeeded = true
                    failure(String(localized: "Sharing stopped. Check Screen & System Audio Recording in System Settings. \(error.localizedDescription)"))
                } else {
                    failure(String(localized: "Mirroring stopped. Choose the source again. \(error.localizedDescription)"))
                }
            }
        }
    }

    func stop(_ message: String = "") {
        generation = UUID()
        link?.stop()
        link = nil
        selection = nil
        relayStatus = nil
        work?.cancel()
        work = nil
        accessMonitor?.cancel()
        accessMonitor = nil
        stream?.stopCapture { _ in }
        stream = nil
        chosenSource = nil
        picker?.close()
        picker = nil
        capture = nil
        player?.stop()
        player = nil
        touch = nil
        lastGesture = nil
        speaker = BridgeSpeakerHealth()
        lastTestTone = nil
        camera.clear()
        qr = nil
        address = ""
        obs = ""
        fingerprint = ""
        code = ""
        peer = ""
        sharing = false
        self.message = message
        phase = .idle
    }
}
