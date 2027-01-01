import AppKit
import ScreenCaptureKit
import SwiftUI

struct BridgePanel: View {
    let mode: BridgeMode
    @StateObject private var session = BridgeSession()
    @State private var networks = [BridgeLAN]()
    @State private var ip = ""
    @State private var source = QShareSource.window
    @State private var routes = [BridgeRoute.system]
    @State private var route: AudioDeviceID = 0
    @State private var typing = false
    @State private var askedForAccess = false
    @AppStorage("camera.useLemurCam") private var useLemur = false
    @StateObject private var lemur = LemurSetup()

    private var wantsLemur: Bool { mode == .camera && useLemur }

    private var needsAccess: Bool {
        mode == .touchpad ? !session.pointerReady : mode.needsRecordingAccess && !session.recordingReady
    }

    private func recheckAccess() {
        if mode == .touchpad { session.checkPointerAccess() }
        if mode.needsRecordingAccess { session.checkRecordingAccess() }
        if !needsAccess { askedForAccess = false }
    }

    // A request made on the pairing screen must never double as consent to
    // connect a phone, including when macOS grants access synchronously.
    private func requestAccess() {
        recheckAccess()
        guard needsAccess else { return }
        askedForAccess = true
        if mode == .touchpad { QInputAccess.pointer.request() }
        if mode.needsRecordingAccess { _ = CGRequestScreenCaptureAccess() }
        recheckAccess()
    }

    private var outputName: String {
        guard route != 0 else { return String(localized: "System output") }
        return routes.first { $0.id == route }?.name ?? String(localized: "System output")
    }

    private var scope: String {
        switch mode {
        case .camera: return wantsLemur
            ? String(localized: "QUANT opens LemurCam when you approve the phone. Apps on this Mac with the saved address can read the video during this session.")
            : String(localized: "Preview your phone camera here or add its local Browser source to OBS. Start Virtual Camera in OBS to use it in other apps.")
        case .microphone: return String(localized: "Play your phone microphone through a Mac audio output. Use headphones to prevent feedback.")
        case .touchpad: return typing
            ? String(localized: "Your approved phone can move the pointer, click, scroll, control media and type in the active app.")
            : String(localized: "Your approved phone can move the pointer, click, scroll and control media. Typing is off.")
        case .mirror: return source == .window
            ? String(localized: "Choose one window in macOS after comparing the codes. Only that window is shared. Sound stays on your Mac.")
            : String(localized: "Choose a display in macOS after comparing the codes. Everything on that display is visible, including notifications. Sound stays on your Mac.")
        case .speaker: return String(localized: "Stream other apps’ audio, including notifications, to your phone. Your Mac keeps playing sound. The microphone stays off.")
        }
    }

    private var approval: String {
        switch mode {
        case .mirror: return source == .window
            ? String(localized: "Choose window to share…")
            : String(localized: "Choose display to share…")
        case .speaker: return String(localized: "Allow audio sharing")
        case .touchpad: return typing ? String(localized: "Allow pointer, typing and media controls") : String(localized: "Allow pointer and media controls")
        case .microphone: return String(localized: "Play phone microphone on Mac")
        case .camera: return String(localized: "Allow camera connection")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !session.message.isEmpty {
                Label(session.message, systemImage: "info.circle").foregroundStyle(MacInk.hint)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if session.audioSettingsNeeded && !needsAccess {
                    BridgeSpeakerPanel.settings
                }
            }
            if session.phase == .idle {
                setup
            } else {
                HStack(spacing: 10) {
                    if session.phase == .connected {
                        Label("Phone connected · \(session.peer)", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(MacInk.success).font(.headline)
                    } else {
                        Label("Pairing", systemImage: "iphone").font(.headline)
                    }
                    Spacer()
                    Button("Stop", role: .destructive) { session.stop() }.keyboardShortcut(.cancelAction)
                }
                switch session.phase {
                case .scanning: scanning
                case .confirming: confirmation
                case .choosing: ProgressView("Choose a source in macOS").controlSize(.small)
                case .connected: live
                default: ProgressView("Preparing secure connection…").controlSize(.small)
                }
            }
            if needsAccess && session.phase != .connected {
                if mode == .touchpad {
                    QAccessibilitySetup(granted: $session.pointerReady, access: .pointer,
                                        showRequest: session.phase != .confirming)
                } else {
                    recordingSetup
                }
                if askedForAccess {
                    Text("If macOS asks for a restart, reopen this copy and pair again.")
                        .font(.callout).foregroundStyle(MacInk.hint)
                }
            }
            Text(session.phase == .connected
                 ? String(localized: "Leaving this tool ends the session. Maximum duration is 2 hours.")
                 : String(localized: "Pairing expires after 3 minutes."))
                .font(.callout).foregroundStyle(MacInk.hint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            refresh()
            recheckAccess()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            recheckAccess()
        }
        .task(id: wantsLemur) {
            if wantsLemur { await lemur.observeCamera() }
        }
        .task(id: session.phase) {
            if session.phase == .connected, session.selection?.relay != nil {
                await lemur.run(.background)
            }
            guard mode == .touchpad || mode.needsRecordingAccess else { return }
            guard session.phase != .idle else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                if mode == .touchpad || session.phase == .confirming || session.phase == .authorizing { recheckAccess() }
                else { return }
            }
        }
        .onDisappear { session.stop() }
        .onChange(of: session.phase) { _, phase in
            if phase == .idle { typing = false }
        }
        .onReceive(QSession.interruptionsPublisher) { _ in session.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in session.stop() }
    }

    private func refresh() {
        (networks, ip) = BridgeLAN.selection(keeping: ip)
        if mode == .microphone {
            routes = BridgeRoute.outputs()
            if !routes.contains(where: { $0.id == route }) { route = 0 }
        }
    }

    private var recordingSetup: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                Label("Screen & System Audio Recording required", systemImage: "lock.fill").font(.headline)
                Text("In System Settings → Privacy & Security → Screen & System Audio Recording, enable QUANT in the top list. Then choose Check again. The audio-only option won’t start this session. Your phone receives only sound.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    if session.phase != .confirming {
                        Button("Request recording access…", action: requestAccess)
                    }
                    Button("Check again", action: recheckAccess)
                    BridgeSpeakerPanel.settings
                }
                QRunningCopy()
            }.padding(7).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var setup: some View {
        let options = BridgeSelection(mode: mode, ip: ip, source: source, route: route, typing: typing,
                                      relay: wantsLemur ? lemur.endpoint : nil)
        return VStack(alignment: .leading, spacing: 16) {
            if mode == .camera {
                Picker("Camera output", selection: $useLemur) {
                    Text("OBS").tag(false)
                    Text("LemurCam").tag(true)
                }
                .pickerStyle(.segmented).frame(maxWidth: 380, alignment: .leading)
                if wantsLemur {
                    GroupBox { LemurCameraPanel(setup: lemur).padding(6) }
                }
            }
            Text(scope).fixedSize(horizontal: false, vertical: true)
            if mode == .touchpad && session.pointerReady {
                HStack {
                    Label("Pointer access available", systemImage: "checkmark.circle.fill").foregroundStyle(MacInk.success)
                    BridgePointerTest()
                }
            } else if mode.needsRecordingAccess && session.recordingReady {
                Label("Recording access available", systemImage: "checkmark.circle.fill").foregroundStyle(MacInk.success)
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        if networks.isEmpty {
                            Text("No private IPv4 address found. Connect to Wi-Fi or Ethernet.").foregroundStyle(MacInk.hint)
                            Spacer()
                        } else {
                            Picker("Local network", selection: $ip) {
                                ForEach(networks) { network in
                                    Text("\(network.name) · \(network.id)").tag(network.id)
                                }
                            }
                        }
                        Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
                    }
                    if mode == .mirror {
                        Picker("Source", selection: $source) {
                            Text("Window").tag(QShareSource.window)
                            Text("Display").tag(QShareSource.display)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 340, alignment: .leading)
                    } else if mode == .microphone {
                        Picker("Audio output", selection: $route) {
                            ForEach(routes) { output in Text(output.id == 0 ? String(localized: "System output") : output.name).tag(output.id) }
                        }
                        Text("For use in calls, choose an installed loopback device here and select its input in your calling app. QUANT doesn’t install a driver.")
                            .foregroundStyle(MacInk.hint).font(.callout)
                    } else if mode == .touchpad {
                        Toggle("Allow typing and editing keys for this session", isOn: $typing)
                    }
                    Button("Create pairing QR code", systemImage: "qrcode") {
                        session.start(options)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!options.canStart || (wantsLemur && (lemur.working || !lemur.installed || options.relay == nil)))
                    if needsAccess {
                        Label("Create a QR code and scan it with your phone. Set up Mac access below before you approve the connection.", systemImage: "lock")
                            .font(.callout).foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 6) {
                Label("Pair one phone", systemImage: "lock.shield").font(.headline)
                Text("Use the same trusted Wi-Fi network. Scan the code with your phone and compare the six digits before approving.")
                if mode == .camera || mode == .microphone {
                    Text("Some browsers block camera or microphone access with a temporary self-signed certificate.")
                } else if mode == .speaker {
                    Text("After approval, play audio in another Mac app and tap Play on your phone.")
                }
            }
            .foregroundStyle(MacInk.hint)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var scanning: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 20) {
                    if let image = session.qr {
                        Image(image, scale: 2, label: Text("Pairing QR code"))
                            .interpolation(.none).frame(width: 216, height: 216)
                            .background(.white, in: RoundedRectangle(cornerRadius: 10))
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Scan with your phone camera").font(.headline)
                        Text("Use the same trusted network. Verify the temporary HTTPS certificate on the phone before continuing.")
                            .foregroundStyle(MacInk.hint)
                        Text(session.address.split(separator: "/").dropFirst().first.map(String.init) ?? ip)
                            .monospacedDigit().textSelection(.enabled)
                        QCopyButton(text: session.address, title: String(localized: "Copy pairing URL"))
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                fingerprint
            }
            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var fingerprint: some View {
        DisclosureGroup("SHA-256 certificate fingerprint") {
            Text(verbatim: session.fingerprint).font(.system(.caption, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled).padding(.top, 5)
        }
    }

    private var confirmation: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                Text("Compare the six digits on your phone").font(.headline)
                HStack(spacing: 16) {
                    Text(verbatim: session.code).font(.system(size: 30, weight: .semibold, design: .monospaced)).kerning(4)
                    Text(session.peer).monospacedDigit().foregroundStyle(MacInk.hint)
                }
                Text(scope).fixedSize(horizontal: false, vertical: true)
                if mode == .microphone { LabeledContent("Audio output", value: outputName) }
                Text("Approve only your own phone and only if both codes match.").foregroundStyle(MacInk.hint)
                if needsAccess {
                    Label("Your phone will wait. After setup, compare the code again and approve here.", systemImage: "lock")
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if needsAccess {
                        Button(mode == .touchpad ? String(localized: "Set up pointer access…") : String(localized: "Set up recording access…"),
                               action: requestAccess).buttonStyle(.borderedProminent)
                    } else {
                        Button(approval) { session.approve() }.buttonStyle(.borderedProminent)
                    }
                    Button("Decline") { session.stop() }
                }
                fingerprint
            }
            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var live: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                switch mode {
                case .camera:
                    BridgeCameraPanel(feed: session.camera)
                    if session.selection?.relay != nil {
                        LemurCameraPanel(setup: lemur, live: true, status: session.relayStatus)
                    } else {
                        Text(scope).foregroundStyle(MacInk.hint)
                    }
                    QCopyButton(text: session.obs, title: String(localized: "Copy OBS URL"))
                case .microphone:
                    TimelineView(.periodic(from: .now, by: 0.5)) { timeline in
                        Text(timeline.date.timeIntervalSince(session.receivedAt) < 0.8
                             ? String(localized: "Receiving phone audio") : String(localized: "Tap Start on your phone and allow microphone access."))
                    }
                    LabeledContent("Audio output", value: outputName)
                    Slider(value: $session.volume, in: 0...1) { Text("Playback level") }
                case .touchpad:
                    TimelineView(.periodic(from: .now, by: 0.4)) { _ in
                        if let block = BridgeTouch.currentBlock {
                            Label(block.reason, systemImage: "pause.circle").foregroundStyle(MacInk.warning)
                        } else if let last = session.lastGesture, ContinuousClock.now - last < .seconds(2) {
                            Label("Receiving input", systemImage: "hand.draw.fill").foregroundStyle(MacInk.success)
                        } else {
                            Label("Ready for gestures", systemImage: "hand.draw")
                        }
                    }
                    Text("Swipe on your phone to move the pointer. Tap to click or hold for a right-click.")
                    Text(scope).foregroundStyle(MacInk.hint)
                case .speaker:
                    BridgeSpeakerPanel(session: session)
                case .mirror:
                    if session.sharing {
                        if source == .window {
                            Label("Sharing one window", systemImage: "macwindow")
                        } else {
                            Label("Sharing the entire display", systemImage: "display")
                        }
                        Text("Tap Full screen on the phone for a larger view.").foregroundStyle(MacInk.hint)
                    } else {
                        ProgressView("Waiting for macOS sharing permission…").controlSize(.small)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Deliberate, local check before pairing. Never click, type or move a
/// pointer back if the user has already moved it somewhere else.
private struct BridgePointerTest: View {
    @State private var running = false
    @State private var result = ""

    var body: some View {
        Button("Test pointer") { running = true }
            .help("Move the pointer 12 points and back without clicking.")
            .disabled(running)
            .task(id: running) {
                guard running else { return }
                defer { running = false }
                result = await BridgeTouch.testMotion()
            }
        if !result.isEmpty { Text(result).font(.callout).fixedSize(horizontal: false, vertical: true) }
    }
}
